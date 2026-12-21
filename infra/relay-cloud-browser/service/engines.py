"""Cloud browser engines behind one interface, for the hand-off server (cloud_server.py).

  chromium  Playwright Chromium headless (client hints off, the lab's certificate trusted by its SPKI pin)
  webkit    Playwright WebKit headless
  macwk     the Mac's own WKWebView, through the macwk_engine helper (JSON lines; server/macwk/)

Every engine runs the shared page-side library (shared/transfer.js) for storage and page state, and the observer
(shared/observer.js) at document start. Cookie values pass through here but are never logged.
"""
import asyncio
import base64
import json
import shutil
import tempfile
import os
import time
from pathlib import Path
from urllib.parse import urljoin, urlparse

import netpolicy as NP

ROOT = Path(__file__).resolve().parent.parent
TRANSFER_JS = (ROOT / "js/transfer.js").read_text()
OBSERVER_JS = (ROOT / "js/observer.js").read_text()
SPKI = Path(os.environ.get("RELAY_CLOUD_LAB_SPKI", str(Path.home() / "relay-builds/cloud-handoff/lab-tls/spki.txt")))
LAB_SUFFIXES = (".127.0.0.1.sslip.io", ".127.0.0.1.nip.io", ".localtest.me")
CLOUD_PRELUDE = "globalThis.__relayCloud = true;"
# Scope (2026-12-05, updated for the phone's fingerprint): when the phone sends its WebView profile with the
# hand-off, the cloud page carries that profile (UA/UA-CH, navigator, screen/DPR, WebGL, workers) so the site sees the
# same browser that already loaded it; without a profile the engine opens the page with Playwright's own defaults.
# A site that still refuses the cloud gets the page back on the phone (the signed-in check).


def origin_of(url):
    u = urlparse(url)
    return f"{u.scheme}://{u.netloc}"


def lab_host(host):
    return any((host or "").endswith(s) for s in LAB_SUFFIXES)


def body_fn(code, args):
    """An async arrow taking one object whose keys become local names (what callAsyncJavaScript does natively)."""
    names = "".join(f"const {k} = __a[{json.dumps(k)}];" for k in (args or {}))
    return f"async (__a) => {{ {names} {code} }}"


def to_pw_cookie(c, engine):
    d = {"name": c["name"], "value": c["value"], "path": c.get("path") or "/",
         "httpOnly": bool(c.get("httpOnly")), "secure": bool(c.get("secure"))}
    dom = c["domain"]
    d["domain"] = dom                                     # leading dot = domain cookie; none = host-only
    if not c.get("session") and c.get("expires"):
        d["expires"] = float(c["expires"])
    ss = (c.get("sameSite") or "").lower()
    if not ss:
        # The phone cannot tell SameSite=None from an unset attribute (HTTPCookie.sameSitePolicy is nil for both).
        # WebKit sends an unset cookie cross-site; Chromium would treat it as Lax. A Secure one becomes None so it
        # behaves as on the phone; a non-Secure one cannot be None in Chromium and stays unset.
        ss = "none" if d["secure"] else ""
    if ss == "none" and not d["secure"]:
        ss = ""
    if ss in ("lax", "strict", "none"):
        d["sameSite"] = ss.capitalize()
    if c.get("partition") and engine == "chromium":
        d["partitionKey"] = c["partition"]          # CHIPS: the top-level site
    return d


def from_pw_cookie(c):
    out = {"name": c["name"], "value": c["value"], "domain": c["domain"], "path": c.get("path") or "/",
           "secure": bool(c.get("secure")), "httpOnly": bool(c.get("httpOnly")),
           "session": c.get("expires", -1) in (-1, None), "hostOnly": not c["domain"].startswith(".")}
    if not out["session"]:
        out["expires"] = float(c["expires"])
    if c.get("sameSite") in ("Lax", "Strict", "None"):
        out["sameSite"] = c["sameSite"].lower()
    if c.get("partitionKey"):
        out["partition"] = c["partitionKey"]
    return out


class EngineSession:
    """One browsing context of one engine."""
    kind = "?"

    async def eval(self, code, args=None, page=None): ...
    async def goto(self, url, timeout=25): ...
    async def cookies(self): ...
    async def set_cookies(self, cookies): ...
    async def delete_cookies(self, cookies): ...
    async def seed_origin(self, origin, data, replace=False): ...
    async def snapshot(self, scale, quality): ...
    async def input(self, ev): ...
    async def url(self): ...
    async def history(self): ...
    async def close(self): ...

    async def dump(self, opts=None):
        return await self.eval(TRANSFER_JS + "\nreturn await __relayT.dump(opts);", {"opts": opts or {}})

    async def restore_state(self, ps):
        return await self.eval(TRANSFER_JS + "\nreturn await __relayT.restoreState(ps);", {"ps": ps})

    async def signature(self):
        return await self.eval(TRANSFER_JS + "\nreturn __relayT.pageSignature();", {})


# ------------------------------------------------------------------------------------------------ Playwright

def profiles_dir():
    return Path(os.environ.get("CH_PROFILES") or tempfile.gettempdir())


def pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except ProcessLookupError:
        return False
    except (PermissionError, ValueError, OSError):
        return True


def clean_stale_profiles():
    """Persistent WebKit profiles a crashed or killed service left (ch-wk-*): those of a process that is gone, or
    without an owner and older than six hours. Another live service's profiles are left alone."""
    removed = 0
    for d in profiles_dir().glob("ch-wk-*"):
        try:
            owner = (d / ".relay-owner").read_text().strip()
            stale = not pid_alive(owner)
        except FileNotFoundError:
            stale = time.time() - d.stat().st_mtime > 6 * 3600
        except Exception:
            continue
        if stale:
            shutil.rmtree(d, ignore_errors=True)
            removed += 1
    return removed


def redirect_page(url):
    """A navigation's checked redirect, as a page that replaces itself with the Location (no extra history entry)."""
    j = json.dumps(url).replace("<", "\\u003c")
    a = url.replace("&", "&amp;").replace('"', "&quot;").replace("<", "&lt;")
    return (f'<!doctype html><meta http-equiv="refresh" content="0;url={a}">'
            f'<script>location.replace({j})</script>')


def redirect_headers(resp):
    """The redirect's cookies go with the page that stands in for it."""
    h = {"cache-control": "no-store"}
    if resp.headers.get("set-cookie"):
        h["set-cookie"] = resp.headers["set-cookie"]
    return h


def _valid_langs(v):
    if not isinstance(v, list):
        return None
    out = [str(x)[:32] for x in v[:8] if isinstance(x, str) and x]
    return out or None


def _valid_plugins(v):
    if not isinstance(v, list):
        return []
    out = []
    for x in v[:12]:
        if isinstance(x, dict) and isinstance(x.get("name"), str):
            out.append({"name": str(x.get("name"))[:80], "filename": str(x.get("filename") or "")[:80],
                        "description": str(x.get("description") or "")[:80]})
    return out


def _valid_exts(v):
    if not isinstance(v, list):
        return None
    out = [str(x)[:64] for x in v[:256] if isinstance(x, str) and x]
    return out or None


def _norm_gl(g):
    if not isinstance(g, dict):
        return None
    out = {}
    for k in ("ver", "sl", "vendor", "renderer", "umv", "umr"):
        if isinstance(g.get(k), str) and g[k]:
            out[k] = g[k][:200]
    ex = _valid_exts(g.get("exts"))
    if ex is not None:
        out["exts"] = ex
    for k in ("maxTex", "maxVA", "maxVU", "maxFU", "maxTIU"):
        if isinstance(g.get(k), (int, float)) and 0 < g[k] <= 1 << 20:
            out[k] = int(g[k])
    if isinstance(g.get("vp"), (int, float)) and 0 < g["vp"] <= 1 << 20:
        out["vp"] = int(g["vp"])
    elif isinstance(g.get("vp"), list) and g["vp"] and isinstance(g["vp"][0], (int, float)):
        out["vp"] = int(g["vp"][0])
    for k in ("lineRange", "pointRange"):
        if isinstance(g.get(k), list) and len(g[k]) == 2 and all(isinstance(x, (int, float)) for x in g[k]):
            out[k] = [float(g[k][0]), float(g[k][1])]
    if isinstance(g.get("webgl2"), bool):
        out["webgl2"] = g["webgl2"]
    return out or None


def _norm_uad(u):
    if not isinstance(u, dict):
        return None
    out = {}
    brands = []
    for b in (u.get("brands") or [])[:12]:
        if isinstance(b, dict) and isinstance(b.get("brand"), str):
            brands.append({"brand": str(b.get("brand"))[:40], "version": str(b.get("version") or "")[:20]})
    if brands:
        out["brands"] = brands
    if isinstance(u.get("mobile"), bool):
        out["mobile"] = u["mobile"]
    if isinstance(u.get("platform"), str) and u["platform"]:
        out["platform"] = u["platform"][:40]
    for k in ("platformVersion", "architecture", "model", "bitness", "uaFullVersion"):
        if isinstance(u.get(k), str) and u[k]:
            out[k] = u[k][:80]
    fvl = []
    for b in (u.get("fullVersionList") or [])[:12]:
        if isinstance(b, dict) and isinstance(b.get("brand"), str):
            fvl.append({"brand": str(b.get("brand"))[:40], "version": str(b.get("version") or "")[:30]})
    if fvl:
        out["fullVersionList"] = fvl
    if isinstance(u.get("wow64"), bool):
        out["wow64"] = u["wow64"]
    return out or None


def normalize_profile(fp):
    """The browser profile the phone's WebView reported (cloud-fingerprint.js). Only fields the phone sent are
    kept; returns None when there is no usable profile (no `ua`), so the engine opens the page with Playwright's
    own defaults and nothing is spoofed."""
    if not isinstance(fp, dict):
        return None
    ua = fp.get("ua")
    if not isinstance(ua, str) or not ua or len(ua) >= 400:
        return None
    p = {"ua": ua, "uad": None, "platform": None, "hardwareConcurrency": None, "deviceMemory": None,
         "maxTouchPoints": None, "languages": None, "language": None, "plugins": None, "mimeTypes": None,
         "pdfViewerEnabled": None, "chrome": None, "notification": None, "mediaDevices": None, "tz": None,
         "gl": None, "worker": None, "screen": None, "window": None}
    for k in ("platform", "language", "tz", "chrome", "notification", "mediaDevices"):
        if isinstance(fp.get(k), str) and fp[k] and len(fp[k]) < 400:
            p[k] = fp[k]
    for k, lo, hi in (("hardwareConcurrency", 1, 128), ("deviceMemory", 1, 128), ("maxTouchPoints", 0, 16)):
        if isinstance(fp.get(k), (int, float)) and lo <= fp[k] <= hi:
            p[k] = int(fp[k])
    if isinstance(fp.get("pdfViewerEnabled"), bool):
        p["pdfViewerEnabled"] = fp["pdfViewerEnabled"]
    langs = _valid_langs(fp.get("languages"))
    if langs:
        p["languages"] = langs
    if isinstance(fp.get("plugins"), list):
        p["plugins"] = _valid_plugins(fp["plugins"])
    if isinstance(fp.get("mimeTypes"), list):
        p["mimeTypes"] = [str(x)[:60] if isinstance(x, str) else str((x or {}).get("type", ""))[:60]
                          for x in fp["mimeTypes"][:16] if isinstance(x, (str, dict))]
    p["uad"] = _norm_uad(fp.get("uad"))
    p["gl"] = _norm_gl(fp.get("gl"))
    w = fp.get("worker") if isinstance(fp.get("worker"), dict) else None
    if w is not None:
        pw = {}
        for k in ("platform", "language"):
            if isinstance(w.get(k), str) and w[k]:
                pw[k] = w[k][:64]
        if isinstance(w.get("userAgent"), str) and w["userAgent"]:
            pw["userAgent"] = w["userAgent"][:400]
        wl = _valid_langs(w.get("languages"))
        if wl:
            pw["languages"] = wl
        for k, lo, hi in (("hardwareConcurrency", 1, 128), ("deviceMemory", 1, 128)):
            if isinstance(w.get(k), (int, float)) and lo <= w[k] <= hi:
                pw[k] = int(w[k])
        p["worker"] = pw or None
    for k in ("screen", "window"):
        if isinstance(fp.get(k), dict):
            p[k] = fp[k]
    return p


def _gl_fields(gl):
    """The WebGL parameters a phone reported, as {getParameter id: value} and the extension list (or None)."""
    if not isinstance(gl, dict):
        return {}, None
    fg = {}
    for key, param in (("umv", 37445), ("umr", 37446), ("vendor", 7936), ("renderer", 7937), ("ver", 7938), ("sl", 35724)):
        if gl.get(key):
            fg[param] = gl[key]
    for key, param in (("maxTex", 3379), ("maxVA", 34921), ("maxVU", 35718), ("maxFU", 35721), ("maxTIU", 34930),
                       ("lineRange", 33902), ("pointRange", 33901)):
        if gl.get(key) is not None:
            fg[param] = gl[key]
    if gl.get("vp") is not None:
        fg[3386] = [gl["vp"], gl["vp"]]
    fg = {str(k): v for k, v in fg.items() if v is not None}
    return fg, gl.get("exts")


def _worker_js(p):
    w = p.get("worker") or {}

    def pick(k):
        v = w.get(k)
        return v if v is not None else p.get(k)

    values = (("platform", pick("platform")), ("hardwareConcurrency", pick("hardwareConcurrency")),
              ("deviceMemory", pick("deviceMemory")), ("languages", pick("languages")),
              ("language", pick("language")), ("userAgent", pick("userAgent") or p["ua"]))
    defs = []
    for prop, val in values:
        if val is not None:
            defs.append("      def(WorkerNavigator.prototype, '%s', %s);" % (prop, json.dumps(val)))
    fg, exts = _gl_fields(p.get("gl"))
    return r""";(function(){
  try {
    var def = function(o,p,v){ try { Object.defineProperty(o,p,{get:function(){return v;},configurable:true}); } catch(e){} };
    if (typeof WorkerNavigator !== 'undefined') {
      def(WorkerNavigator.prototype, 'webdriver', false);
__W_DEFS__
    }
  } catch(e){}
  try {
    var EXTS = __EXTS__;
    var fakeGL = __FAKEGL__;
    var wrap = function(proto){
      if (!proto || !proto.getParameter) return;
      if (EXTS === null && Object.keys(fakeGL).length === 0) return;
      var orig = proto.getParameter;
      var f = function(p){
        if (p in fakeGL) {
          var v = fakeGL[p];
          if (Array.isArray(v)) { try { return new Float32Array(v); } catch(e) {} }
          return v;
        }
        return orig.call(this, p);
      };
      f.toString = function(){ return orig.toString(); };
      proto.getParameter = f;
      if (proto.getSupportedExtensions && EXTS !== null) { var gs = proto.getSupportedExtensions; var ng = function(){ return EXTS.slice(); }; ng.toString = function(){ return gs.toString(); }; proto.getSupportedExtensions = ng; }
      if (proto.getExtension) { var ge = proto.getExtension; var nge = function(name){ if (String(name) === 'WEBGL_debug_renderer_info') return {UNMASKED_VENDOR_WEBGL: 37445, UNMASKED_RENDERER_WEBGL: 37446}; return ge.call(this, name); }; nge.toString = function(){ return ge.toString(); }; proto.getExtension = nge; }
    };
    if (typeof WebGLRenderingContext !== 'undefined') wrap(WebGLRenderingContext.prototype);
    if (typeof WebGL2RenderingContext !== 'undefined') wrap(WebGL2RenderingContext.prototype);
  } catch(e){}
})();
; (function(){
  var jitter = function(max){ try { var t = performance.now(); var extra = Math.random() * max; while (performance.now() - t < extra) {} } catch (e) {} };
  try {
    if (typeof FileSystemSyncAccessHandle !== 'undefined' && FileSystemSyncAccessHandle.prototype) {
      var p = FileSystemSyncAccessHandle.prototype;
      if (p.write) p.write = function(){ jitter(Math.random() * 0.08); return undefined; };
      if (p.flush) p.flush = function(){ jitter(Math.random() * 1.3); return undefined; };
      if (p.getSize) p.getSize = function(){ jitter(Math.random() * 0.15); return 1; };
    }
  } catch (e) {}
  try {
    if (typeof FileReaderSync !== 'undefined' && FileReaderSync.prototype) {
      FileReaderSync.prototype.readAsArrayBuffer = function(){ jitter(Math.random() * 0.15); return new ArrayBuffer(1); };
    }
  } catch (e) {}
})();
""".replace("__W_DEFS__", "\n".join(defs)).replace("__EXTS__", json.dumps(exts)).replace("__FAKEGL__", json.dumps(fg))


def _main_js(p):
    fg, exts = _gl_fields(p.get("gl"))
    uad = p.get("uad") or {}
    brands = uad.get("brands") or []
    hi = {"architecture": uad.get("architecture") or "", "bitness": uad.get("bitness") or "",
          "brands": brands, "fullVersionList": uad.get("fullVersionList") or [], "mobile": bool(uad.get("mobile", True)),
          "model": uad.get("model") or "", "platform": uad.get("platform") or "",
          "platformVersion": uad.get("platformVersion") or "", "uaFullVersion": uad.get("uaFullVersion") or "",
          "wow64": bool(uad.get("wow64", False))}
    uad_obj = {"brands": brands, "mobile": bool(uad.get("mobile", True)), "platform": uad.get("platform") or ""}
    chrome = None if p.get("chrome") is None else (p["chrome"] == "object")
    notif = None if p.get("notification") is None else (p["notification"] == "function")
    media = None if p.get("mediaDevices") is None else (p["mediaDevices"] == "object")
    tpl = r"""(() => {
  const WP = __WORKER_JS__;
  const fakeGL = __FAKEGL__;
  const EXTS = __EXTS__;
  const PLATFORM = __PLATFORM__;
  const HC = __HC__;
  const DM = __DM__;
  const TOUCH = __TOUCH__;
  const LANGS = __LANGS__;
  const LANG = __LANG__;
  const PLUGINS = __PLUGINS__;
  const MIMES = __MIMES__;
  const PDF = __PDF__;
  const HAS_UAD = __HAS_UAD__;
  const UAD = __UAD__;
  const UAD_HI = __UAD_HI__;
  const CHROME = __CHROME__;
  const NOTIF = __NOTIF__;
  const MEDIA = __MEDIA__;
  try { Object.defineProperty(Navigator.prototype, 'webdriver', { get: () => false, configurable: true }); } catch (e) {}
  if (PLATFORM !== null) try { Object.defineProperty(Navigator.prototype, 'platform', { get: () => PLATFORM, configurable: true }); } catch (e) {}
  if (HC !== null) try { Object.defineProperty(Navigator.prototype, 'hardwareConcurrency', { get: () => HC, configurable: true }); } catch (e) {}
  if (DM !== null) try { Object.defineProperty(Navigator.prototype, 'deviceMemory', { get: () => DM, configurable: true }); } catch (e) {}
  if (TOUCH !== null) try { Object.defineProperty(Navigator.prototype, 'maxTouchPoints', { get: () => TOUCH, configurable: true }); } catch (e) {}
  if (LANGS !== null) try { Object.defineProperty(Navigator.prototype, 'languages', { get: () => LANGS, configurable: true }); } catch (e) {}
  if (LANG !== null) try { Object.defineProperty(Navigator.prototype, 'language', { get: () => LANG, configurable: true }); } catch (e) {}
  if (PLUGINS !== null) try { Object.defineProperty(Navigator.prototype, 'plugins', { get: () => PLUGINS.map(p => ({name: p.name, filename: p.filename, description: p.description})), configurable: true }); } catch (e) {}
  if (MIMES !== null) try { Object.defineProperty(Navigator.prototype, 'mimeTypes', { get: () => MIMES.map(t => ({type: t})), configurable: true }); } catch (e) {}
  if (PDF !== null) try { Object.defineProperty(Navigator.prototype, 'pdfViewerEnabled', { get: () => PDF, configurable: true }); } catch (e) {}
  try {
    if (HAS_UAD) {
      const uad = { brands: UAD.brands, mobile: UAD.mobile, platform: UAD.platform, getHighEntropyValues: async () => UAD_HI };
      Object.defineProperty(Navigator.prototype, 'userAgentData', { get: () => uad, configurable: true });
    }
  } catch (e) {}
  try {
    if (CHROME === true) window.chrome = { runtime: {}, loadTimes: () => ({}), csi: () => ({}), app: { isInstalled: false } };
    else if (CHROME === false) { try { window.chrome = undefined; } catch (e0) {} try { Object.defineProperty(window, 'chrome', { value: undefined, configurable: true, writable: true }); } catch (e1) {} }
  } catch (e) {}
  try {
    if (NOTIF === true) { if (typeof Notification !== 'undefined') Object.defineProperty(Notification, 'permission', { get: () => 'default', configurable: true }); }
    else if (NOTIF === false) { try { window.Notification = undefined; } catch (e0) {} try { Object.defineProperty(window, 'Notification', { value: undefined, configurable: true, writable: true }); } catch (e1) {} }
  } catch (e) {}
  try { if (MEDIA === true && !navigator.mediaDevices) Object.defineProperty(Navigator.prototype, 'mediaDevices', { get: () => ({ enumerateDevices: async () => [{deviceId:'default',kind:'audioinput',label:'',groupId:''},{deviceId:'default',kind:'audiooutput',label:'',groupId:''},{deviceId:'camera',kind:'videoinput',label:'',groupId:''}], getUserMedia: async () => { throw new DOMException('Permission denied','NotAllowedError'); } }), configurable: true }); } catch (e) {}
  const wrapGL = (proto) => { try {
    if (!proto || !proto.getParameter) return;
    if (EXTS === null && Object.keys(fakeGL).length === 0) return;
    const orig = proto.getParameter;
    const f = function (p) { if (p in fakeGL) { const v = fakeGL[p]; if (Array.isArray(v)) { try { return new Float32Array(v); } catch (e) {} } return v; } return orig.call(this, p); };
    f.toString = () => orig.toString(); proto.getParameter = f;
    if (proto.getSupportedExtensions && EXTS !== null) { const gs = proto.getSupportedExtensions; const ng = () => EXTS.slice(); ng.toString = () => gs.toString(); proto.getSupportedExtensions = ng; }
    if (proto.getExtension) { const ge = proto.getExtension; const nge = function (name) { if (String(name) === 'WEBGL_debug_renderer_info') return {UNMASKED_VENDOR_WEBGL: 37445, UNMASKED_RENDERER_WEBGL: 37446}; return ge.call(this, name); }; nge.toString = () => ge.toString(); proto.getExtension = nge; }
  } catch (e) {} };
  wrapGL(window.WebGLRenderingContext && WebGLRenderingContext.prototype);
  wrapGL(window.WebGL2RenderingContext && WebGL2RenderingContext.prototype);
  try {
    const OBlob = window.Blob;
    window.Blob = new Proxy(OBlob, { construct(t, a, nt) {
      try {
        const opt = a[1] || {};
        if (/javascript/i.test(String(opt.type || ''))) {
          let parts = a[0];
          if (typeof parts === 'string') parts = [parts];
          if (parts && parts.length !== undefined) {
            const out = [WP];
            for (let i = 0; i < parts.length; i++) {
              if (typeof parts[i] === 'string') out.push(parts[i].replace(/\bdebugger\b/g, 'void 0'));
              else out.push(parts[i]);
            }
            a = [out, opt];
          }
        }
      } catch (e) {}
      return Reflect.construct(t, a, nt);
    } });
  } catch (e) {}
  try {
    if (window.OfflineAudioContext && OfflineAudioContext.prototype.startRendering) {
      const o = OfflineAudioContext.prototype.startRendering;
      OfflineAudioContext.prototype.startRendering = function () {
        const p = o.call(this);
        return p && p.then ? p.then((buf) => { try { for (let ch = 0; ch < buf.numberOfChannels; ch++) { const d = buf.getChannelData(ch); for (let i = 0; i < d.length; i += 17) d[i] = d[i] + Math.sin(i * 1.618) * 1e-6; } } catch (e) {} return buf; }) : p;
      };
    }
  } catch (e) {}
  try {
    const gid = CanvasRenderingContext2D.prototype.getImageData;
    CanvasRenderingContext2D.prototype.getImageData = function () {
      const img = gid.apply(this, arguments);
      try { if (img && img.data && img.data.length >= 4) { img.data[0] = (img.data[0] + 1) & 255; } } catch (e) {}
      return img;
    };
    const tdu = HTMLCanvasElement.prototype.toDataURL;
    HTMLCanvasElement.prototype.toDataURL = function (type, quality) {
      try {
        const c = this; if (!c.width || !c.height || c.width > 4096 || c.height > 4096) return tdu.call(c, type, quality);
        const c2 = document.createElement('canvas'); c2.width = c.width; c2.height = c.height;
        const x = c2.getContext('2d'); x.drawImage(c, 0, 0);
        const img = x.getImageData(0, 0, 1, 1); img.data[0] = (img.data[0] + 1) & 255; x.putImageData(img, 0, 0);
        return tdu.call(c2, type, quality);
      } catch (e) { return tdu.call(this, type, quality); }
    };
  } catch (e) {}
})();
"""
    return (tpl.replace("__WORKER_JS__", json.dumps(_worker_js(p))).replace("__FAKEGL__", json.dumps(fg))
            .replace("__EXTS__", json.dumps(exts)).replace("__PLUGINS__", json.dumps(p.get("plugins")))
            .replace("__MIMES__", json.dumps(p.get("mimeTypes"))).replace("__UAD__", json.dumps(uad_obj))
            .replace("__UAD_HI__", json.dumps(hi)).replace("__HAS_UAD__", "true" if brands else "false")
            .replace("__PLATFORM__", json.dumps(p.get("platform"))).replace("__HC__", json.dumps(p.get("hardwareConcurrency")))
            .replace("__DM__", json.dumps(p.get("deviceMemory"))).replace("__TOUCH__", json.dumps(p.get("maxTouchPoints")))
            .replace("__LANGS__", json.dumps(p.get("languages"))).replace("__LANG__", json.dumps(p.get("language")))
            .replace("__PDF__", json.dumps(p.get("pdfViewerEnabled")))
            .replace("__CHROME__", json.dumps(chrome)).replace("__NOTIF__", json.dumps(notif))
            .replace("__MEDIA__", json.dumps(media)))


def stealth_for(profile=None):
    """The Playwright context settings for the phone's WebView profile (cloud-fingerprint.js), or None when the
    phone sent no usable profile: the engine then opens the page with Playwright's own defaults."""
    p = normalize_profile(profile)
    if p is None:
        return None
    uad = p.get("uad") or {}
    brands = uad.get("brands") or []
    metadata = None
    if brands:
        metadata = {"brands": brands, "fullVersionList": uad.get("fullVersionList") or [],
                    "mobile": bool(uad.get("mobile", True)), "platform": uad.get("platform") or "",
                    "platformVersion": uad.get("platformVersion") or "", "architecture": uad.get("architecture") or "",
                    "model": uad.get("model") or "", "bitness": uad.get("bitness") or "", "wow64": bool(uad.get("wow64", False))}
    langs = p.get("languages") or []
    win = p.get("window") if isinstance(p.get("window"), dict) else {}
    dpr = 2.0
    try:
        v = float(win.get("devicePixelRatio"))
        if 0.5 <= v <= 5:
            dpr = v
    except Exception:
        pass
    locale = p.get("language") or (langs[0] if langs else None)
    tz = p.get("tz") if isinstance(p.get("tz"), str) and p.get("tz") and len(p["tz"]) < 64 else None
    scr = p.get("screen") if isinstance(p.get("screen"), dict) else {}
    screen = None
    try:
        if 100 <= float(scr.get("width", 0)) <= 8000 and 100 <= float(scr.get("height", 0)) <= 8000:
            screen = {"width": int(scr["width"]), "height": int(scr["height"])}
    except Exception:
        screen = None
    return {"profile": p, "ua": p["ua"], "platform": p.get("platform"), "metadata": metadata,
            "accept_language": ",".join(langs[:4]) if langs else None, "locale": locale, "timezone": tz,
            "dpr": dpr, "screen": screen, "js": _main_js(p)}


class PlaywrightEngine:
    def __init__(self, pw, kind):
        self.pw, self.kind, self.browser = pw, kind, None
        self.on_exit = None

    async def start(self):
        t = time.time()
        self.cleaned = clean_stale_profiles()
        if self.kind == "chromium":
            args = []
            if SPKI.exists():                         # trust the local lab's own certificate (lab hosts only)
                args.append("--ignore-certificate-errors-spki-list=" + SPKI.read_text().strip())
            # the full browser in new headless mode, not the stripped headless shell: the shell loses seeded Cache Storage
            # (functional; its User-Agent still says HeadlessChrome). A Chrome for Testing build matching the phones
            # (RELAY_CLOUD_CHROMIUM_EXECUTABLE, or the image's /opt/chrome) is preferred for TLS/HTTP2/JS parity.
            args += ["--disable-blink-features=AutomationControlled"]
            pinned = "/opt/chrome/chrome-linux64/chrome"
            exe = os.environ.get("RELAY_CLOUD_CHROMIUM_EXECUTABLE") or (pinned if Path(pinned).exists() else None)
            if exe and Path(exe).exists():
                self.browser = await self.pw.chromium.launch(args=args, executable_path=exe, ignore_default_args=["--enable-automation"])
            else:
                self.browser = await self.pw.chromium.launch(args=args, channel="chromium", ignore_default_args=["--enable-automation"])
        else:
            self.browser = await self.pw.webkit.launch()
        self.start_ms = int((time.time() - t) * 1000)
        return self

    async def open(self, ua, viewport, notify, site=None, profile=None):
        st = stealth_for(profile)
        kw = {"viewport": {"width": int(viewport["width"]), "height": int(viewport["height"])},
              "device_scale_factor": st["dpr"] if st else 2, "has_touch": True,
              # a service worker's requests would not pass the request guard: none run in a cloud page
              "service_workers": "block"}
        # A certificate WebKit cannot verify is accepted only in a session of a configured lab site (WebKit has no
        # SPKI pin switch, and the switch is per context, so it covers that session's other hosts too: the lab's pages
        # load their SDKs from public CDNs, which must keep working). Production has no lab hosts.
        lab_tls = self.kind != "chromium" and bool(site) and NP.tls_errors_allowed(site)
        if self.kind == "chromium":
            kw["is_mobile"] = True
        elif lab_tls:
            kw["ignore_https_errors"] = True
        if st:
            if st.get("locale"):
                kw["locale"] = st["locale"]
            if st.get("timezone"):
                kw["timezone_id"] = st["timezone"]
            kw["user_agent"] = ua or st["ua"]
            if st.get("screen"):
                kw["screen"] = st["screen"]
        elif ua:
            kw["user_agent"] = ua
        profile = None
        if self.kind == "webkit":
            # WebKit's ephemeral contexts drop Cache Storage records on the next navigation (the cache name survives, its
            # entries do not; measured on Linux WPE and macOS): a persistent profile per session, deleted on close
            profile = tempfile.mkdtemp(prefix="ch-wk-", dir=os.environ.get("CH_PROFILES") or None)
            (Path(profile) / ".relay-owner").write_text(str(os.getpid()))
            try:
                ctx = await self.pw.webkit.launch_persistent_context(profile, **kw)
            except Exception:
                shutil.rmtree(profile, ignore_errors=True)
                raise
        else:
            ctx = await self.browser.new_context(**kw)
        if st:
            try:
                await ctx.add_init_script(st["js"])
            except Exception:
                pass
        s = PWSession(self, ctx, notify)
        s.profile = profile
        s.stealth = st

        def refuse(why):
            s.blocked.append(why)
            del s.blocked[:-20]

        async def guard(route):
            # Every request of the session (pages, frames, popups, subresources): http(s) to public hosts only, or a
            # configured lab host (netpolicy.py). The browser request is passed on with route.continue_() rather than
            # replayed through route.fetch(): a replayed request loses Sec-Fetch-* / Priority and gets Playwright's
            # own Accept-Encoding (gzip,deflate,br), which anti-bot services (Servicepipe, Qrator) score as not a
            # browser. Redirect targets are checked in on_response below.
            req = route.request
            url = req.url
            ok, why = await NP.check_url(url)
            if not ok:
                refuse(why)
                await route.abort("blockedbyclient")
                return
            try:
                await route.continue_()
            except Exception:
                pass

        def on_response(resp):
            try:
                if 300 <= resp.status < 400 and resp.headers.get("location"):
                    nxt = urljoin(resp.url, resp.headers["location"])
                    task = asyncio.create_task(NP.check_url(nxt))
                    task.add_done_callback(lambda t: (not t.cancelled() and t.exception() is None and
                                                      (not t.result()[0] and refuse(t.result()[1]))))
            except Exception:
                pass

        async def guard_ws(ws):
            ok, _ = await NP.check_url("http" + ws.url[2:] if ws.url.startswith("ws") else ws.url)
            if ok:
                ws.connect_to_server()
            else:
                await ws.close()

        try:
            await ctx.route("**/*", guard)
            ctx.on("response", on_response)
            if hasattr(ctx, "route_web_socket"):
                await ctx.route_web_socket("**/*", guard_ws)
            await ctx.expose_binding("__relayNotifyBinding", lambda src, body: notify({"page": 0, "body": body}))
            await ctx.add_init_script(CLOUD_PRELUDE + "globalThis.__relayNotify = (x) => globalThis.__relayNotifyBinding(x);")
            await ctx.add_init_script(OBSERVER_JS)
            # a persistent context opens with its first page (closing it would end the browser): use that one
            s.page = ctx.pages[0] if (profile and ctx.pages) else await ctx.new_page()
        except Exception:
            await s.close()                              # never leak a context (or its profile) that did not open
            raise
        s.pages.append(s.page)
        s.watch(s.page)
        await s.apply_ua(s.page)
        ctx.on("page", s.on_popup)
        return s


class PWSession(EngineSession):
    def __init__(self, engine, ctx, notify):
        self.engine, self.ctx, self.notify = engine, ctx, notify
        self.kind = engine.kind
        self.pages, self.page, self.cdp = [], None, None
        self.visited = []
        self.blocked = []           # why requests were refused (netpolicy), the last 20

    async def apply_ua(self, p):
        """Chromium: make the UA-CH headers match the Android WebView UA (Playwright's context override leaves
        sec-ch-ua at HeadlessChrome of the bundled build). Done through a per-page CDP session that stays open."""
        if self.kind != "chromium":
            return
        st = getattr(self, "stealth", None)
        if not st:
            return
        try:
            payload = {"userAgent": st["ua"]}
            if st.get("accept_language"):
                payload["acceptLanguage"] = st["accept_language"]
            if st.get("platform"):
                payload["platform"] = st["platform"]
            if st.get("metadata"):
                payload["userAgentMetadata"] = st["metadata"]
            cdp = await self.ctx.new_cdp_session(p)
            await cdp.send("Network.setUserAgentOverride", payload)
            self._ua_sessions = getattr(self, "_ua_sessions", {})
            self._ua_sessions[p] = cdp
        except Exception:
            pass

    def watch(self, p):
        p.on("framenavigated", lambda fr: fr == p.main_frame and self._nav(p, fr.url))

    def _nav(self, p, url):
        if url.startswith("http"):
            self.visited.append(url)
            del self.visited[:-50]
        self.notify({"event": "nav", "url": url, "page": self.pages.index(p) if p in self.pages else -1})

    def on_popup(self, p):
        if p in self.pages:
            return
        self.pages.append(p)
        self.watch(p)
        try:
            asyncio.get_event_loop().create_task(self.apply_ua(p))
        except Exception:
            pass
        p.on("close", lambda: self.pages.remove(p) if p in self.pages else None)
        self.notify({"event": "popup", "url": p.url})

    @property
    def top(self):
        return self.pages[-1] if self.pages else self.page

    async def eval(self, code, args=None, page=None):
        p = self.top if page is None else page
        return await p.evaluate(body_fn(code, args or {}), args or {})

    async def goto(self, url, timeout=25):
        t = time.time()
        status = None
        ok, why = await NP.check_url(url)
        if not ok:
            return {"url": self.page.url, "status": f"blocked: {why}", "blocked": why, "ms": 0}
        try:
            r = await self.page.goto(url, wait_until="load", timeout=timeout * 1000)
            status = r.status if r else None
        except Exception as e:
            status = f"error {type(e).__name__}"
        return {"url": self.page.url, "status": status, "ms": int((time.time() - t) * 1000)}

    async def cookies(self):
        return [from_pw_cookie(c) for c in await self.ctx.cookies()]

    async def set_cookies(self, cookies):
        """One at a time with read-back, so one cookie the engine rejects cannot take the others with it."""
        ok, failed = [], []
        for c in cookies:
            try:
                await self.ctx.add_cookies([to_pw_cookie(c, self.kind)])
                ok.append(c)
            except Exception as e:
                failed.append({"name": c["name"], "domain": c["domain"], "why": type(e).__name__})
        have = {(c["name"], c["domain"].lstrip("."), c.get("path") or "/") for c in await self.cookies()}
        dropped = [{"name": c["name"], "domain": c["domain"], "why": "not in the jar after import (evicted or rejected)"}
                   for c in ok if (c["name"], c["domain"].lstrip("."), c.get("path") or "/") not in have]
        return {"set": len(ok) - len(dropped), "failed": failed + dropped}

    async def delete_cookies(self, cookies):
        n = 0
        for c in cookies:
            try:
                await self.ctx.clear_cookies(name=c["name"], domain=c["domain"], path=c.get("path") or "/")
                n += 1
            except Exception:
                pass
        return n

    async def seed_origin(self, origin, data, replace=False):
        # always the main tab: sessionStorage is per tab, so a helper page would seed the wrong one
        p = self.page
        seed_url = origin + "/__relay_seed__"

        async def fulfil(route):
            await route.fulfill(status=200, content_type="text/html", body="<!doctype html><title>seed</title>")
        await p.route(seed_url, fulfil)
        try:
            await p.goto(seed_url)
            r = await p.evaluate(body_fn(TRANSFER_JS + "\nreturn await __relayT.seed(data, opts);", {"data": 1, "opts": 1}),
                                 {"data": data, "opts": {"replace": replace}})
        finally:
            await p.unroute(seed_url)
        return r

    async def snapshot(self, scale="css", quality=50):
        p = self.top
        if self.kind == "chromium":
            if self.cdp is None or getattr(self, "_cdp_page", None) is not p:
                self.cdp, self._cdp_page = await self.ctx.new_cdp_session(p), p
            params = {"format": "jpeg", "quality": quality, "optimizeForSpeed": True}
            if scale == "device":
                m = (await self.cdp.send("Page.getLayoutMetrics"))["cssVisualViewport"]
                params["clip"] = {"x": m["pageX"], "y": m["pageY"], "width": m["clientWidth"], "height": m["clientHeight"], "scale": 2}
            r = await asyncio.wait_for(self.cdp.send("Page.captureScreenshot", params), 4)
            return base64.b64decode(r["data"])
        return await p.screenshot(type="jpeg", quality=quality, scale="device" if scale == "device" else "css", timeout=4000,
                                  animations="allow", caret="initial")

    async def input(self, ev):
        p = self.top
        vp = p.viewport_size or {"width": 390, "height": 844}
        k = ev.get("type")
        if k == "tap":
            await p.touchscreen.tap(ev["x"] * vp["width"], ev["y"] * vp["height"])
        elif k == "scroll":
            await p.mouse.move(vp["width"] / 2, vp["height"] / 2)
            await p.mouse.wheel(0, float(ev.get("dy", 0)))
        elif k == "text":
            await p.keyboard.type(ev.get("text", ""))
        elif k == "key":
            await p.keyboard.press(ev.get("key", "Enter"))
        elif k == "back":
            await p.go_back(wait_until="commit")

    async def bot(self, a):
        p = self.top
        op = a["op"]
        if op == "goto":
            return await self.goto(a["url"])
        if op == "click":
            await p.click(a["selector"], timeout=10000)
        elif op == "fill":
            await p.fill(a["selector"], a.get("text", ""), timeout=10000)
        elif op == "type":
            if a.get("selector"):
                await p.click(a["selector"], timeout=10000)
            await p.keyboard.type(a.get("text", ""), delay=float(a.get("delay", 30)))
        elif op == "press":
            await p.keyboard.press(a.get("key", "Enter"))
        elif op == "wait":
            if a.get("selector"):
                await p.wait_for_selector(a["selector"], timeout=float(a.get("ms", 10000)))
            else:
                await asyncio.sleep(float(a.get("ms", 1000)) / 1000)
        elif op == "js":
            return {"result": await self.eval(a["code"], a.get("args") or {})}
        return {}

    async def exec_command(self, event, eval_state=None, timeout=60):
        """One bot command through the phone's executor ported to Python (executor_py, the Standard tier): the result
        object as the phone would post it. One executor per session, as the Mac tier's, so the index map holds across
        commands."""
        import executor_py
        if getattr(self, "agent", None) is None:
            self.agent = executor_py.PyExecutor()
        return await asyncio.wait_for(self.agent.execute(self.top, event, eval_state or {}), timeout + 15)

    async def interrupt(self, reason):
        if getattr(self, "agent", None) is not None:
            self.agent.interrupt(reason)

    async def url(self):
        p = self.top
        try:
            title = await p.title()
        except Exception:
            title = ""
        return {"url": p.url, "title": title, "pages": len(self.pages)}

    async def history(self):
        if self.kind == "chromium":
            try:
                cdp = await self.ctx.new_cdp_session(self.page)
                h = await cdp.send("Page.getNavigationHistory")
                await cdp.detach()
                return [e["url"] for e in h["entries"][: h["currentIndex"]] if e["url"].startswith("http")][-5:]
            except Exception:
                pass
        return [u for u in self.visited[:-1]][-5:]

    async def replay_history(self, urls):
        for u in urls[-3:]:
            await self.goto(u, timeout=15)

    async def memory_mb(self):
        return None

    async def close(self):
        try:
            await self.ctx.close()
        except Exception:
            pass
        if getattr(self, "profile", None):
            shutil.rmtree(self.profile, ignore_errors=True)


# ------------------------------------------------------------------------------------------------ the Mac's WKWebView

class MacWKEngine:
    """The macwk_engine helper: one process, many sessions, JSON lines."""
    kind = "macwk"
    BIN = Path(os.environ.get("RELAY_CLOUD_MACWK", str(Path.home() / "relay-builds/cloudhandoff-cloud/macwk_engine")))

    def __init__(self):
        self.proc, self.seq, self.waiting, self.listeners = None, 0, {}, {}
        self.on_exit = None        # async callback: the helper ended (its sessions with it)
        self.alive = False
        self.closing = False

    async def start(self):
        t = time.time()
        await self._spawn()
        await self.call("ping")
        self.start_ms = int((time.time() - t) * 1000)
        return self

    async def _spawn(self):
        self.proc = await asyncio.create_subprocess_exec(str(self.BIN), stdin=asyncio.subprocess.PIPE,
                                                         stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                                                         limit=64 << 20)
        self.alive = True
        asyncio.create_task(self._read(self.proc))

    async def _read(self, proc):
        while True:
            line = await proc.stdout.readline()
            if not line:
                if proc is not self.proc:
                    return
                self.alive = False
                for f in self.waiting.values():
                    if not f.done():
                        f.set_exception(RuntimeError("macwk helper exited"))
                self.waiting.clear()
                self.listeners.clear()
                if not self.closing:
                    asyncio.create_task(self._respawn())
                return
            try:
                m = json.loads(line)
            except Exception:
                continue
            if "id" in m and m["id"] in self.waiting:
                self.waiting.pop(m["id"]).set_result(m)
            elif "event" in m:
                cb = self.listeners.get(m.get("session"))
                if cb:
                    cb(m)

    async def _respawn(self):
        """The helper ended (a crash, a kill): its sessions are gone. The service gives their sites back; the helper
        starts again (1 s, doubling up to a minute)."""
        if self.on_exit:
            try:
                await self.on_exit()
            except Exception:
                pass
        delay = 1.0
        while not self.closing:
            await asyncio.sleep(delay)
            try:
                await self._spawn()
                await self.call("ping")
                return
            except Exception:
                delay = min(60.0, delay * 2)

    async def call(self, cmd, **kw):
        if not self.alive:
            raise RuntimeError("macwk helper is not running")
        self.seq += 1
        f = asyncio.get_running_loop().create_future()
        self.waiting[self.seq] = f
        self.proc.stdin.write((json.dumps({"id": self.seq, "cmd": cmd, **kw}) + "\n").encode())
        await self.proc.stdin.drain()
        m = await asyncio.wait_for(f, kw.get("timeout", 30) + 15)
        if not m.get("ok"):
            raise RuntimeError(f"macwk {cmd}: {m.get('error')}")
        return m

    async def open(self, ua, viewport, notify, site=None):
        # the helper applies the address rule itself (a navigation policy and a content rule list) and accepts an
        # unverifiable certificate only for the configured lab hosts (RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS, inherited)
        self.seq += 1
        sid = f"s{self.seq}-{int(time.time())}"
        s = MacWKSession(self, sid, notify)
        self.listeners[sid] = s.on_event
        prelude = CLOUD_PRELUDE + "globalThis.__relayNotify = (x) => window.webkit.messageHandlers.relay.postMessage(x);"
        scripts = [prelude, OBSERVER_JS]
        await self.call("open", session=sid, ua=ua, viewport=viewport, initScripts=scripts)
        return s


class MacWKSession(EngineSession):
    kind = "macwk"

    def __init__(self, engine, sid, notify):
        self.engine, self.sid, self.notify = engine, sid, notify
        self.visited, self.pages = [], 1

    def on_event(self, m):
        ev = m.get("event")
        if ev == "message":
            self.notify({"page": m.get("page", 0), "body": m.get("body")})
        elif ev == "nav":
            u = m.get("url") or ""
            if u.startswith("http"):
                self.visited.append(u)
                del self.visited[:-50]
            self.notify({"event": "nav", "url": u})
        elif ev == "popup":
            self.pages += 1
            self.notify({"event": "popup", "url": m.get("url")})
        elif ev == "pageClosed":
            self.pages = max(1, self.pages - 1)

    async def exec_command(self, event, eval_state=None, timeout=60):
        """One bot command through the app's own executor (macwk_engine links RelayAgentBrowser): the result object
        as the phone would post it."""
        r = await self.engine.call("exec", session=self.sid, command=event, eval=eval_state or {}, timeout=timeout)
        return r.get("result") or {"ok": False, "error": "no_result"}

    async def interrupt(self, reason):
        await self.engine.call("interrupt", session=self.sid, reason=reason)

    async def eval(self, code, args=None, page=None):
        kw = {"session": self.sid, "code": code, "args": args or {}}
        if page is not None:
            kw["page"] = page
        return (await self.engine.call("eval", **kw)).get("result")

    async def goto(self, url, timeout=25):
        t = time.time()
        ok, why = await NP.check_url(url)
        if not ok:
            return {"url": None, "status": f"blocked: {why}", "blocked": why, "ms": 0}
        try:
            m = await self.engine.call("load", session=self.sid, page=0, url=url, timeout=timeout)
            return {"url": m.get("url"), "status": None, "ms": int((time.time() - t) * 1000)}
        except Exception as e:
            return {"url": url, "status": f"error {e}", "ms": int((time.time() - t) * 1000)}

    async def cookies(self):
        cs = (await self.engine.call("cookies", session=self.sid)).get("cookies", [])
        for c in cs:
            c.setdefault("hostOnly", not c["domain"].startswith("."))
        return cs

    async def set_cookies(self, cookies):
        m = await self.engine.call("setCookies", session=self.sid, cookies=cookies)
        have = {(c["name"], c["domain"].lstrip("."), c.get("path") or "/") for c in await self.cookies()}
        dropped = [{"name": c["name"], "domain": c["domain"], "why": "not in the jar after import"}
                   for c in cookies if (c["name"], c["domain"].lstrip("."), c.get("path") or "/") not in have]
        return {"set": len(cookies) - len(dropped), "failed": dropped}

    async def delete_cookies(self, cookies):
        return (await self.engine.call("deleteCookies", session=self.sid, cookies=cookies)).get("deleted", 0)

    async def seed_origin(self, origin, data, replace=False):
        await self.engine.call("loadHTML", session=self.sid, page=0, baseURL=origin + "/__relay_seed__")
        return await self.eval(TRANSFER_JS + "\nreturn await __relayT.seed(data, opts);", {"data": data, "opts": {"replace": replace}}, page=0)

    async def snapshot(self, scale="css", quality=50):
        m = await self.engine.call("snapshot", session=self.sid, scale=2 if scale == "device" else 1, quality=quality)
        return base64.b64decode(m["jpeg"])

    async def _vp(self):
        return await self.eval("return {w: innerWidth, h: innerHeight};")

    async def input(self, ev):
        k = ev.get("type")
        if k == "tap":
            vp = await self._vp()
            await self.engine.call("tap", session=self.sid, x=ev["x"] * vp["w"], y=ev["y"] * vp["h"])
        elif k == "scroll":
            await self.engine.call("scroll", session=self.sid, dy=float(ev.get("dy", 0)))
        elif k == "text":
            await self.engine.call("type", session=self.sid, text=ev.get("text", ""))
        elif k == "key":
            await self.engine.call("key", session=self.sid, key=ev.get("key", "Enter"))
        elif k == "back":
            await self.eval("history.back(); return true;")

    async def bot(self, a):
        op = a["op"]
        if op == "goto":
            return await self.goto(a["url"])
        if op == "click":
            r = await self.eval("const e = document.querySelector(sel); if (!e) return false; e.scrollIntoView({block: 'center'}); "
                                "const b = e.getBoundingClientRect(); return {x: b.left + b.width / 2, y: b.top + b.height / 2};",
                                {"sel": a["selector"]})
            if not r:
                raise RuntimeError("no element " + a["selector"])
            await self.engine.call("tap", session=self.sid, x=r["x"], y=r["y"])
        elif op == "fill":
            await self.eval(TRANSFER_JS + "\nreturn await __relayT.restoreState({fields: [{sel, kind: 'input', value}]});",
                            {"sel": a["selector"], "value": a.get("text", "")})
        elif op == "type":
            if a.get("selector"):
                await self.bot({"op": "click", "selector": a["selector"]})
            await self.engine.call("type", session=self.sid, text=a.get("text", ""))
        elif op == "press":
            await self.engine.call("key", session=self.sid, key=a.get("key", "Enter"))
        elif op == "wait":
            if a.get("selector"):
                end = time.time() + float(a.get("ms", 10000)) / 1000
                while time.time() < end and not await self.eval("return !!document.querySelector(s);", {"s": a["selector"]}):
                    await asyncio.sleep(0.2)
            else:
                await asyncio.sleep(float(a.get("ms", 1000)) / 1000)
        elif op == "js":
            return {"result": await self.eval(a["code"], a.get("args") or {})}
        return {}

    async def url(self):
        m = await self.engine.call("state", session=self.sid)
        pages = m.get("pages") or [{}]
        top = pages[m.get("top", 0)] if pages else {}
        return {"url": top.get("url"), "title": top.get("title"), "pages": len(pages)}

    async def history(self):
        return self.visited[:-1][-5:]

    async def replay_history(self, urls):
        for u in urls[-3:]:
            await self.goto(u, timeout=15)

    async def close(self):
        try:
            await self.engine.call("close", session=self.sid)
        except Exception:
            pass
        self.engine.listeners.pop(self.sid, None)


# ------------------------------------------------------------------------------------------------ the iOS Simulator's WKWebView

class IOSSimEngine(MacWKEngine):
    """The prototype app in executor mode (CH_EXECUTOR=1) on a second simulator: iOS WKWebView, the phone's engine.
    Same command protocol as macwk, carried over the server's HTTP queue (/v1/exec/next, /v1/exec/result)."""
    kind = "iossim"

    def __init__(self, server):
        super().__init__()
        self.server = server

    async def start(self):
        t = time.time()
        await self.call("ping", timeout=20)
        self.start_ms = int((time.time() - t) * 1000)
        return self

    async def call(self, cmd, **kw):
        self.seq += 1
        m = await self.server.exec_call({"id": self.seq, "cmd": cmd, **kw}, kw.get("timeout", 30) + 15)
        for ev in m.pop("events", []) or []:
            cb = self.listeners.get(ev.get("session"))
            if cb:
                cb(ev)
        if not m.get("ok"):
            raise RuntimeError(f"iossim {cmd}: {m.get('error')}")
        return m
