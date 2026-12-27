'use strict';
(() => {
  const relay = window.relay;
  const api = relay?.agent?.task;
  const name = 'drawer-cart';
  // The owner's phone-price dns-cart widget (2026-12-07), with a harmless task: the drawer smoke checks the tap
  // reaches relay.agent.task and cancels the task at once. Everything below is the widget's own code.
  const defaults = {
    title: 'Drawer tap check',
    url: 'https://example.com/',
    instructions: 'Open the page and reply with its title. Do not click, type or buy anything.',
    success: 'Return title (the page title).',
    confirm: 'before_payment',
    details: {model: 'Example', storage: '-', color: '-', sku: 'drawer-tap', city: 'Test', quantity: 1}
  };
  const start = document.getElementById('start');
  const cancel = document.getElementById('cancel');
  const status = document.getElementById('status');
  const settings = document.getElementById('cart-config');
  const busyStates = new Set(['queued', 'running', 'needs_you']);
  let cfg = defaults, current, watched, busy = false, refreshRevision = 0;
  function showError(err) {
    status.textContent = ({agent_unavailable:'Hermes не в сети', unsupported:'Обнови Relay для запуска задачи', needs_tap:'Нажми кнопку ещё раз', confirm_declined:'Запуск отменён'})[err?.code] || 'Не удалось запустить или открыть задачу';
  }
  function render(task) {
    current = task;
    start.textContent = busyStates.has(task?.state) ? 'Открыть задачу' : task?.state === 'done' ? 'Открыть результат' : 'Добавить в корзину';
    cancel.hidden = !busyStates.has(task?.state);
    status.textContent = ({queued:'Задача в очереди', running:task?.progress || 'Проверяю корзину DNS', needs_you:task?.asked || 'Нужно твоё действие', done:'Товар проверен в корзине', failed:task?.error || 'Корзину не удалось проверить', cancelled:'Задача отменена'})[task?.state] || 'Без оформления и оплаты';
    status.title = status.textContent;
  }
  function watch(task) {
    render(task);
    if (!task?.id || watched === task.id) return;
    const id = watched = task.id;
    api.onUpdate?.(id, next => { if (watched === id) render(next); });
  }
  async function refresh() {
    const rev = ++refreshRevision;
    try {
      const saved = (await relay?.data?.('task.drawer-cart'))?.value;
      if (rev !== refreshRevision) return;
      if (saved?.url === defaults.url && saved?.details?.sku === defaults.details.sku && saved?.details?.city === defaults.details.city) cfg = saved;
      if (settings) settings.textContent = `${cfg.details.city} · ${cfg.details.model}, ${cfg.details.storage}, ${cfg.details.color} · код ${cfg.details.sku}. Остановиться в корзине, без оформления и оплаты.`;
      if (!api) return showError({code:'unsupported'});
      const list = await api.list();
      if (rev !== refreshRevision || busy) return;
      const tasks = Array.isArray(list) ? list : list?.tasks || [];
      watch(tasks.find(t => t.name === name && busyStates.has(t.state)) || tasks.find(t => t.name === name && t.state === 'done'));
    } catch (err) { if (rev === refreshRevision && !busy) showError(err); }
    finally { if (rev === refreshRevision && !busy) start.disabled = !api; }
  }
  start.addEventListener('click', async () => {
    if (busy || !api) return;
    busy = start.disabled = true;
    ++refreshRevision;
    try {
      if (current?.id && (busyStates.has(current.state) || current.state === 'done')) await api.open(current.id);
      else {
        status.textContent = 'Запускаю задачу…';
        watch(await api({name, title:cfg.title, url:cfg.url, instructions:cfg.instructions, success:cfg.success, data:cfg.details, confirm:'before_payment', into:'drawer_cart_result', status_key:'drawer_cart_status', result_keys:['title']}));
      }
    } catch (err) { showError(err); }
    finally { busy = start.disabled = false; }
  });
  cancel.addEventListener('click', async () => {
    if (!current?.id || cancel.disabled) return;
    cancel.disabled = true;
    try { await api.cancel(current.id); await refresh(); }
    catch (err) { showError(err); }
    finally { cancel.disabled = false; }
  });
  refresh();
  relay?.onData?.(refresh);
  relay?.widget?.onRefresh?.(refresh);
  requestAnimationFrame(() => relay?.widget?.ready?.());
})();