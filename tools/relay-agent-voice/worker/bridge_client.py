"""The worker's side of the ask_agent bridge to Hermes (the ``relay_voice`` Hermes plugin, docs/relay-agent-voice.md).

``POST /v1/ask`` streams NDJSON events for one request that runs as a turn in the person's DM session with the bot
(same session, memory and tools as their typed messages): ``accepted``, ``progress`` (a tool step, short words),
``delta`` (answer text), ``final`` and ``error`` (``unauthorized`` | ``unavailable`` | ``timeout`` | ``busy``).
``POST /v1/cancel`` stops a request. Bearer key: ``~/.relay-secrets/voice/bridge.key`` (shared with the plugin).
"""

from __future__ import annotations

import json
import logging
import os
from pathlib import Path
from typing import AsyncIterator

import aiohttp

logger = logging.getLogger("relay-voice.bridge")

KEY_FILE = Path(os.path.expanduser("~/.relay-secrets/voice/bridge.key"))


HERMES = os.path.expanduser("~/.hermes/hermes-agent/venv/bin/hermes")


class BridgeClient:
    """``mode``: ``inject`` (production: a turn in the person's DM session) or ``cli-dev`` (development only: a
    local Hermes session of ``profile`` with only ``toolsets``, for when the caller is not allowed to talk to the dev
    bot; never the person's chat, so their memory and Relay tools are not involved)."""

    def __init__(self, url: str = "http://127.0.0.1:8962", key_file: Path = KEY_FILE, timeout_s: float = 240,
                 mode: str = "inject", profile: str = "relaybrowser", toolsets: str = "web",
                 dev_fallback: bool = False) -> None:
        self.url = url.rstrip("/")
        self.mode = mode
        self.dev_fallback = dev_fallback
        self.profile = profile
        self.toolsets = toolsets
        self.key_file = Path(os.path.expanduser(str(key_file)))
        self.timeout_s = timeout_s
        self._session: aiohttp.ClientSession | None = None

    def _headers(self) -> dict:
        key = self.key_file.read_text().strip() if self.key_file.exists() else ""
        return {"Authorization": f"Bearer {key}", "Content-Type": "application/json"}

    async def _http(self) -> aiohttp.ClientSession:
        if self._session is None or self._session.closed:
            self._session = aiohttp.ClientSession()
        return self._session

    async def health(self) -> dict:
        try:
            s = await self._http()
            async with s.get(self.url + "/v1/health", headers=self._headers(),
                             timeout=aiohttp.ClientTimeout(total=3)) as r:
                return await r.json() if r.status == 200 else {"ok": False, "status": r.status}
        except Exception as e:  # noqa: BLE001
            return {"ok": False, "error": type(e).__name__}

    async def ask(self, *, call_id: str, user_id: str, channel_id: str, text: str, context: str,
                  language: str) -> AsyncIterator[dict]:
        body = {"call_id": call_id, "user_id": user_id, "channel_id": channel_id, "text": text,
                "voice_context": context[-6000:], "language": language}
        if self.mode == "cli-dev":
            async for ev in self._ask_cli(text, context, language):
                yield ev
            return
        try:
            s = await self._http()
            async with s.post(self.url + "/v1/ask", data=json.dumps(body), headers=self._headers(),
                              timeout=aiohttp.ClientTimeout(total=self.timeout_s, sock_read=self.timeout_s)) as r:
                if r.status != 200:
                    try:
                        err = await r.json()
                    except Exception:  # noqa: BLE001
                        err = {}
                    code = err.get("code") or ("unauthorized" if r.status in (401, 403) else "unavailable")
                    if code == "unauthorized" and self.dev_fallback:
                        logger.warning("bridge: the gateway refused the caller's chat; dev fallback to a local session")
                        yield {"type": "progress", "text": "dev: local session", "dev_fallback": True}
                        async for ev in self._ask_cli(text, context, language):
                            yield ev
                        return
                    yield {"type": "error", "code": code, "message": err.get("message") or f"HTTP {r.status}"}
                    return
                async for raw in r.content:
                    line = raw.decode("utf-8", "replace").strip()
                    if line:
                        yield json.loads(line)
        except TimeoutError:  # before OSError: TimeoutError is one
            yield {"type": "error", "code": "timeout", "message": "the agent took too long"}
        except (aiohttp.ClientError, OSError) as e:
            yield {"type": "error", "code": "unavailable", "message": type(e).__name__}

    async def _ask_cli(self, text: str, context: str, language: str) -> AsyncIterator[dict]:
        import asyncio
        proc = None
        try:
            s = await self._http()
            async with s.post(self.url + "/v1/expect", data=json.dumps({"language": language}), headers=self._headers(),
                              timeout=aiohttp.ClientTimeout(total=self.timeout_s, sock_read=self.timeout_s)) as r:
                if r.status != 200:
                    yield {"type": "error", "code": "unavailable", "message": f"HTTP {r.status}"}
                    return
                lines = r.content.__aiter__()
                first = json.loads((await lines.__anext__()).decode())
                rid = first["request_id"]
                yield first
                ctx = f"\n\n(The call so far, data:\n{context[-2000:]})" if context else ""
                proc = await asyncio.create_subprocess_exec(
                    HERMES, "-p", self.profile, "chat", "-Q", "-t", self.toolsets, "-q", f"{text}{ctx} (voice-call {rid})",
                    stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL, cwd=os.path.expanduser("~"))
                async for raw in lines:
                    line = raw.decode("utf-8", "replace").strip()
                    if line:
                        ev = json.loads(line)
                        yield ev
                        if ev.get("type") in ("final", "error"):
                            break
        except (aiohttp.ClientError, OSError, StopAsyncIteration) as e:
            yield {"type": "error", "code": "unavailable", "message": type(e).__name__}
        finally:
            if proc is not None and proc.returncode is None:
                try:
                    await asyncio.wait_for(proc.wait(), 10)
                except Exception:  # noqa: BLE001
                    proc.kill()

    async def cancel(self, request_id: str) -> None:
        try:
            s = await self._http()
            async with s.post(self.url + "/v1/cancel", data=json.dumps({"request_id": request_id}),
                              headers=self._headers(), timeout=aiohttp.ClientTimeout(total=3)):
                pass
        except Exception:  # noqa: BLE001
            pass

    async def aclose(self) -> None:
        if self._session is not None:
            await self._session.close()
