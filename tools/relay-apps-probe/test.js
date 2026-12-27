// The checks of Fable's macOS probe (scratchpad/fable-apps/wkprobe/main.swift), run inside Relay's own relayapp://
// handler and data store on iOS. Counters go up by one per load: across reloads and relaunches they show persistence.
window.__probeDone = (async () => {
  const R = {};
  const t = async (name, f) => { try { R[name] = await f(); } catch (e) { R[name] = 'ERR: ' + (e && e.name) + ': ' + (e && e.message); } };
  R.href = location.href; R.origin = location.origin; R.host = location.host; R.isSecureContext = window.isSecureContext;
  R.ver = window.__ver;
  document.getElementById('ver').textContent = String(window.__ver);
  await t('crypto.subtle', async () => { const d = await crypto.subtle.digest('SHA-256', new TextEncoder().encode('x')); return 'ok ' + d.byteLength; });
  await t('randomUUID', () => typeof crypto.randomUUID());
  R.serviceWorker_in_navigator = 'serviceWorker' in navigator;
  await t('serviceWorker.register', async () => { const r = await navigator.serviceWorker.register('sw.js'); return 'registered ' + r.scope; });
  await t('localStorage', () => { const n = (+localStorage.getItem('n') || 0) + 1; localStorage.setItem('n', n); return n; });
  await t('localStorage.owner', () => { const prev = localStorage.getItem('owner'); if (!prev) localStorage.setItem('owner', location.host); return prev || '(first load) ' + location.host; });
  await t('indexedDB', () => new Promise((res, rej) => { const o = indexedDB.open('db', 1); o.onupgradeneeded = () => o.result.createObjectStore('kv'); o.onerror = () => rej(o.error); o.onsuccess = () => { const tx = o.result.transaction('kv', 'readwrite'); const s = tx.objectStore('kv'); const g = s.get('n'); g.onsuccess = () => { const n = (g.result || 0) + 1; s.put(n, 'n'); tx.oncomplete = () => { o.result.close(); res(n); }; }; tx.onerror = () => rej(tx.error); }; }));
  await t('opfs', async () => { const d = await navigator.storage.getDirectory(); const f = await d.getFileHandle('n.txt', {create: true}); const prev = await (await f.getFile()).text(); const w = await f.createWritable(); await w.write(String((+prev || 0) + 1)); await w.close(); return (+prev || 0) + 1; });
  await t('caches', async () => { const c = await caches.open('c'); await c.put('/x', new Response('hi')); return 'ok ' + (await (await c.match('/x')).text()); });
  await t('storage.estimate', async () => JSON.stringify(await navigator.storage.estimate()));
  await t('storage.persisted', async () => await navigator.storage.persisted());
  await t('cookie', () => { const before = document.cookie; document.cookie = 'c=1; max-age=99999'; return 'before=[' + before + '] after=[' + document.cookie + ']'; });
  await t('fetch.self', async () => { const r = await fetch('ver.js'); return r.status + ' cache-control=' + r.headers.get('cache-control') + ' type=' + r.headers.get('content-type'); });
  await t('fetch.data', async () => { const r = await fetch('/__data/probe'); return r.status + ' ' + (await r.text()).slice(0, 80); });
  await t('relay.info', async () => JSON.stringify(await relay.info()));
  await t('fetch.otherApp', async () => (await (await fetch('relayapp://' + (location.host === 'probe-a' ? 'probe-b' : 'probe-a') + '/index.html')).text()).slice(0, 40));
  await t('fetch.https.cors', async () => (await fetch('https://api.github.com/zen')).status);
  await t('fetch.https.nocors-server', async () => (await fetch('https://example.com/')).status);
  await t('fetch.mmdev.api', async () => (await fetch('http://127.0.0.1:8065/api/v4/system/ping')).status);
  await t('module', async () => (await import('./mod.js')).v);
  await t('worker', () => new Promise((res, rej) => { const w = new Worker('worker.js'); w.onmessage = e => res(e.data); w.onerror = e => rej(new Error('worker error ' + e.message)); setTimeout(() => rej(new Error('timeout')), 3000); }));
  await t('pushState', () => { history.pushState({}, '', '/deep/route?x=1'); const h = location.href; history.replaceState({}, '', '/'); return h; });
  await t('missing.js', () => new Promise((res) => { const s = document.createElement('script'); s.src = 'missing.js'; s.onload = () => res('loaded?'); s.onerror = () => res('error event (404)'); document.head.appendChild(s); }));
  console.log('probe done', location.host, 'ver', window.__ver);
  document.getElementById('out').textContent = JSON.stringify(R, null, 1);
  return R;
})();
