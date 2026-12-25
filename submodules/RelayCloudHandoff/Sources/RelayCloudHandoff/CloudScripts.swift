import Foundation

// The page-side scripts of the hand-off, as Swift strings (the package has no resources; RelayAgentBrowser embeds its
// page script the same way). Ported from the prototype's shared library (~/Developer/relay-cloud-handoff/shared):
// transfer.js is the same code the cloud engines run, plus `seedStores` (the take-back's per-store IndexedDB merge;
// version 4 so an older copy in a page is replaced); the sync hooks are observer.js with the message handler named
// `relayCloudSync`. Neither ever logs or sends a value: the app reads them through `callAsyncJavaScript`.
public enum CloudScripts {
    /// Read these settings in the existing dump call. An unavailable property cannot fail the dump.
    static let deviceProfileExpression = #"""
    (() => {
      const read = f => { try { return f(); } catch (_) { return null; } };
      return {
        ua: read(() => navigator.userAgent),
        languages: read(() => Array.from(navigator.languages || []).slice(0, 4)),
        tz: read(() => Intl.DateTimeFormat().resolvedOptions().timeZone),
        screen: read(() => ({width: screen.width, height: screen.height})),
        dpr: read(() => window.devicePixelRatio)
      };
    })()
    """#

    /// The message handler the sync hooks post to: "storage" (localStorage/sessionStorage changed), "big" (IndexedDB or
    /// Cache Storage changed), "state" (scroll, input).
    public static let syncHandlerName = "relayCloudSync"

    /// Marks the hooks' user script (installed once per content controller).
    public static let syncHooksMarker = "/*relay-cloud-sync*/"

    /// Evaluated in the page's main world as the prefix of an async function body; defines `globalThis.__relayT`:
    /// `dump(opts)`, `seed(data, opts)`, `seedStores(dbs)`, `restoreState(ps)`, `pageSignature()`.
    public static let transfer: String = #"""
// The hand-off's page-side transfer library, shared by the phone (WKWebView, bundled in the app) and every cloud
// engine (Playwright, the Mac's WKWebView). Evaluated in the page's main world as the prefix of an async function
// body; it defines globalThis.__relayT. Never logs values.
//
//   dump(opts)       -> {localStorage, sessionStorage, indexedDB, idbSkipped, nonExtractableKeys, cacheStorage,
//                        cacheSkipped, pageState, observed}
//   seed(data, opts) -> writes storage into the current document's origin (a blank document of the origin)
//   restoreState(ps) -> scroll and form fields on the loaded page
//   pageSignature()  -> what a generic login-page detector needs (password field, path, title)
(function () {
  if (globalThis.__relayT && globalThis.__relayT.v === 4) return;
  const T = {v: 4};
  const MAX_BODY = 1 << 20;

  function b64(u8) {                       // chunked: no argument-count limit on large buffers
    let s = '';
    for (let i = 0; i < u8.length; i += 0x8000) s += String.fromCharCode.apply(null, u8.subarray(i, i + 0x8000));
    return btoa(s);
  }
  function unb64(s) { const b = atob(s); const u = new Uint8Array(b.length); for (let i = 0; i < b.length; i++) u[i] = b.charCodeAt(i); return u; }
  const TA = ['Int8Array', 'Uint8Array', 'Uint8ClampedArray', 'Int16Array', 'Uint16Array', 'Int32Array', 'Uint32Array',
              'Float32Array', 'Float64Array', 'BigInt64Array', 'BigUint64Array'];

  class NotPortable extends Error {}

  async function enc(v, depth = 0) {
    if (depth > 40) throw new NotPortable('nesting too deep');
    if (v === null || v === undefined) return v === undefined ? {__t: 'undef'} : null;
    const t = typeof v;
    if (t === 'bigint') return {__t: 'bigint', v: v.toString()};
    if (t !== 'object') return v;
    if (typeof CryptoKey !== 'undefined' && v instanceof CryptoKey) {
      if (!v.extractable) throw new NotPortable('non-extractable CryptoKey');
      const jwk = await crypto.subtle.exportKey('jwk', v);
      return {__t: 'key', jwk, alg: v.algorithm, usages: v.usages, type: v.type};
    }
    if (v instanceof ArrayBuffer) return {__t: 'ab', b: b64(new Uint8Array(v))};
    if (ArrayBuffer.isView(v)) {
      const name = v.constructor && v.constructor.name;
      return {__t: 'ta', n: TA.includes(name) ? name : 'Uint8Array', b: b64(new Uint8Array(v.buffer, v.byteOffset, v.byteLength))};
    }
    if (v instanceof Date) return {__t: 'date', v: v.getTime()};
    if (v instanceof RegExp) return {__t: 're', s: v.source, f: v.flags};
    if (typeof Blob !== 'undefined' && v instanceof Blob) {
      const u = new Uint8Array(await v.arrayBuffer());
      return {__t: (typeof File !== 'undefined' && v instanceof File) ? 'file' : 'blob', b: b64(u), type: v.type, name: v.name, lm: v.lastModified};
    }
    if (v instanceof Map) { const e = []; for (const [k, x] of v) e.push([await enc(k, depth + 1), await enc(x, depth + 1)]); return {__t: 'map', e}; }
    if (v instanceof Set) { const e = []; for (const x of v) e.push(await enc(x, depth + 1)); return {__t: 'set', e}; }
    if (Array.isArray(v)) { const a = []; for (const x of v) a.push(await enc(x, depth + 1)); return a; }
    const proto = Object.getPrototypeOf(v);
    if (proto !== Object.prototype && proto !== null) throw new NotPortable('class instance ' + (v.constructor && v.constructor.name));
    const o = {};
    for (const k of Object.keys(v)) o[k] = await enc(v[k], depth + 1);
    if ('__t' in o) return {__t: 'obj', o};       // a real property named __t
    return o;
  }

  async function dec(v) {
    if (v === null || typeof v !== 'object') return v;
    if (Array.isArray(v)) { const a = []; for (const x of v) a.push(await dec(x)); return a; }
    switch (v.__t) {
      case 'undef': return undefined;
      case 'bigint': return BigInt(v.v);
      case 'key': return crypto.subtle.importKey('jwk', v.jwk, v.alg, true, v.usages);
      case 'ab': return unb64(v.b).buffer;
      case 'ta': { const u = unb64(v.b); const C = globalThis[v.n] || Uint8Array; return new C(u.buffer, 0, u.byteLength / (C.BYTES_PER_ELEMENT || 1)); }
      case 'date': return new Date(v.v);
      case 're': return new RegExp(v.s, v.f);
      case 'blob': return new Blob([unb64(v.b)], {type: v.type});
      case 'file': return new File([unb64(v.b)], v.name || 'file', {type: v.type, lastModified: v.lm});
      case 'map': { const m = new Map(); for (const [k, x] of v.e) m.set(await dec(k), await dec(x)); return m; }
      case 'set': { const s = new Set(); for (const x of v.e) s.add(await dec(x)); return s; }
      case 'obj': { const o = {}; for (const k of Object.keys(v.o)) o[k] = await dec(v.o[k]); return o; }
    }
    const o = {};
    for (const k of Object.keys(v)) o[k] = await dec(v[k]);
    return o;
  }

  function req(r) { return new Promise((res, rej) => { r.onsuccess = () => res(r.result); r.onerror = () => rej(r.error); }); }

  async function dumpIDB() {
    const out = [], skipped = [];
    let nonExtractable = false;
    if (!indexedDB.databases) return {out, skipped: [{db: '*', reason: 'indexedDB.databases() unavailable'}], nonExtractable};
    for (const info of await indexedDB.databases()) {
      let db;
      try { db = await req(indexedDB.open(info.name)); } catch (e) { skipped.push({db: info.name, reason: 'open failed'}); continue; }
      try {
        const stores = [];
        for (const name of db.objectStoreNames) {
          const tx = db.transaction(name, 'readonly'), st = tx.objectStore(name);
          const indexes = [];
          for (const ix of st.indexNames) { const i = st.index(ix); indexes.push({name: i.name, keyPath: i.keyPath, unique: i.unique, multiEntry: i.multiEntry}); }
          const keys = await req(st.getAllKeys()), vals = await req(st.getAll());
          const records = [];
          for (let i = 0; i < vals.length; i++) records.push({k: await enc(keys[i]), v: await enc(vals[i])});
          stores.push({name, keyPath: st.keyPath, autoIncrement: st.autoIncrement, indexes, records});
        }
        out.push({name: db.name, version: db.version, stores});
      } catch (e) {
        if (e instanceof NotPortable && /CryptoKey/.test(e.message)) nonExtractable = true;
        skipped.push({db: info.name, reason: e instanceof NotPortable ? e.message : 'read failed: ' + (e && e.name)});
      } finally { db.close(); }
    }
    return {out, skipped, nonExtractable};
  }

  // The bytes `s` takes in the sync frame, never fewer: UTF-8, with "/" escaped as JSONSerialization writes it, and
  // room after every "." for the digits it adds to a decimal (0.1 becomes 0.10000000000000001).
  function weigh(s) {
    let n = s.length;
    for (let i = 0; i < s.length; i++) { const c = s.charCodeAt(i); if (c === 46) n += 17; else if (c === 47 || (c > 127 && c < 2048)) n++; else if (c > 2047) n += 2; }
    return n;
  }

  // `room`: the bytes the entries may take. The site can fetch them again, so what does not fit stays behind.
  async function dumpCaches(room = Infinity) {
    const out = [], skipped = [];
    if (typeof caches === 'undefined') return {out, skipped};
    for (const name of await caches.keys()) {
      const c = await caches.open(name), entries = [];
      let partial = false;
      for (const rq of await c.keys()) {
        const r = await c.match(rq);
        if (!r || r.type === 'opaque' || r.type === 'opaqueredirect') { partial = true; continue; }
        const body = new Uint8Array(await r.clone().arrayBuffer());
        if (body.length > MAX_BODY) { partial = true; continue; }
        const entry = {url: rq.url, method: rq.method, status: r.status, headers: [...r.headers.entries()], b: b64(body)};
        if (room !== Infinity) {
          const size = weigh(JSON.stringify(entry)) + 1;
          if (size > room) { partial = true; break; }
          room -= size;
        }
        entries.push(entry);
      }
      out.push({name, entries});
      if (partial) skipped.push({cache: name, reason: 'opaque, over 1 MB or over the transfer limit: entries left out'});
    }
    return {out, skipped};
  }

  function selectorOf(el) {
    if (el.id) return '#' + CSS.escape(el.id);
    if (el.name) {
      const sel = el.tagName.toLowerCase() + '[name="' + el.name.replace(/"/g, '\\"') + '"]' + (el.type === 'radio' ? '[value="' + String(el.value).replace(/"/g, '\\"') + '"]' : '');
      if (document.querySelectorAll(sel).length === 1) return sel;
    }
    const parts = [];
    for (let e = el; e && e !== document.body; e = e.parentElement) {
      const p = e.parentElement; if (!p) break;
      parts.unshift(e.tagName.toLowerCase() + ':nth-child(' + (Array.prototype.indexOf.call(p.children, e) + 1) + ')');
    }
    return 'body > ' + parts.join(' > ');
  }

  function isSecret(el) {
    const ac = (el.getAttribute('autocomplete') || '').toLowerCase();
    return el.type === 'password' || el.type === 'hidden' || ac.includes('one-time-code') || ac.includes('cc-') || ac.includes('password');
  }

  function pageState() {
    const fields = [];
    for (const el of document.querySelectorAll('input, textarea, select')) {
      if (isSecret(el) || el.disabled) continue;
      const type = (el.type || '').toLowerCase();
      if (['submit', 'button', 'reset', 'file', 'image'].includes(type)) continue;
      if (type === 'checkbox' || type === 'radio') { if (el.checked !== el.defaultChecked) fields.push({sel: selectorOf(el), kind: type, checked: el.checked}); continue; }
      const def = el.tagName === 'SELECT' ? null : el.defaultValue;
      if (el.tagName === 'SELECT' ? el.selectedIndex > 0 || [...el.options].some(o => o.selected !== o.defaultSelected) : el.value !== def)
        fields.push({sel: selectorOf(el), kind: el.tagName.toLowerCase(), value: el.value});
    }
    const ce = document.activeElement;
    return {scrollX: scrollX, scrollY: scrollY, fields, focused: ce && ce !== document.body ? selectorOf(ce) : null,
            historyLength: history.length, url: location.href};
  }

  T.pageSignature = function () {
    const pw = [...document.querySelectorAll('input[type=password]')].filter(e => e.offsetParent !== null || e.getClientRects().length);
    return {passwordField: pw.length > 0, path: location.pathname, host: location.host, title: document.title,
            loginPath: /(^|\/)(log-?in|sign-?in|signin|auth|sso|session\/new|account\/login|wp-login\.php|user\/login|authorize)(\/|$|\.|\?)/i.test(location.pathname)};
  };

  T.dump = async function (opts = {}) {
    const startUrl = location.href;
    let storageIncomplete = false;
    const readStorage = name => {
      const out = Object.create(null);
      try {
        const area = globalThis[name];
        for (let i = 0; i < area.length; i++) {
          const key = area.key(i);
          if (key !== null) out[key] = area.getItem(key);
        }
      } catch (e) { storageIncomplete = true; }
      return out;
    };
    const before = [readStorage('localStorage'), readStorage('sessionStorage')];
    const idb = opts.idb === false ? {out: [], skipped: [], nonExtractable: false} : await dumpIDB();
    // A return has one size limit for everything: the databases and storage take their part first.
    const room = opts.room ? Math.max(0, opts.room - weigh(JSON.stringify(idb.out)) - weigh(JSON.stringify(before))) : Infinity;
    const cs = opts.cache === false ? {out: [], skipped: []} : await dumpCaches(room);
    // A redirect, or the completion of a sign-in while IndexedDB was
    // pending, must not combine the new page with an older login.
    const ls = readStorage('localStorage'), ss = readStorage('sessionStorage');
    if (location.href !== startUrl || JSON.stringify(before) !== JSON.stringify([ls, ss])) {
      if (!opts.rechecked) return await T.dump({...opts, rechecked: true});
      // A live page may write its storage on every tick, so a second pass can find it changed again. The storage read
      // last is the newest there is. Only another address means another document.
      if (location.href !== startUrl) storageIncomplete = true;
    }
    const observed = globalThis.__relayObs ? globalThis.__relayObs.report({ls, ss, idb: idb.out, cache: cs.out}) : {origins: []};
    // (embedded frames are not hosts in play: the page must not choose which of the person's sessions leave the phone)
    return {localStorage: ls, sessionStorage: ss, storageIncomplete, indexedDB: idb.out, idbSkipped: idb.skipped, nonExtractableKeys: idb.nonExtractable,
            cacheStorage: cs.out, cacheSkipped: cs.skipped, pageState: opts.page === false ? null : pageState(), observed};
  };

  T.seed = async function (data, opts = {}) {
    const n = {ls: 0, ss: 0, idb: 0, idbRecords: 0, caches: 0, errors: []};
    if (opts.replace) { try { localStorage.clear(); } catch (e) {} try { sessionStorage.clear(); } catch (e) {} }
    for (const [k, v] of Object.entries(data.localStorage || {})) { localStorage.setItem(k, v); n.ls++; }
    for (const [k, v] of Object.entries(data.sessionStorage || {})) { sessionStorage.setItem(k, v); n.ss++; }
    const want = new Set((data.indexedDB || []).map(d => d.name));
    if (opts.replace && (want.size || opts.deleteMissing) && indexedDB.databases) {
      for (const info of await indexedDB.databases()) {
        // replace: databases the other side has are rewritten; databases it deleted go (but never ones it could not export)
        const keep = (data.idbSkipped || []).some(s => s.db === info.name);
        if (!keep && (want.has(info.name) || opts.deleteMissing)) await new Promise(r => { const q = indexedDB.deleteDatabase(info.name); q.onsuccess = q.onerror = q.onblocked = () => r(); });
      }
    }
    for (const db of (data.indexedDB || [])) {
      try {
        const open = indexedDB.open(db.name, db.version || 1);
        open.onupgradeneeded = () => {
          const d = open.result;
          for (const s of db.stores) {
            if (d.objectStoreNames.contains(s.name)) continue;
            const o = {}; if (s.keyPath !== null && s.keyPath !== undefined) o.keyPath = s.keyPath; if (s.autoIncrement) o.autoIncrement = true;
            const st = d.createObjectStore(s.name, o);
            for (const ix of (s.indexes || [])) st.createIndex(ix.name, ix.keyPath, {unique: ix.unique, multiEntry: ix.multiEntry});
          }
        };
        const d = await req(open);
        const names = db.stores.map(s => s.name).filter(x => d.objectStoreNames.contains(x));
        if (names.length) {
          const rows = [];
          for (const s of db.stores) for (const r of s.records) rows.push([s, await dec(r.k), await dec(r.v)]);
          await new Promise((res, rej) => {
            const tx = d.transaction(names, 'readwrite');
            for (const [s, k, v] of rows) { const st = tx.objectStore(s.name); (s.keyPath !== null && s.keyPath !== undefined) ? st.put(v) : st.put(v, k); n.idbRecords++; }
            tx.oncomplete = res; tx.onerror = () => rej(tx.error); tx.onabort = () => rej(tx.error);
          });
        }
        d.close(); n.idb++;
      } catch (e) { n.errors.push('idb ' + db.name + ': ' + (e && e.name)); }
    }
    if (typeof caches !== 'undefined') {
      for (const c of (data.cacheStorage || [])) {
        try {
          if (opts.replace) await caches.delete(c.name);
          const cache = await caches.open(c.name);
          for (const e of c.entries) await cache.put(new Request(e.url, {method: 'GET'}), new Response(unb64(e.b), {status: e.status, headers: e.headers}));
          n.caches++;
        } catch (e) { n.errors.push('cache ' + c.name + ': ' + (e && e.name)); }
      }
    }
    return n;
  };

  T.restoreState = async function (ps) {
    if (!ps) return {fields: 0};
    if (ps.url && ps.url !== location.href) return {fields: 0, changedDocument: true};
    const fields = ps.fields || [];
    const control = f => {
      const el = document.querySelector(f.sel);
      if (!el || el.disabled || isSecret(el) || !['INPUT', 'SELECT', 'TEXTAREA'].includes(el.tagName) ||
          ['submit', 'button', 'reset', 'file', 'image'].includes(el.type)) return null;
      const kind = el.type === 'checkbox' || el.type === 'radio' ? el.type : el.tagName.toLowerCase();
      return kind === f.kind ? el : null;
    };
    // A SPA can mount fields after load. Wait for the whole form before
    // dispatching any edits. Never replay input/change to retry a partial form.
    const deadline = Date.now() + 2400;
    while (fields.length && fields.some(f => !control(f))) {
      if (ps.url && ps.url !== location.href) return {fields: 0, changedDocument: true};
      if (Date.now() >= deadline) return {fields: 0, missing: fields.length};
      await new Promise(r => setTimeout(r, 65));
    }
    let filled = 0, missing = 0;
    for (const f of fields) {
      if (ps.url && ps.url !== location.href) return {fields: filled, changedDocument: true};
      const el = control(f);
      if (!el) { missing++; continue; }
      if (f.kind === 'checkbox' || f.kind === 'radio') el.checked = f.checked;
      else {
        const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : el.tagName === 'SELECT' ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
        const setter = Object.getOwnPropertyDescriptor(proto, 'value').set; setter.call(el, f.value);   // React/Vue see it
      }
      el.dispatchEvent(new Event('input', {bubbles: true})); el.dispatchEvent(new Event('change', {bubbles: true}));
      filled++;
    }
    let lastMax = -1, still = 0;
    for (let i = 0; i < 8; i++) {                       // layout may grow after load
      scrollTo(ps.scrollX || 0, ps.scrollY || 0);
      if (Math.abs(scrollY - (ps.scrollY || 0)) < 4) break;
      const max = document.documentElement.scrollHeight - innerHeight;
      still = max === lastMax ? still + 1 : 0;          // the page stopped growing short of the target: done
      if (still >= 2) break;
      lastMax = max;
      await new Promise(r => setTimeout(r, 200));
    }
    if (ps.focused) { const el = document.querySelector(ps.focused); if (el && el.focus) el.focus({preventScroll: true}); }
    if (fields.length) {
      if (ps.url && ps.url !== location.href) return {fields: filled, changedDocument: true};
      for (const f of fields) {
        const el = control(f);
        if (!el || (f.kind === 'checkbox' || f.kind === 'radio' ? el.checked !== f.checked : el.value !== f.value)) missing++;
      }
    }
    return {fields: filled, missing, scrollY: scrollY};
  };

  // Relay iOS addition (v4): the take-back's per-store IndexedDB merge. Each listed store is cleared and refilled with
  // the given records; stores and databases not listed are left as they are (the phone's). Missing stores are made.
  function createStores(d, stores) {
    for (const s of stores) {
      if (d.objectStoreNames.contains(s.name)) continue;
      const o = {}; if (s.keyPath !== null && s.keyPath !== undefined) o.keyPath = s.keyPath; if (s.autoIncrement) o.autoIncrement = true;
      const st = d.createObjectStore(s.name, o);
      for (const ix of (s.indexes || [])) st.createIndex(ix.name, ix.keyPath, {unique: ix.unique, multiEntry: ix.multiEntry});
    }
  }
  T.seedStores = async function (dbs) {
    const n = {stores: 0, records: 0, errors: []};
    for (const db of (dbs || [])) {
      try {
        let cur = 0;
        if (indexedDB.databases) { const info = (await indexedDB.databases()).find(i => i.name === db.name); cur = info ? (info.version || 0) : 0; }
        const open = indexedDB.open(db.name, Math.max(cur, db.version || 1));
        open.onupgradeneeded = () => createStores(open.result, db.stores);
        let d = await req(open);
        if (db.stores.some(s => !d.objectStoreNames.contains(s.name))) {
          const v = d.version + 1; d.close();
          const again = indexedDB.open(db.name, v);
          again.onupgradeneeded = () => createStores(again.result, db.stores);
          d = await req(again);
        }
        const names = db.stores.map(s => s.name).filter(x => d.objectStoreNames.contains(x));
        if (names.length) {
          const rows = [];
          for (const s of db.stores) if (names.includes(s.name)) for (const r of s.records) rows.push([s, await dec(r.k), await dec(r.v)]);
          await new Promise((res, rej) => {
            const tx = d.transaction(names, 'readwrite');
            for (const name of names) tx.objectStore(name).clear();
            for (const [s, k, v] of rows) { const st = tx.objectStore(s.name); (s.keyPath !== null && s.keyPath !== undefined) ? st.put(v) : st.put(v, k); n.records++; }
            tx.oncomplete = res; tx.onerror = () => rej(tx.error); tx.onabort = () => rej(tx.error);
          });
          n.stores += names.length;
        }
        d.close();
      } catch (e) { n.errors.push('idb ' + db.name + ': ' + (e && e.name)); }
    }
    return n;
  };

  globalThis.__relayT = T;
})();
"""#

    /// Document start, main frame, page world (`WKUserScript`), on a task page while the hand-off is on: records the
    /// origins the page talks to (reported in `observed`; the phone does not widen the cookies it uploads with them:
    /// CloudImportFilter), tells the app when storage, IndexedDB, Cache
    /// Storage, the scroll or a field changes (`relayCloudSync`), and defines `__relayPause(on)`, which holds new
    /// fetch/XHR calls while the page is fenced.
    public static let syncHooks: String = syncHooksMarker + "\n" + #"""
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
  const sync = globalThis.webkit && webkit.messageHandlers && webkit.messageHandlers.relayCloudSync;
  let paused = false, release = null, gate = null;
  if (sync && !cloud) {
    let timer = null;
    const post = (kind, delay) => {
      // A scroll must not coalesce away a write between snapshot and commit.
      if (paused && kind !== 'state') { try { sync.postMessage(kind); } catch (e) {} return; }
      clearTimeout(timer);
      timer = setTimeout(() => { try { sync.postMessage(kind); } catch (e) {} }, delay);
    };
    const S = Storage.prototype;
    const readItem = S.getItem;
    for (const m of ['setItem', 'removeItem', 'clear']) {
      const o = S[m];
      S[m] = function () {
        // Sites refresh unchanged preferences on timers. Do not invalidate an
        // in-progress transfer for an idempotent write. Keep native exceptions
        // and avoid a second coercion for non-string keys and values.
        let unchanged = false;
        if (paused && m === 'setItem' && typeof arguments[0] === 'string' && typeof arguments[1] === 'string') {
          try { unchanged = readItem.call(this, arguments[0]) === arguments[1]; } catch (_) {}
        }
        const r = o.apply(this, arguments);
        if (!unchanged) post('storage', 0);
        return r;
      };
    }
    if (globalThis.IDBObjectStore) for (const m of ['put', 'add', 'delete', 'clear']) { const o = IDBObjectStore.prototype[m]; if (o) IDBObjectStore.prototype[m] = function () { const r = o.apply(this, arguments); post('big', 150); return r; }; }
    if (globalThis.Cache) for (const m of ['put', 'add', 'addAll', 'delete']) { const o = Cache.prototype[m]; if (o) Cache.prototype[m] = function () { const p = o.apply(this, arguments); Promise.resolve(p).then(() => post('cache', 150), () => {}); return p; }; }
    addEventListener('scroll', () => post('state', 300), {passive: true, capture: true});
    addEventListener('input', () => post(paused ? 'input' : 'state', 300), {capture: true});
    addEventListener('storage', () => post('storage', 0));
    // paused: new network calls wait (a refresh-token rotation must not happen behind the cloud's back)
    globalThis.__relayPause = (on) => {
      paused = !!on;
      if (paused && !gate) gate = new Promise(r => { release = r; });
      if (!paused && release) { release(); gate = null; release = null; }
      return paused;
    };
    // in flight: fetch/XHR calls sent and not yet answered (a commit waits for them: a token refresh under way lands
    // its new token in storage before the final delta, and the cloud never replays the old one)
    let inflight = 0;
    globalThis.__relayInflight = () => inflight;
    // Count quiet time that already elapsed in the foreground. A page that was idle at the
    // hide must be able to finish its last dump without waiting for a background WebKit timer.
    globalThis.__relayInflight.idleSince = Date.now();
    const begin = () => {
      inflight++;
      let done = false;
      return () => {
        if (done) return;
        done = true;
        if (--inflight === 0) globalThis.__relayInflight.idleSince = Date.now();
      };
    };
    const track = (p) => { const end = begin(); Promise.resolve(p).then(end, end); return p; };
    const pf = globalThis.fetch;
    globalThis.fetch = function () { const a = arguments, t = this; return paused ? gate.then(() => track(pf.apply(t, a))) : track(pf.apply(t, a)); };
    const xsend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.send = function () {
      const a = arguments, x = this;
      const go = () => { const end = begin(); x.addEventListener('loadend', end, {once:true}); try { return xsend.apply(x, a); } catch (e) { end(); throw e; } };
      if (paused) { gate.then(go); return; } return go();
    };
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
"""#

    // MARK: The commit's settle

    /// An async function body (arguments `limit`, `quiet` in ms): waits until no fetch/XHR of the page is in flight for
    /// `quiet` ms (the sync hooks' `__relayInflight`), at most `limit` ms. `{settled, inflight, ms}`. Run after the
    /// fence (new calls are held), so what is in flight only drains: a token refresh under way writes its new token to
    /// storage before the commit's final delta reads it.
    public static let settle = #"""
const t0 = Date.now(); let quietSince = null;
const count = () => { try { return globalThis.__relayInflight ? globalThis.__relayInflight() : 0; } catch (e) { return 0; } };
try {
  const idle = globalThis.__relayInflight && globalThis.__relayInflight.idleSince;
  if (Number.isFinite(idle) && idle > 0 && idle <= t0) quietSince = idle;
} catch (e) {}
while (Date.now() - t0 < limit) {
  const n = count();
  if (n === 0) {
    if (quietSince === null) quietSince = Date.now();
    if (Date.now() - quietSince >= quiet) return {settled: true, inflight: 0, ms: Date.now() - t0};
  } else {
    quietSince = null;
  }
  await new Promise(r => setTimeout(r, 25));
}
return {settled: false, inflight: count(), ms: Date.now() - t0};
"""#

    // MARK: The signed-in check's generic signals (handoff.py's GENERIC_SIGNALS, as is)

    /// `const sleep = …` (handoff.py's `WAIT`).
    public static let genericSignalsWait = "const sleep = (ms) => new Promise(r => setTimeout(r, ms));\n"

    /// The settle loop of GENERIC_SIGNALS (up to 1.5 s for the page's API calls to go quiet): the cloud runs it before a
    /// takeover's check. The phone's sync reads a page that is already settled, so it runs only the signals.
    public static let genericSignalsSettle = #"""

{ const t0 = Date.now(); let last = -1, since = Date.now();
  while (Date.now() - t0 < 1500) {
    const n = globalThis.__relayObs ? globalThis.__relayObs.counts().apiCalls : 0;
    if (n !== last) { last = n; since = Date.now(); }
    if (document.readyState === 'complete' && Date.now() - since >= 250 && Date.now() - t0 >= 150) break;
    await sleep(50);
  } }

"""#

    /// The signals of GENERIC_SIGNALS, text for text: `pageSignature()` plus `logoutAffordance`, `loginAffordance`,
    /// `signedOutText` (booleans), `authFailures`, `apiCalls` (counts), `lastAuth` (`ok` / `denied` / null) and `wall`
    /// (the challenge marker found, or null). No page text leaves the page. Needs `__relayT` (transfer) defined; ends
    /// with `return s;` (a function body, synchronous).
    public static let genericSignalsBody = #"""
const s = __relayT.pageSignature();
const txt = (document.body && document.body.innerText || '').slice(0, 20000);
const links = [...document.querySelectorAll('a,button,[role=button]')].map(e => (e.innerText || e.value || e.getAttribute('aria-label') || '') + ' ' + (e.getAttribute('href') || '')).join('\n');
s.logoutAffordance = /(log ?out|sign ?out|logout|signout)/i.test(links);
s.loginAffordance = /(^|\n)\s*(log ?in|sign ?in)\b/i.test(links) || /\b(log ?in|sign ?in)\b/i.test(links.slice(0, 4000));
s.signedOutText = /\b(signed out|logged out|session (has )?expired|please (log|sign) ?in|you are not (logged|signed) in)\b/i.test(txt.slice(0, 5000));
// A passwordless login can occupy the same SPA address as the signed-in page.
// Look at visible login controls, never conversation text or field values.
const shown = e => {
  if (!e || !e.getClientRects || !e.getClientRects().length || (e.closest && e.closest('[hidden],[aria-hidden=true]'))) return false;
  const css = getComputedStyle(e);
  return css.visibility !== 'hidden' && css.display !== 'none' && css.opacity !== '0';
};
const visible = q => [...document.querySelectorAll(q)].some(shown);
const labels = [...document.querySelectorAll('h1,h2,h3,[role=heading],button,[role=button],form label')].filter(shown)
  .map(e => (e.innerText || e.getAttribute('aria-label') || '').trim().slice(0, 160));
const loginAction = /^(?:(?:log[ -]?in|sign[ -]?in|войти|вход)(?:\s|$)|авторизац)/i;
const challenge = /(?:\bqr(?:[ -]?code)?\b|qr[- ]?код|phone number|номер(?:у|ом)? телефона|одноразов|one[- ]time|verification code)/i;
const gateControl = labels.some(v => loginAction.test(v) && challenge.test(v));
const authForm = visible('input[autocomplete=one-time-code],form input[type=tel],form input[autocomplete=username]');
s.authGate = gateControl || (authForm && labels.some(v => loginAction.test(v)));
if (/^web\.telegram\.org(?::443)?$/i.test(s.host || '') && /^\/(?:a|k)(?:\/|$)/.test(s.path || '')) {
  const loggedOut = visible('#auth-pages,#auth-qr-form,.is-auth .auth-form,.auth-form .auth-button,.page-signQR.active');
  const inside = visible('#Main #LeftColumn,#Main #MiddleColumn,#main-columns #column-left,#main-columns #column-center,.page-chats.active .chatlist');
  s.authGate = loggedOut || (!inside && s.authGate);
  s.clientReady = inside && !s.authGate;
}
const c = globalThis.__relayObs ? globalThis.__relayObs.counts() : {authFailures: 0, apiCalls: 0};
s.authFailures = c.authFailures; s.apiCalls = c.apiCalls; s.lastAuth = c.lastAuth || null;
const html = ((document.title || '') + ' ' + (document.documentElement.outerHTML || '').slice(0, 60000)).toLowerCase();
s.wall = ['cf-chl', 'challenge-platform', 'just a moment', 'captcha-delivery', 'px-captcha', 'press & hold', 'access denied', 'pardon our interruption', 'verify you are human'].find(m => html.includes(m)) || null;
return s;

"""#

    /// handoff.py's GENERIC_SIGNALS after its transfer.js prefix: `WAIT` + the settle loop + the signals.
    public static let genericSignals: String = genericSignalsWait + genericSignalsSettle + genericSignalsBody

    /// The phone's `phoneSignature` (the sync's dump): the signals, at once, as an expression; null when the page
    /// refused them. Needs `__relayT` defined. Without the observer (`__relayObs`: its hooks not in this document) the
    /// API counts are unknown, not zero: `authFailures`, `apiCalls` and `lastAuth` are left out, so the cloud does not
    /// read a single 401 of its own against the phone's "none".
    public static let phoneSignatureExpression = "(() => { try { const r = (() => { " + genericSignalsBody + " })(); if (r && !globalThis.__relayObs) { delete r.authFailures; delete r.apiCalls; delete r.lastAuth; } return r; } catch (e) { return null; } })()"

    /// Pauses (or resumes) the page's new network calls.
    public static func pause(_ on: Bool) -> String {
        return "globalThis.__relayPause && globalThis.__relayPause(\(on ? "true" : "false"))"
    }
}
