// Document-start observer, installed on the phone's pages and the cloud's (page world, main frame). It records, without
// sending anything anywhere:
//   - the origins the page talks to (fetch, XHR, WebSocket), so cookies of sibling API hosts can move too;
//   - the Authorization header values the page sends, so an export can tell whether the token lives only in page
//     memory (not in any storage or script-visible cookie): then a fresh tab cannot rebuild it;
//   - navigator.credentials requests (passkeys/WebAuthn): in the cloud they are refused and reported, so the session
//     can be handed back to the phone, which holds the passkey.
(function () {
  if (globalThis.__relayObs) return;
  const origins = new Set(), auth = [];
  let authFailures = 0, apiCalls = 0;   // 401/403 answers to the page's own API calls: a generic "signed out" signal
  let lastAuth = null;                  // the latest answer that says something about the session: 'ok' (2xx) or 'denied' (401/403)
  let credentialRequests = 0;
  function note(url) { try { origins.add(new URL(url, location.href).origin); } catch (e) {} }
  function noteAuth(v) { if (typeof v === 'string' && v.length > 12) { const t = v.replace(/^(Bearer|DPoP|Token)\s+/i, ''); if (!auth.includes(t)) { auth.push(t); if (auth.length > 8) auth.shift(); } } }
  const f = globalThis.fetch;
  if (f) globalThis.fetch = function (input, init) {
    try {
      note(typeof input === 'string' ? input : (input && input.url));
      const h = (init && init.headers) || (input && input.headers);
      if (h) { const a = h instanceof Headers ? h.get('Authorization') : (h.Authorization || h.authorization); noteAuth(a); }
    } catch (e) {}
    const p = f.apply(this, arguments);
    p.then(r => { apiCalls++; if (r.status === 401 || r.status === 403) { authFailures++; lastAuth = 'denied'; } else if (r.status < 300) lastAuth = 'ok'; }, () => {});
    return p;
  };
  const xo = XMLHttpRequest.prototype.open, xs = XMLHttpRequest.prototype.setRequestHeader;
  XMLHttpRequest.prototype.open = function (m, u) { note(u); this.addEventListener('loadend', () => { apiCalls++; if (this.status === 401 || this.status === 403) { authFailures++; lastAuth = 'denied'; } else if (this.status && this.status < 300) lastAuth = 'ok'; }); return xo.apply(this, arguments); };
  XMLHttpRequest.prototype.setRequestHeader = function (k, v) { if (/^authorization$/i.test(k)) noteAuth(v); return xs.apply(this, arguments); };
  if (globalThis.WebSocket) { const W = globalThis.WebSocket; globalThis.WebSocket = function (u, p) { note(String(u).replace(/^ws/, 'http')); return new W(u, p); }; globalThis.WebSocket.prototype = W.prototype; Object.assign(globalThis.WebSocket, W); }
  const cloud = !!globalThis.__relayCloud;
  // Insecure contexts (plain HTTP) and some headless engines have no navigator.credentials: a stand-in with a
  // prototype of its own, so a passkey request still hands back. Never patch Object.prototype: a stand-in that was a
  // plain object made getPrototypeOf() return Object.prototype, which put get()/create() on every object in the page
  // and broke SPAs (measured: the OIDC SPA and Juice Shop over HTTP, 2026-12-05).
  if (cloud && !navigator.credentials) {
    function RelayCredentials() {}
    RelayCredentials.prototype.get = function () { return Promise.reject(new DOMException('unsupported', 'NotSupportedError')); };
    RelayCredentials.prototype.create = function () { return Promise.reject(new DOMException('unsupported', 'NotSupportedError')); };
    const stub = new RelayCredentials();
    try { Object.defineProperty(Navigator.prototype, 'credentials', {get: () => stub, configurable: true}); } catch (e) {}
  }
  if (navigator.credentials && cloud) {
    // patch the prototype, not the instance: WebKit can collect the navigator.credentials wrapper and hand out a
    // fresh one, which drops instance-level patches (measured: gone within ~1.5 s)
    const proto = Object.getPrototypeOf(navigator.credentials);
    if (proto && proto !== Object.prototype) for (const m of ['get', 'create']) {
      const orig = proto[m];
      Object.defineProperty(proto, m, {configurable: true, writable: true, value: function (o) {
        if (o && o.publicKey) {
          credentialRequests++;
          if (o.mediation === 'conditional') return new Promise(() => {});      // autofill UI: never resolves, never hands back
          try { globalThis.__relayNotify && globalThis.__relayNotify({type: 'passkey', method: m, origin: location.origin}); } catch (e) {}
          return Promise.reject(new DOMException('The passkey is on the phone: handing back', 'NotAllowedError'));
        }
        return orig ? orig.call(this, o) : Promise.reject(new DOMException('unsupported', 'NotSupportedError'));
      }});
    }
  }
  // Auto mode (phone only): tell the app when the page's state changes, so it streams a delta to the cloud's shadow
  // right away (and pauses the page's network calls once it has handed the page over).
  const sync = globalThis.webkit && webkit.messageHandlers && webkit.messageHandlers.relaySync;
  let paused = false, release = null, gate = null;
  if (sync && !cloud) {
    let timer = null;
    const post = (kind, delay) => { clearTimeout(timer); timer = setTimeout(() => { try { sync.postMessage(kind); } catch (e) {} }, delay); };
    const S = Storage.prototype;
    for (const m of ['setItem', 'removeItem', 'clear']) { const o = S[m]; S[m] = function () { const r = o.apply(this, arguments); post('storage', 0); return r; }; }
    if (globalThis.IDBObjectStore) for (const m of ['put', 'add', 'delete', 'clear']) { const o = IDBObjectStore.prototype[m]; if (o) IDBObjectStore.prototype[m] = function () { const r = o.apply(this, arguments); post('big', 150); return r; }; }
    if (globalThis.Cache) for (const m of ['put', 'add', 'addAll', 'delete']) { const o = Cache.prototype[m]; if (o) Cache.prototype[m] = function () { const p = o.apply(this, arguments); Promise.resolve(p).then(() => post('big', 150), () => {}); return p; }; }
    addEventListener('scroll', () => post('state', 300), {passive: true, capture: true});
    addEventListener('input', () => post('state', 300), {capture: true});
    // paused: new network calls wait (a refresh-token rotation must not happen behind the cloud's back)
    globalThis.__relayPause = (on) => {
      paused = !!on;
      if (paused && !gate) gate = new Promise(r => { release = r; });
      if (!paused && release) { release(); gate = null; release = null; }
      return paused;
    };
    const pf = globalThis.fetch;
    globalThis.fetch = function () { const a = arguments, t = this; return paused ? gate.then(() => pf.apply(t, a)) : pf.apply(t, a); };
    const xsend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.send = function () { const a = arguments; if (paused) { gate.then(() => xsend.apply(this, a)); return; } return xsend.apply(this, a); };
  }
  globalThis.__relayObs = {
    report(dumped) {
      const hay = [JSON.stringify(dumped.ls || {}), JSON.stringify(dumped.ss || {}), JSON.stringify(dumped.idb || []), document.cookie].join('\n');
      let cacheText = ''; try { cacheText = (dumped.cache || []).map(c => c.entries.map(e => atob(e.b)).join('')).join(''); } catch (e) {}
      const memoryOnly = auth.filter(t => !hay.includes(t) && !cacheText.includes(t)).length;
      return {origins: [...origins], authHeaders: auth.length, memoryOnlyTokens: memoryOnly, credentialRequests, authFailures, apiCalls};
    },
    counts() { return {authFailures, apiCalls, lastAuth}; }
  };
})();
