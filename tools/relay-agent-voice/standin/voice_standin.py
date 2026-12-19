"""Local stand-ins for the managed open models of the agent voice cascade (docs/relay-agent-voice.md).

Runs on Mojo (Apple Silicon, MLX) in the Phase 0 venv (`/Users/mojo/agent-voice-spike/.venv`: mlx-audio, mlx-lm).
One process, one port, the same API shapes the production providers use, so the worker switches by config only:

- ``POST /v1/audio/speech``   Qwen3-TTS 12 Hz (open weights, Apache-2.0), the model DeepInfra serves. JSON
  ``{model, input, voice?, language?, response_format: "pcm", stream: true}`` → raw PCM s16le mono 24 kHz,
  streamed in chunks as they are generated (chunked transfer). The voice is cloned from ``--ref-audio``.
- ``POST /v1/audio/transcriptions``  Qwen3-ASR 0.6B (Apache-2.0) as the stand-in for Voxtral Realtime: one
  utterance (raw WAV/PCM body, or multipart ``file``) → ``{"text": ...}``.
- ``/v1/chat/completions`` and ``/v1/models`` are proxied to a child ``mlx_lm.server`` serving the talker
  (Qwen3.5-4B, thinking off; the stand-in for Cerebras Qwen3.8-27B), streaming passed through untouched.
- ``GET /health``.

Stdlib only (no FastAPI on Mojo). Binds the Thunderbolt address so only the Mac mini reaches it. Exits after
``--idle-minutes`` without requests (models are big; Mojo also runs QA lanes), stopping the LLM child too.
"""

from __future__ import annotations

import argparse
import email.parser
import email.policy
import http.client
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np

ARGS = None
TTS = None
STT = None
REF = {"audio": None, "text": None}
GPU = threading.Lock()  # MLX work is serialized: one model step at a time
LAST = {"t": time.time()}
LLM_PROC = None


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


def touch():
    LAST["t"] = time.time()


def load_models():
    global TTS, STT
    from mlx_audio.tts.utils import load_model as load_tts
    from mlx_audio.stt.utils import load_model as load_stt
    t = time.time()
    STT = load_stt(ARGS.stt_model)
    log("stt loaded", ARGS.stt_model, round(time.time() - t, 1), "s")
    t = time.time()
    TTS = load_tts(ARGS.tts_model)
    log("tts loaded", ARGS.tts_model, round(time.time() - t, 1), "s")
    if ARGS.ref_audio:
        REF["audio"] = ARGS.ref_audio
        REF["text"] = ARGS.ref_text or transcribe_file(ARGS.ref_audio, "ru")
        log("voice reference", ARGS.ref_audio, repr(REF["text"][:80]))
    # warm both (the first call per model is 1.5-2.5 s cold)
    for _ in synth("Привет.", "ru"):
        pass
    log("warm")


def transcribe_file(path, language):
    kw = {}
    lang = {"ru": "Russian", "en": "English"}.get((language or "").lower()[:2])
    if lang:
        kw["language"] = lang
    with GPU:
        r = STT.generate(path, **kw)
    return (getattr(r, "text", None) or str(r)).strip()


def synth(text, language, interval=None):
    """Yield float32 numpy chunks of 24 kHz audio."""
    kw = dict(stream=True, streaming_interval=interval or ARGS.chunk_s, verbose=False)
    if REF["audio"]:
        kw.update(ref_audio=REF["audio"], ref_text=REF["text"])
    lang = {"ru": "russian", "en": "english"}.get((language or "").lower()[:2])
    if lang:
        kw["lang_code"] = lang
    with GPU:
        for r in TTS.generate(text=text, **kw):
            yield np.array(r.audio, dtype=np.float32).reshape(-1)


def pcm16(a):
    return (np.clip(a, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()


def wav_bytes_to_file(data):
    f = tempfile.NamedTemporaryFile(suffix=".wav", delete=False)
    f.write(data)
    f.close()
    return f.name


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def do_GET(self):
        touch()
        if self.path == "/health":
            return self._json(200, {"ok": True, "tts": ARGS.tts_model, "stt": ARGS.stt_model, "llm": ARGS.llm_model,
                                    "idle_s": round(time.time() - LAST["t"])})
        if self.path.startswith("/v1/models"):
            return self._proxy(b"")
        self._json(404, {"error": "not found"})

    def do_POST(self):
        touch()
        try:
            if self.path == "/v1/audio/speech":
                return self._speech(json.loads(self._body() or b"{}"))
            if self.path == "/v1/audio/transcriptions":
                return self._transcribe()
            if self.path.startswith("/v1/chat/completions") or self.path.startswith("/v1/completions"):
                return self._proxy(self._body())
            self._json(404, {"error": "not found"})
        except BrokenPipeError:
            pass
        except Exception as e:  # noqa: BLE001 - reported to the client
            log("error", self.path, type(e).__name__, e)
            try:
                self._json(500, {"error": {"message": str(e), "type": type(e).__name__}})
            except Exception:
                pass

    def _speech(self, req):
        text = (req.get("input") or "").strip()
        if not text:
            return self._json(400, {"error": "empty input"})
        t0 = time.time()
        self.send_response(200)
        self.send_header("Content-Type", "audio/pcm")
        self.send_header("X-Sample-Rate", "24000")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        first = None
        total = 0
        interval = req.get("streaming_interval")
        interval = min(max(float(interval), 0.08), 2.0) if interval else None
        for chunk in synth(text, req.get("language") or ARGS.language, interval):
            data = pcm16(chunk)
            if first is None:
                first = time.time() - t0
            total += len(data)
            self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
            self.wfile.flush()
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()
        log("tts", f"first={first:.3f}s", f"total={time.time()-t0:.2f}s", f"audio={total/48000:.2f}s", repr(text[:50]))

    def _transcribe(self):
        ctype = self.headers.get("Content-Type", "")
        body = self._body()
        language = self.headers.get("X-Language") or ARGS.language
        audio = body
        if ctype.startswith("multipart/form-data"):
            msg = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
                b"Content-Type: " + ctype.encode() + b"\r\n\r\n" + body)
            audio = b""
            for part in msg.iter_parts():
                name = part.get_param("name", header="content-disposition")
                if name == "file":
                    audio = part.get_payload(decode=True)
                elif name == "language":
                    language = part.get_content().strip()
        elif ctype.startswith("audio/pcm") or ctype.startswith("application/octet-stream"):
            sr = int(self.headers.get("X-Sample-Rate") or 16000)
            buf = io.BytesIO()
            with wave.open(buf, "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(sr)
                w.writeframes(body)
            audio = buf.getvalue()
        path = wav_bytes_to_file(audio)
        t0 = time.time()
        try:
            text = transcribe_file(path, language)
        finally:
            os.unlink(path)
        log("stt", f"{time.time()-t0:.3f}s", repr(text[:60]))
        self._json(200, {"text": text, "language": language})

    def _proxy(self, body):
        conn = http.client.HTTPConnection("127.0.0.1", ARGS.llm_port, timeout=120)
        headers = {"Content-Type": "application/json"}
        conn.request(self.command, self.path, body=body or None, headers=headers)
        resp = conn.getresponse()
        self.send_response(resp.status)
        stream = "text/event-stream" in (resp.getheader("Content-Type") or "")
        self.send_header("Content-Type", resp.getheader("Content-Type") or "application/json")
        if stream:
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            while True:
                chunk = resp.read1(65536)
                if not chunk:
                    break
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
                touch()
            self.wfile.write(b"0\r\n\r\n")
        else:
            data = resp.read()
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        conn.close()


def start_llm():
    global LLM_PROC
    cmd = [sys.executable, "-m", "mlx_lm.server", "--model", ARGS.llm_model, "--host", "127.0.0.1",
           "--port", str(ARGS.llm_port), "--chat-template-args", json.dumps({"enable_thinking": False}),
           "--max-tokens", "400"]
    LLM_PROC = subprocess.Popen(cmd, stdout=sys.stdout, stderr=sys.stderr)
    for _ in range(600):
        try:
            c = http.client.HTTPConnection("127.0.0.1", ARGS.llm_port, timeout=2)
            c.request("GET", "/v1/models")
            if c.getresponse().status == 200:
                break
        except OSError:
            time.sleep(1)
    # warm the talker with a tiny completion
    c = http.client.HTTPConnection("127.0.0.1", ARGS.llm_port, timeout=120)
    c.request("POST", "/v1/chat/completions", body=json.dumps({"model": ARGS.llm_model, "max_tokens": 4,
              "messages": [{"role": "user", "content": "Привет"}]}), headers={"Content-Type": "application/json"})
    c.getresponse().read()
    log("llm ready", ARGS.llm_model)


def stop(*_):
    log("stopping")
    if LLM_PROC and LLM_PROC.poll() is None:
        LLM_PROC.terminate()
        try:
            LLM_PROC.wait(10)
        except subprocess.TimeoutExpired:
            LLM_PROC.kill()
    os._exit(0)


def idle_watch():
    while True:
        time.sleep(30)
        if ARGS.idle_minutes > 0 and time.time() - LAST["t"] > ARGS.idle_minutes * 60:
            log("idle for", ARGS.idle_minutes, "min")
            stop()


def main():
    global ARGS
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="10.77.254.2")
    ap.add_argument("--port", type=int, default=8960)
    ap.add_argument("--llm-port", type=int, default=8961)
    ap.add_argument("--tts-model", default="mlx-community/Qwen3-TTS-12Hz-0.6B-Base-bf16")
    ap.add_argument("--stt-model", default="mlx-community/Qwen3-ASR-0.6B-8bit")
    ap.add_argument("--llm-model", default="mlx-community/Qwen3.5-4B-MLX-8bit")
    ap.add_argument("--ref-audio", default=os.path.expanduser("~/agent-voice-spike/in/ref_24k.wav"))
    ap.add_argument("--ref-text", default="")
    ap.add_argument("--language", default="ru")
    ap.add_argument("--chunk-s", type=float, default=0.16)
    ap.add_argument("--idle-minutes", type=float, default=45)
    ap.add_argument("--no-llm", action="store_true")
    ARGS = ap.parse_args()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    if not ARGS.no_llm:
        threading.Thread(target=start_llm, daemon=True).start()
    load_models()
    threading.Thread(target=idle_watch, daemon=True).start()
    server = ThreadingHTTPServer((ARGS.host, ARGS.port), Handler)
    log(f"voice stand-ins on http://{ARGS.host}:{ARGS.port}")
    server.serve_forever()


if __name__ == "__main__":
    main()
