(() => {
  'use strict';
  const relay = window.relay;
  const url = document.querySelector('#ozon').href;
  const price = document.querySelector('#price');
  const checked = document.querySelector('#checked');
  const status = document.querySelector('#status');
  const retry = document.querySelector('#retry');
  const diagnostics = document.querySelector('#diagnostics');
  const key = 'ozon-tree.price.5812004429.v1';
  const formatPrice = new Intl.NumberFormat('ru-RU');
  const formatDate = new Intl.DateTimeFormat('ru-RU', {day:'numeric', month:'short', year:'numeric'});
  let quote = null, started = -Infinity, pending = false;
  const valid = q => q && Number.isSafeInteger(q.rub) && q.rub > 0 && Number.isFinite(q.at) && q.at > 0 && q.at <= Date.now();
  function restore() {
    try {
      const saved = JSON.parse(localStorage.getItem(key));
      if (valid(saved) && (!quote || saved.at > quote.at)) quote = saved;
    } catch (_) { /* The bundled snapshot is still available offline. */ }
  }
  async function restoreVerified() {
    try {
      const saved = (await relay?.data?.('ozon-verified'))?.value;
      if (valid(saved) && (!quote || saved.at > quote.at)) {
        quote = saved;
        paint(status.textContent);
      }
    } catch (_) { /* No shared fallback; continue with the local one. */ }
  }
  function paint(message) {
    if (quote) {
      price.textContent = `${formatPrice.format(quote.rub)} ₽`;
      checked.textContent = formatDate.format(quote.at).replace(/\sг\.?$/, '');
      checked.title = new Date(quote.at).toLocaleString('ru-RU');
    }
    status.textContent = message;
  }

  // Self-contained so Relay can also run it in the hidden Ozon browser tab.
  function readOffer(doc, href) {
    if (!doc?.querySelectorAll) { doc = document; href = location.href; }
    const source = new URL(href);
    if (source.origin !== 'https://www.ozon.ru' || !/^\/product\/[\w-]*5812004429\/?$/.test(source.pathname)) return null;
    const title = doc.querySelector('h1')?.textContent || doc.title;
    if (!/[её]лка/i.test(title) || !/\b150\s*см/i.test(title)) return null;
    const norm = text => (text || '').replace(/\s+/g, ' ').trim();
    // Ozon writes "15 000 ₽15 000 ₽" with no space between two prices: put one back before reading the amounts.
    const amounts = text => [...text.replace(/₽(?=\d)/g, '₽ ').matchAll(/(?:^|[^\d])([1-9]\d{0,2}(?: \d{3})+|[1-9]\d*) ?₽/g)].map(m => Number(m[1].replace(/ /g, '')));
    const values = new Set();
    // Desktop (webPrice, webOzonPrice) and the phone's layout (webMobPriceCompact, what Relay's hidden tab gets).
    for (const section of doc.querySelectorAll('[data-widget="webPrice"], [data-widget="webOzonPrice"], [data-widget="webMobPriceCompact"], [data-widget*="Price"]')) {
      const text = norm(section.innerText || section.textContent);
      if (!/С банками/i.test(text)) continue;
      const numbers = amounts(text);
      if (numbers.length === 1) values.add(numbers[0]);
      if (numbers.length >= 2 && numbers[0] < numbers[1] && /[−–-]\s*\d{1,2}%/.test(text)
        && numbers.every((n,i) => i <= 1 || n === numbers[1])) values.add(numbers[0]);
    }
    if (values.size) return values.size === 1 ? [...values][0] : null;
    // The verified Ozon layout has the three prices and a discount together before the bank label.
    const lead = norm(doc.body?.innerText || doc.body?.textContent).slice(0, 1700);
    const observed = lead.match(/Похожие\s+([\d ]+?)\s*₽\s*([\d ]+?)\s*₽\s*\2\s*₽\s*[−–-]\s*\d{1,2}%\s+С банками/);
    if (observed) {
      const current = Number(observed[1].replace(/ /g,''));
      const regular = Number(observed[2].replace(/ /g,''));
      if (current > 0 && current < regular) return current;
    }
    return null;
  }

  function failureCode(error) {
    return /^[a-z0-9_]{1,40}$/i.test(error?.code || '') ? error.code : 'ошибка';
  }
  // What the hidden tab saw when it failed (Relay 2026-12: status, title, phase on the error), in a few words.
  function pageNote(error) {
    const bits = [];
    if (Number.isInteger(error?.status) && error.status > 0) bits.push(`HTTP ${error.status}`);
    if (error?.code === 'wait_timeout' && error?.status === 200) bits.push('страница открылась, цены нет');
    else if (typeof error?.title === 'string' && error.title) bits.push(`«${error.title.slice(0, 40)}»`);
    return bits.length ? ` — ${bits.join(', ')}` : '';
  }
  const log = (...parts) => { try { relay?.log?.(...parts); } catch (_) {} };
  async function bounded(ms, run) {
    const controller = new AbortController();
    let timer;
    try {
      return await Promise.race([Promise.resolve().then(() => run(controller.signal)), new Promise((_, reject) => {
        timer = setTimeout(() => {
          reject(Object.assign(new Error('Timed out'), {code:'timeout'}));
          controller.abort();
        }, ms);
      })]);
    } finally { clearTimeout(timer); }
  }
  async function getPrice(trace) {
    if (relay?.fetch) {
      try {
        const parsed = await bounded(7000, async signal => {
          const response = await relay.fetch(url, {timeout:6500, signal});
          if (!response.ok) { trace.push(`HTTP: ${response.status}`); log('Ozon fetch', response.status); return null; }
          const offer = readOffer(new DOMParser().parseFromString(await response.text(), 'text/html'), response.url || url);
          if (!offer) trace.push('HTTP: нет цены');
          return offer;
        });
        if (parsed) return {rub:parsed, via:'HTTP'};
      } catch (error) { trace.push(`HTTP: ${failureCode(error)}`); }
    }
    if (relay?.browse) {
      // The hidden tab takes a few seconds (Ozon's check, then the page): show that it is working, with a counter.
      const tabStarted = performance.now();
      const tick = () => { diagnostics.textContent = [...trace, `Открываем скрытую вкладку… ${Math.round((performance.now() - tabStarted) / 1000)} с`].join(' · '); };
      tick();
      const ticker = setInterval(tick, 1000);
      try {
        const rub = await bounded(26500, signal => relay.browse(url, readOffer, {
          interactive:false, waitFor:readOffer, timeout:25000, signal,
        }));
        if (rub) { log('Ozon hidden tab ok', rub); return {rub, via:'скрытая вкладка'}; }
        trace.push('Вкладка: нет цены');
      } catch (error) {
        if (error?.code === 'snapshot') throw error;
        const blockers = (Array.isArray(error?.blockers) ? error.blockers : [])
          .filter(x => typeof x === 'string' && /^[a-z0-9_ -]{1,30}$/i.test(x)).slice(0,3);
        trace.push(`Вкладка: ${failureCode(error)}${blockers.length ? ` (${blockers.join(', ')})` : ''}${pageNote(error)}`);
        try { relay?.log?.error?.('Ozon hidden tab', failureCode(error), error?.status, error?.title, error?.phase); } catch (_) {}
      } finally { clearInterval(ticker); }
    } else { trace.push('Вкладка: нет поддержки'); }
    throw new Error('No matching offer');
  }
  async function refresh(force = false) {
    if (pending || (!force && (performance.now() - started < 15000 || document.visibilityState === 'hidden'))) return;
    pending = true;
    retry.textContent = 'Проверяем…';
    diagnostics.textContent = 'Запрашиваем страницу Ozon…';
    const trace = [];
    started = performance.now();
    restore();
    paint('Проверяю Ozon…');
    try {
      const {rub, via} = await getPrice(trace);
      const next = {rub, at:Date.now()};
      if (!valid(next)) throw new Error('No matching offer');
      quote = next;
      try { localStorage.setItem(key, JSON.stringify(quote)); } catch (_) {}
      paint('Цена проверена');
      diagnostics.textContent = `${new Date(next.at).toLocaleTimeString('ru-RU')} · ${via}`;
    } catch (error) {
      restore();
      paint(error?.code === 'snapshot' ? 'Последняя цена' : 'Не удалось проверить');
      diagnostics.textContent = error?.code === 'snapshot' ? 'Предпросмотр: скрытая вкладка недоступна' : trace.join(' · ');
      if (trace.length) console.info('Ozon refresh:', ...trace);
    } finally {
      pending = false;
      retry.textContent = 'Проверить цену';
      relay?.widget?.ready?.();
    }
  }
  restore();
  paint('Последняя цена');
  void restoreVerified();
  if (relay?.fetch || relay?.browse) void refresh();
  else diagnostics.textContent = 'Relay не предоставил доступ к сети';
  relay?.widget?.ready?.();
  relay?.widget?.onRefresh?.(() => refresh());
  document.addEventListener('visibilitychange', () => refresh());
  retry.addEventListener('click', () => refresh(true));
  window.addEventListener('storage', e => {
    if (e.key === key) { restore(); paint(pending ? 'Проверяю Ozon…' : 'Последняя цена'); }
  });
})();
