// relay_widget_snapshot's fallback when the person's phone cannot be reached: renders a Relay app widget, an app page
// or a Telegram-format chat widget headless with Playwright WebKit on the bot's Mac, and composes one PNG like the
// phone's (docs/relay-widget-snapshot.md). Approximate by design: no Relay glass, no native Telegram runtime, no
// person's sign-ins (relay.fetch goes out from this Mac without cookies; relay.browse and relay.agent are offline).
//
//   node render.mjs < job.json > report.json
//
// job: {kind: "app_widget"|"app_page"|"tg_widget"|"hub", app, files: {path: base64}, widgets: [{id, name, entry, size,
//   width, height, interactive}], page: {path, width, height, full}, tg: {html, public_data, chat_data, width},
//   hub: [{id, title, size, width, height, html, public_data}] (Hub tiles: Telegram-format html at a fixed size),
//   data: {key: {value, updated_at}}, themes: ["light","dark"], out: "/abs/out.png", timeout_ms, scale, network}
// report: {ok, image, width, height, items: [...], total_ms} or {ok: false, error, detail}.

import { createRequire } from 'node:module';
import { readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));

async function loadWebKit() {
  const tries = [];
  if (process.env.RELAY_SNAPSHOT_PLAYWRIGHT) tries.push(process.env.RELAY_SNAPSHOT_PLAYWRIGHT);
  tries.push(here);
  for (const base of tries) {
    try {
      const require = createRequire(path.join(base, 'package.json'));
      const mod = require('playwright-core');
      return mod.webkit;
    } catch (e) { /* next */ }
  }
  throw Object.assign(new Error('playwright-core is not installed: run npm ci in ' + here), { code: 'renderer_missing' });
}

// Relay's widget CSS variables (RelayWidgetTheme, system colours) and Telegram's theme params (RelayTGWidgetPalette
// over an incoming bubble), per scheme.
const RELAY_VARS = {
  light: { '--relay-text': 'rgba(0, 0, 0, 1.000)', '--relay-secondary': 'rgba(60, 60, 67, 0.600)', '--relay-accent': 'rgba(0, 122, 255, 1.000)', '--relay-good': '#248a3d', '--relay-warn': '#c93400', '--relay-bad': '#d70015' },
  dark: { '--relay-text': 'rgba(255, 255, 255, 1.000)', '--relay-secondary': 'rgba(235, 235, 245, 0.600)', '--relay-accent': 'rgba(10, 132, 255, 1.000)', '--relay-good': '#30d158', '--relay-warn': '#ff9f0a', '--relay-bad': '#ff453a' },
};
const TG_THEME = {
  light: { bg_color: '#ffffff', text_color: '#000000', hint_color: '#8e8e93', link_color: '#007aff', button_color: '#007aff', button_text_color: '#ffffff', secondary_bg_color: '#f2f8ff', accent_text_color: '#007aff', subtitle_text_color: '#8e8e93', destructive_text_color: '#ff3b30', section_bg_color: '#ffffff', section_header_text_color: '#8e8e93', section_separator_color: '#e3e3e4', header_bg_color: '#ffffff', bottom_bar_bg_color: '#ffffff' },
  dark: { bg_color: '#262628', text_color: '#ffffff', hint_color: '#98989e', link_color: '#3e88f7', button_color: '#3e88f7', button_text_color: '#ffffff', secondary_bg_color: '#2b3341', accent_text_color: '#3e88f7', subtitle_text_color: '#98989e', destructive_text_color: '#ff453a', section_bg_color: '#262628', section_header_text_color: '#98989e', section_separator_color: '#3e3e40', header_bg_color: '#262628', bottom_bar_bg_color: '#262628' },
};

const MIME = { html: 'text/html; charset=utf-8', htm: 'text/html; charset=utf-8', js: 'text/javascript', mjs: 'text/javascript', css: 'text/css', json: 'application/json', svg: 'image/svg+xml', png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', ico: 'image/x-icon', woff: 'font/woff', woff2: 'font/woff2', ttf: 'font/ttf', txt: 'text/plain; charset=utf-8', wasm: 'application/wasm', mp3: 'audio/mpeg', mp4: 'video/mp4' };

// The app's `relay` object, as RelayAppPage's bridge and widget scripts give it, over this renderer's bindings.
function relayStub(job, widget, theme) {
  const cfg = {
    app: job.app || 'app',
    widget: widget ? { id: widget.id, size: widget.size, interactive: !!widget.interactive, opens: widget.opens !== false } : null,
    vars: RELAY_VARS[theme],
    dark: theme === 'dark',
  };
  return `(() => {
  const C = ${JSON.stringify(cfg)};
  const post = (m) => { try { window.__relayMacPost(m); } catch (e) {} };
  const fmt = (v) => { if (typeof v === 'string') return v; if (v instanceof Error) return String(v.stack || v); try { const s = JSON.stringify(v); return s === undefined ? String(v) : s; } catch (e) { return String(v); } };
  for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
    const original = console[level];
    console[level] = function (...args) { post({type: 'console', level, text: args.map(fmt).join(' ').slice(0, 2000)}); return original.apply(console, args); };
  }
  window.addEventListener('error', (e) => {
    const t = e.target;
    if (t && t !== window && (t.src || t.href)) { post({type: 'console', level: 'error', text: 'failed to load ' + String(t.src || t.href).replace(location.origin, '')}); return; }
    post({type: 'console', level: 'uncaught', text: String(e.message || 'error') + (e.filename ? ' at ' + e.filename.replace(location.origin, '') + ':' + e.lineno + ':' + e.colno : '')});
  }, true);
  window.addEventListener('unhandledrejection', (e) => post({type: 'console', level: 'unhandledrejection', text: fmt(e.reason)}));
  const offline = (what) => { const err = new Error(what + ': not available in the Mac render (the phone was unreachable)'); err.code = 'offline_render'; return err; };
  const relay = {
    app: C.app,
    info: async () => ({app: C.app, render: 'mac'}),
    data: async (key) => { const r = await fetch('/__data/' + encodeURIComponent(key)); if (!r.ok) return undefined; return {value: await r.json(), updatedAt: Number(r.headers.get('X-Relay-Updated-At')) || 0}; },
    allData: async () => (await fetch('/__data')).json(),
    onData: (fn) => window.addEventListener('relay:data', (e) => fn(e.detail)),
    age: (ms) => { const s = Math.max(0, (Date.now() - ms) / 1000); if (s < 45) return 'just now'; if (s < 3600) return Math.round(s / 60) + ' min ago'; if (s < 86400) return Math.floor(s / 3600) + ' h ago'; return Math.floor(s / 86400) + ' d ago'; },
    fetch: async (input, init) => {
      init = init || {};
      const url = String(input instanceof Request ? input.url : (input instanceof URL ? input.href : input));
      const headers = {};
      const h = init.headers; if (h) { const list = (h instanceof Headers) ? Array.from(h.entries()) : (Array.isArray(h) ? h : Object.keys(h).map((k) => [k, h[k]])); for (const [k, v] of list) headers[k] = String(v); }
      let body = init.body;
      if (body != null && typeof body !== 'string') { if (body instanceof URLSearchParams) body = body.toString(); else body = JSON.stringify(body); }
      const out = await window.__relayMacFetch({url, method: String(init.method || 'GET').toUpperCase(), headers, body: body == null ? null : body, timeout: init.timeout || 15000});
      if (!out || out.error) { const e = new TypeError('relay.fetch: ' + ((out && out.message) || 'failed')); e.code = (out && out.error) || 'network'; throw e; }
      const bytes = Uint8Array.from(atob(out.body || ''), (c) => c.charCodeAt(0));
      const res = new Response([101, 103, 204, 205, 304].includes(out.status) ? null : bytes, {status: out.status >= 200 && out.status <= 599 ? out.status : 200, headers: out.headers || []});
      Object.defineProperty(res, 'url', {value: out.url || url});
      Object.defineProperty(res, 'relay', {value: {render: 'mac', ms: out.ms}});
      return res;
    },
    browse: async () => { post({type: 'stub', name: 'relay.browse'}); throw offline('relay.browse'); },
  };
  class RelayAgentError extends Error { constructor(code) { super('relay.agent: ' + code + ' (Mac render)'); this.code = code; } }
  const stubbed = (name) => { post({type: 'stub', name}); return new RelayAgentError('snapshot'); };
  relay.agent = { tools: async () => [], call: async () => { throw stubbed('relay.agent.call'); }, ask: async () => { throw stubbed('relay.agent.ask'); }, tell: () => { post({type: 'stub', name: 'relay.agent.tell'}); }, status: async () => ({agent: 'offline'}) };
  window.RelayAgentError = RelayAgentError;
  window.__relayRefresh = [];
  if (C.widget) {
    const W = C.widget;
    const css = ':where(html.relay-widget), :where(html.relay-widget) body { background: transparent; margin: 0; overflow: hidden; -webkit-user-select: none; user-select: none; -webkit-text-size-adjust: 100%; } :where(html.relay-widget) { color: var(--relay-text); color-scheme: light dark; }';
    const install = () => {
      const root = document.documentElement;
      root.classList.add('relay-widget', 'relay-' + W.size);
      if (W.interactive) root.classList.add('relay-interactive');
      root.classList.toggle('relay-dark', C.dark);
      for (const k in C.vars) root.style.setProperty(k, C.vars[k]);
      const style = document.createElement('style'); style.textContent = css; root.insertBefore(style, root.firstChild);
    };
    if (document.documentElement) install(); else document.addEventListener('readystatechange', install, {once: true});
    let reported = null;
    const t0 = performance.now();
    const report = (how) => { if (reported === 'signal' || (reported && how !== 'signal')) return; reported = how; post({type: 'ready', how, ms: Math.round(performance.now() - t0)}); };
    window.addEventListener('load', async () => {
      try { await Promise.race([document.fonts.ready, new Promise((r) => setTimeout(r, 1500))]); } catch (e) {}
      await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
      setTimeout(() => report('auto'), 60);
    });
    relay.widget = {
      id: W.id, size: W.size, interactive: W.interactive, opens: W.opens,
      ready: () => { requestAnimationFrame(() => requestAnimationFrame(() => report('signal'))); },
      onRefresh: (fn) => { if (typeof fn === 'function') window.__relayRefresh.push(fn); },
      onSize: () => {}, open: () => {},
    };
  }
  window.relay = relay;
})();`;
}

function telegramStub(tg, theme) {
  const params = TG_THEME[theme];
  const cfg = { scheme: theme, params, publicData: tg.public_data ?? null, chatData: tg.chat_data ?? null };
  const vars = Object.entries(params).map(([k, v]) => `--tg-theme-${k.replace(/_/g, '-')}: ${v};`).join(' ');
  return `(() => {
  const C = ${JSON.stringify(cfg)};
  const post = (m) => { try { window.__relayMacPost(m); } catch (e) {} };
  for (const level of ['log', 'info', 'warn', 'error']) { const o = console[level]; console[level] = function (...a) { post({type: 'console', level, text: a.map(String).join(' ').slice(0, 2000)}); return o.apply(console, a); }; }
  window.addEventListener('error', (e) => post({type: 'console', level: 'uncaught', text: String(e.message || 'error')}), true);
  window.addEventListener('unhandledrejection', (e) => post({type: 'console', level: 'unhandledrejection', text: String(e.reason)}));
  const listeners = {};
  const fail = (code) => { const e = new Error(code); e.code = code; return Promise.reject(e); };
  window.TelegramWidget = {
    version: '1', platform: 'relay-mac-render', colorScheme: C.scheme, themeParams: C.params,
    publicData: C.publicData, chatData: C.chatData, viewer: null,
    onEvent: (name, fn) => { (listeners[name] = listeners[name] || []).push(fn); },
    offEvent: (name, fn) => { listeners[name] = (listeners[name] || []).filter((f) => f !== fn); },
    ready: () => post({type: 'ready', how: 'signal', ms: Math.round(performance.now())}),
    request: () => fail('NOT_ALLOWED'),
    setResizeAnchor: () => {}, openLink: () => {}, copyText: () => {},
    HapticFeedback: { impactOccurred: () => {}, notificationOccurred: () => {}, selectionChanged: () => {} },
  };
  const style = document.createElement('style');
  style.textContent = ':root { ${vars} color-scheme: ${theme}; } html { background: transparent !important; font: 17px/1.3 -apple-system, system-ui, sans-serif; color: var(--tg-theme-text-color); } body { margin: 6px 11px; }';
  const add = () => document.documentElement.insertBefore(style, document.documentElement.firstChild);
  if (document.documentElement) add(); else document.addEventListener('readystatechange', add, {once: true});
})();`;
}

async function withTimeout(promise, ms, fallback) {
  let timer;
  const t = new Promise((r) => { timer = setTimeout(() => r(fallback), ms); });
  try { return await Promise.race([promise, t]); } finally { clearTimeout(timer); }
}

async function setupPage(context, job, collected, host) {
  const files = job.files || {};
  const data = job.data || {};
  await context.exposeBinding('__relayMacPost', (_src, m) => {
    if (!m || typeof m !== 'object') return;
    if (m.type === 'console') collected.console.push(`${m.level}: ${m.text}`);
    if (m.type === 'stub' && !collected.stubbed.includes(m.name)) collected.stubbed.push(m.name);
    if (m.type === 'ready' && !collected.ready) collected.ready = { how: m.how, ms: m.ms };
    if (m.type === 'ready' && m.how === 'signal') collected.ready = { how: 'signal', ms: m.ms };
  });
  await context.exposeBinding('__relayMacFetch', async (_src, req) => {
    if (job.network === false) return { error: 'offline_render', message: 'network is off for this render' };
    const started = Date.now();
    collected.inflight = (collected.inflight || 0) + 1;
    try {
      const ctl = new AbortController();
      const timer = setTimeout(() => ctl.abort(), Math.min(Number(req.timeout) || 15000, 20000));
      const r = await fetch(req.url, { method: req.method, headers: req.headers, body: req.body ?? undefined, signal: ctl.signal, redirect: 'follow' });
      const buf = Buffer.from(await r.arrayBuffer());
      clearTimeout(timer);
      collected.fetches.push(`${req.method} ${req.url} -> ${r.status}`);
      return { status: r.status, url: r.url, headers: Array.from(r.headers.entries()).filter(([k]) => k !== 'set-cookie'), body: buf.subarray(0, 8 << 20).toString('base64'), ms: Date.now() - started };
    } catch (e) {
      collected.fetches.push(`${req.method} ${req.url} -> ${e.name === 'AbortError' ? 'timeout' : 'network'}`);
      return { error: e.name === 'AbortError' ? 'timeout' : 'network', message: String(e.message || e) };
    } finally {
      collected.inflight -= 1;
    }
  });
  await context.route(`https://${host}/**`, async (route) => {
    const url = new URL(route.request().url());
    let p = decodeURIComponent(url.pathname).replace(/^\/+/, '');
    if (p === '__data' || p === '__data/') {
      const all = {};
      for (const [k, v] of Object.entries(data)) all[k] = v && typeof v === 'object' && 'value' in v ? v.value : v;
      return route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify(all) });
    }
    if (p.startsWith('__data/')) {
      const key = p.slice(7);
      const item = data[key];
      if (item === undefined) return route.fulfill({ status: 404, contentType: 'application/json', body: '{"error":"no_data"}' });
      const value = item && typeof item === 'object' && 'value' in item ? item.value : item;
      return route.fulfill({ status: 200, contentType: 'application/json', headers: { 'X-Relay-Updated-At': String(item.updated_at || 0) }, body: JSON.stringify(value) });
    }
    if (p.startsWith('__relay/')) {
      return route.fulfill({ status: 503, contentType: 'application/json', body: JSON.stringify({ error: 'offline_render', message: 'not available in the Mac render' }) });
    }
    if (p === '' || p.endsWith('/')) p += 'index.html';
    const b64 = files[p];
    if (b64 === undefined) {
      collected.console.push(`error: failed to load /${p} (not in the app's files)`);
      return route.fulfill({ status: 404, contentType: 'text/plain', body: 'not found: ' + p });
    }
    const ext = p.split('.').pop().toLowerCase();
    return route.fulfill({ status: 200, contentType: MIME[ext] || 'application/octet-stream', body: Buffer.from(b64, 'base64') });
  });
  // Nothing else leaves this Mac from the page itself (an app is offline-first: no CDNs); relay.fetch goes out above.
  await context.route((url) => !url.href.startsWith(`https://${host}/`) && !url.href.startsWith('data:') && !url.href.startsWith('blob:'), (route) => {
    collected.console.push(`error: failed to load ${route.request().url()} (the page may only load its own files)`);
    return route.abort('blockedbyclient');
  });
}

const errorLine = (l) => /^(error|uncaught|unhandledrejection):/.test(l);

async function renderAppWidget(browser, job, widget, theme, scale) {
  const host = `${(job.app || 'app').toLowerCase()}.relayapp.invalid`;
  const collected = { console: [], fetches: [], stubbed: [], ready: null, inflight: 0 };
  const started = Date.now();
  const context = await browser.newContext({ viewport: { width: Math.round(widget.width), height: Math.round(widget.height) }, deviceScaleFactor: scale, colorScheme: theme, isMobile: false, hasTouch: true });
  try {
    await setupPage(context, job, collected, host);
    await context.addInitScript(relayStub(job, widget, theme));
    const page = await context.newPage();
    const entry = String(widget.entry || 'widget.html').replace(/^\/+/, '');
    const timeout = job.timeout_ms || 8000;
    let loadMs = null;
    try {
      await page.goto(`https://${host}/${encodeURI(entry)}?widget=${encodeURIComponent(widget.id)}&size=${widget.size}`, { waitUntil: 'load', timeout });
      loadMs = Date.now() - started;
    } catch (e) {
      collected.console.push(`error: the page did not load (${String(e.message || e).split('\n')[0]})`);
    }
    // The widget's own ready signal, else an auto ready once its relay.fetch calls are done (up to 3 s), at most 6 s.
    const deadline = started + Math.min(timeout, 6000);
    while (Date.now() < deadline) {
      const ready = collected.ready;
      if (ready && ready.how === 'signal' && !collected.inflight) break;
      if (ready && !collected.inflight && Date.now() - started > 3000) break;
      await new Promise((r) => setTimeout(r, 40));
    }
    await withTimeout(page.evaluate(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)))), 1000);
    await new Promise((r) => setTimeout(r, 150));
    const metrics = await withTimeout(page.evaluate(() => {
      const de = document.documentElement, b = document.body;
      const bg = (el) => { try { return el ? getComputedStyle(el).backgroundColor : ''; } catch (e) { return ''; } };
      return { w: innerWidth, h: innerHeight, sw: Math.max(de ? de.scrollWidth : 0, b ? b.scrollWidth : 0), sh: Math.max(de ? de.scrollHeight : 0, b ? b.scrollHeight : 0), bg: bg(b), htmlBg: bg(de) };
    }), 2000, null);
    const shotStarted = Date.now();
    const png = await page.screenshot({ omitBackground: true, type: 'png' });
    const item = { id: widget.id, name: widget.name || widget.id, size: widget.size, theme, rendered: true, rendered_by: 'mac', load_ms: loadMs, ready: collected.ready ? collected.ready.how : 'timeout', ready_ms: collected.ready ? collected.ready.ms : null, snapshot_ms: Date.now() - shotStarted, errors: collected.console.filter(errorLine).slice(-10), console: collected.console.slice(-12) };
    if (collected.fetches.length) item.fetches = collected.fetches.slice(-8);
    if (collected.stubbed.length) item.stubbed_calls = collected.stubbed;
    if (metrics) {
      item.overflow = { x: metrics.sw > metrics.w + 1, y: metrics.sh > metrics.h + 1, viewport: [metrics.w, metrics.h], content: [metrics.sw, metrics.sh] };
      item.background = describeBackground(metrics.bg, metrics.htmlBg);
    }
    return { item, png };
  } finally {
    await context.close();
  }
}

function describeBackground(body, html) {
  const opaque = (css) => {
    const v = String(css || '').replace(/ /g, '');
    if (!v || v === 'transparent' || v.endsWith(',0)')) return false;
    if (v.startsWith('rgba(')) return Number(v.slice(0, -1).split(',').pop()) >= 0.95;
    return v.startsWith('rgb(');
  };
  if (opaque(body) || opaque(html)) return `opaque (${opaque(body) ? body : html}): the glass behind is hidden; make html and body transparent`;
  return 'transparent';
}

async function renderAppPage(browser, job, theme, scale) {
  const host = `${(job.app || 'app').toLowerCase()}.relayapp.invalid`;
  const collected = { console: [], fetches: [], stubbed: [], ready: null, inflight: 0 };
  const pageCfg = job.page || {};
  const width = pageCfg.width || 402, height = pageCfg.height || 874;
  const started = Date.now();
  const context = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: scale, colorScheme: theme, isMobile: true, hasTouch: true });
  try {
    await setupPage(context, job, collected, host);
    await context.addInitScript(relayStub(job, null, theme));
    const page = await context.newPage();
    let loadMs = null;
    const route = String(pageCfg.path || '/');
    try {
      await page.goto(`https://${host}${route.startsWith('/') ? route : '/' + route}`, { waitUntil: 'load', timeout: job.timeout_ms || 8000 });
      loadMs = Date.now() - started;
    } catch (e) {
      collected.console.push(`error: the page did not load (${String(e.message || e).split('\n')[0]})`);
    }
    await withTimeout(page.waitForLoadState('networkidle'), 2500);
    await new Promise((r) => setTimeout(r, 300));
    const info = await withTimeout(page.evaluate(() => ({ title: document.title, sh: Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0) })), 1500, {});
    const full = !!pageCfg.full;
    const png = await page.screenshot({ type: 'png', fullPage: full });
    const item = { theme, rendered: true, rendered_by: 'mac', load_ms: loadMs, title: info.title || '', viewport: [width, height], content_height: info.sh || null, full_page: full, errors: collected.console.filter(errorLine).slice(-10), console: collected.console.slice(-12) };
    if (collected.fetches.length) item.fetches = collected.fetches.slice(-8);
    if (collected.stubbed.length) item.stubbed_calls = collected.stubbed;
    return { item, png };
  } finally {
    await context.close();
  }
}

async function renderTgWidget(browser, job, theme, scale) {
  const tg = job.tg || {};
  const width = Math.round(Math.min(Math.max(tg.width || 347, 200), 600));
  const collected = { console: [], fetches: [], stubbed: [], ready: null, inflight: 0 };
  const started = Date.now();
  const context = await browser.newContext({ viewport: { width, height: 50 }, deviceScaleFactor: scale, colorScheme: theme, javaScriptEnabled: true });
  try {
    await context.exposeBinding('__relayMacPost', (_s, m) => {
      if (m && m.type === 'console') collected.console.push(`${m.level}: ${m.text}`);
      if (m && m.type === 'ready' && !collected.ready) collected.ready = { how: 'signal', ms: Date.now() - started };
    });
    // The widget is served as a real navigation (not setContent): setContent rewrites about:blank with
    // document.write, which drops the stub's theme style, so every widget drew with no --tg-theme-* variables.
    const docUrl = 'https://tg-widget.relay.invalid/';
    await context.route((url) => !url.href.startsWith('data:') && !url.href.startsWith('about:'), (route) => {
      if (route.request().url() === docUrl) return route.fulfill({ status: 200, contentType: 'text/html; charset=utf-8', body: String(tg.html || '') });
      collected.console.push(`error: blocked ${route.request().url()} (a widget has no network)`);
      return route.abort('blockedbyclient');
    });
    await context.addInitScript(telegramStub(tg, theme));
    const page = await context.newPage();
    await page.goto(docUrl, { waitUntil: 'load', timeout: job.timeout_ms || 8000 });
    const deadline = started + 2500;
    while (!collected.ready && Date.now() < deadline) await new Promise((r) => setTimeout(r, 40));
    await new Promise((r) => setTimeout(r, 120));
    // Laid out in a 50 px viewport, the document's scroll height is the content's (the bubble follows it, 50-600).
    const contentHeight = await withTimeout(page.evaluate(() => Math.ceil(Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0))), 1500, 120);
    const height = Math.min(Math.max(tg.height || contentHeight || 120, 50), 600);
    await page.setViewportSize({ width, height });
    await new Promise((r) => setTimeout(r, 80));
    const png = await page.screenshot({ type: 'png', omitBackground: true, clip: { x: 0, y: 0, width, height } });
    const item = { theme, rendered: true, rendered_by: 'mac', running: true, width, height, content_height: contentHeight, clipped: contentHeight > 600, ready: collected.ready ? 'signal' : 'none', boot_ms: Date.now() - started, errors: collected.console.filter(errorLine).slice(-10), console: collected.console.slice(-12) };
    return { item, png };
  } finally {
    await context.close();
  }
}

// A Hub tile (docs/relay-nav-activity-hub.md §5.2): Telegram-format widget html with its data as publicData, at the
// tile's fixed size (171×96 or 362×96 on a 402 pt phone); what does not fit is cut off on the phone.
async function renderHubWidget(browser, job, widget, theme, scale) {
  const width = Math.round(widget.width || 171), height = Math.round(widget.height || 96);
  const collected = { console: [], ready: null };
  const started = Date.now();
  const context = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: scale, colorScheme: theme, javaScriptEnabled: true });
  try {
    await context.exposeBinding('__relayMacPost', (_s, m) => {
      if (m && m.type === 'console') collected.console.push(`${m.level}: ${m.text}`);
      if (m && m.type === 'ready' && !collected.ready) collected.ready = { how: 'signal', ms: Date.now() - started };
    });
    await context.route((url) => !url.href.startsWith('data:') && !url.href.startsWith('about:'), (route) => {
      collected.console.push(`error: blocked ${route.request().url()} (a widget has no network)`);
      return route.abort('blockedbyclient');
    });
    await context.addInitScript(telegramStub({ public_data: widget.public_data ?? null, chat_data: null }, theme));
    const page = await context.newPage();
    await page.setContent(String(widget.html || ''), { waitUntil: 'load', timeout: job.timeout_ms || 8000 });
    const deadline = started + 2500;
    while (!collected.ready && Date.now() < deadline) await new Promise((r) => setTimeout(r, 40));
    await new Promise((r) => setTimeout(r, 120));
    const box = await withTimeout(page.evaluate(() => ({ w: Math.ceil(document.documentElement.scrollWidth), h: Math.ceil(Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0)) })), 1500, { w: width, h: height });
    const png = await page.screenshot({ type: 'png', omitBackground: true, clip: { x: 0, y: 0, width, height } });
    const item = { id: widget.id, title: widget.title, size: widget.size, theme, rendered: true, rendered_by: 'mac', ready: collected.ready ? 'signal' : 'none', boot_ms: Date.now() - started, errors: collected.console.filter(errorLine).slice(-10), console: collected.console.slice(-12) };
    if (box.w > width + 1 || box.h > height + 1) item.overflow = { x: box.w > width + 1, y: box.h > height + 1, content: [box.w, box.h], viewport: [width, height] };
    return { item, png };
  } finally {
    await context.close();
  }
}

// One sheet: a column per theme over Relay-like backdrops, each picture on its card (the Apps tab's glass, or a chat
// bubble), labelled; a banner says it is approximate.
async function compose(browser, job, shots, scale) {
  const themes = job.themes;
  const kind = job.kind;
  const cell = (s) => {
    const dark = s.item.theme === 'dark';
    const uri = 'data:image/png;base64,' + s.png.toString('base64');
    if (kind === 'app_widget') {
      const radius = s.item.size === 's' ? 22 : 24;
      return `<figure><div class="glass ${dark ? 'd' : 'l'}" style="width:${s.w}px;height:${s.h}px;border-radius:${radius}px"><img src="${uri}" style="width:${s.w}px;height:${s.h}px"></div><figcaption>${escapeHtml(s.item.name || s.item.id)} · ${String(s.item.size).toUpperCase()}</figcaption></figure>`;
    }
    if (kind === 'hub') {
      return `<figure><div class="glass ${dark ? 'd' : 'l'}" style="width:${s.w}px;height:${s.h}px;border-radius:20px"><img src="${uri}" style="width:${s.w}px;height:${s.h}px"></div><figcaption>Hub · ${escapeHtml(s.item.title || s.item.id)} · ${String(s.item.size).toUpperCase()}</figcaption></figure>`;
    }
    if (kind === 'tg_widget') {
      return `<figure><div class="bubble ${dark ? 'd' : 'l'}" style="width:${s.w}px"><img src="${uri}" style="width:${s.w}px;height:${s.h}px;display:block"></div><figcaption>chat widget · ${s.w}×${s.h}</figcaption></figure>`;
    }
    return `<figure><div class="phone" style="width:${s.w}px"><img src="${uri}" style="width:${s.w}px;display:block"></div></figure>`;
  };
  const columns = themes.map((theme) => `<section class="${theme === 'dark' ? 'd' : 'l'}"><h1>${theme === 'dark' ? 'Dark' : 'Light'}</h1>${shots.filter((s) => s.item.theme === theme).map(cell).join('')}</section>`).join('');
  const html = `<!doctype html><meta charset="utf-8"><style>
    body { margin: 0; font: 12px -apple-system, system-ui, sans-serif; display: inline-block; }
    .banner { background: #fff3cd; color: #5c4400; padding: 6px 12px; font-weight: 600; width: 0; min-width: 100%; box-sizing: border-box; }
    .row { display: flex; }
    section { padding: 10px 16px 14px; }
    section.l { background: linear-gradient(135deg, #dbeaff, #fae0ed); color: #222; }
    section.d { background: linear-gradient(135deg, #1a1f38, #33193d); color: #ddd; }
    h1 { font-size: 13px; margin: 0 0 8px; }
    figure { margin: 0 0 12px; }
    figcaption { margin-top: 6px; font-weight: 500; }
    .glass { position: relative; overflow: hidden; }
    .glass.l { background: rgba(255,255,255,0.55); box-shadow: inset 0 0 0 0.5px rgba(0,0,0,0.08); }
    .glass.d { background: rgba(255,255,255,0.10); box-shadow: inset 0 0 0 0.5px rgba(255,255,255,0.18); }
    .glass img, .bubble img { display: block; }
    .bubble { border-radius: 16px; overflow: hidden; }
    .bubble.l { background: #ffffff; } .bubble.d { background: #262628; }
    .phone { border-radius: 18px; overflow: hidden; box-shadow: 0 0 0 1px rgba(0,0,0,0.25); }
  </style><div class="banner">Approximate: rendered on the bot's Mac (WebKit), not on the phone</div><div class="row">${columns}</div>`;
  // Measured at 1x, drawn at the scale that keeps the long edge at most maxPixels (as the phone's sheet).
  const measure = await browser.newContext({ viewport: { width: 400, height: 300 }, deviceScaleFactor: 1 });
  let box;
  try {
    const page = await measure.newPage();
    await page.setContent(html, { waitUntil: 'load' });
    box = await page.evaluate(() => { const b = document.body.getBoundingClientRect(); return { w: Math.ceil(b.width), h: Math.ceil(b.height) }; });
  } finally {
    await measure.close();
  }
  const maxPixels = job.kind === 'app_page' ? 1600 : 1800;
  const drawScale = Math.max(0.5, Math.min(scale, Math.floor(maxPixels / Math.max(box.w, box.h, 1) * 4) / 4));
  const context = await browser.newContext({ viewport: { width: Math.max(1, box.w), height: Math.max(1, box.h) }, deviceScaleFactor: drawScale });
  try {
    const page = await context.newPage();
    await page.setContent(html, { waitUntil: 'load' });
    const png = await page.screenshot({ type: 'png', fullPage: true });
    return { png, width: Math.round(box.w * drawScale), height: Math.round(box.h * drawScale) };
  } finally {
    await context.close();
  }
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
}

async function main() {
  const started = Date.now();
  let job;
  try {
    job = JSON.parse(readFileSync(0, 'utf8'));
  } catch (e) {
    return { ok: false, error: 'bad_job', detail: String(e.message || e) };
  }
  job.themes = Array.isArray(job.themes) && job.themes.length ? job.themes.filter((t) => t === 'light' || t === 'dark') : ['light', 'dark'];
  const scale = Math.min(Math.max(Number(job.scale) || 2, 1), 3);
  let webkit;
  try {
    webkit = await loadWebKit();
  } catch (e) {
    return { ok: false, error: e.code || 'renderer_missing', detail: String(e.message || e) };
  }
  let browser;
  try {
    browser = await webkit.launch({ headless: true });
  } catch (e) {
    return { ok: false, error: 'renderer_missing', detail: 'WebKit for Playwright is not installed (npx playwright-core install webkit): ' + String(e.message || e).split('\n')[0] };
  }
  try {
    const shots = [];
    for (const theme of job.themes) {
      if (job.kind === 'app_widget') {
        for (const widget of job.widgets || []) {
          const r = await renderAppWidget(browser, job, widget, theme, scale);
          shots.push({ ...r, w: Math.round(widget.width), h: Math.round(widget.height) });
        }
      } else if (job.kind === 'app_page') {
        const r = await renderAppPage(browser, job, theme, scale);
        shots.push({ ...r, w: (job.page && job.page.width) || 402 });
      } else if (job.kind === 'hub') {
        for (const widget of job.hub || []) {
          const r = await renderHubWidget(browser, job, widget, theme, scale);
          shots.push({ ...r, w: Math.round(widget.width || 171), h: Math.round(widget.height || 96) });
        }
      } else if (job.kind === 'tg_widget') {
        const r = await renderTgWidget(browser, job, theme, scale);
        shots.push({ ...r, w: r.item.width, h: r.item.height });
      } else {
        return { ok: false, error: 'bad_job', detail: 'kind must be app_widget, app_page, tg_widget or hub' };
      }
    }
    if (!shots.length) return { ok: false, error: 'bad_job', detail: 'nothing to render' };
    // raw_dir: each item's own PNG (the widget alone, no sheet), for visual QA (tools/relay-genui-eval/shots.py).
    if (job.raw_dir) {
      shots.forEach((s, i) => { s.item.raw = path.join(job.raw_dir, `${i}-${s.item.theme}.png`); writeFileSync(s.item.raw, s.png); });
    }
    const sheet = await compose(browser, job, shots, scale);
    if (job.out) writeFileSync(job.out, sheet.png);
    return { ok: true, image: job.out || null, width: sheet.width, height: sheet.height, items: shots.map((s) => s.item), total_ms: Date.now() - started };
  } catch (e) {
    return { ok: false, error: 'render_failed', detail: String(e.stack || e).slice(0, 600) };
  } finally {
    await browser.close().catch(() => {});
  }
}

main().then((report) => {
  process.stdout.write(JSON.stringify(report));
  process.exit(0);
}, (e) => {
  process.stdout.write(JSON.stringify({ ok: false, error: 'render_failed', detail: String(e && e.stack || e).slice(0, 600) }));
  process.exit(0);
});
