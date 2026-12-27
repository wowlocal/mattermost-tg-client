// The "buy beans" task's config: the bot's defaults (app data "task.buy-beans") with the person's edits on top
// (localStorage, also told to the bot so it can keep them in the data). Shared by the widget and the app page.
const TASK_NAME = 'buy-beans';
const DEFAULT_TASK = {
  title: '🛒 Buying coffee beans',
  url: 'http://127.0.0.1:8931/',
  instructions: '1. Open the product page of the beans named in details (product).\n' +
    '2. Choose the quantity and grind from details, then tap Add to cart.\n' +
    '3. Open the cart, check that it holds only these beans in that quantity (empty it first if it holds anything else), then tap Checkout.\n' +
    '4. If the shop asks you to sign in, hand the page over for sign-in.\n' +
    '5. On checkout keep the saved address, choose Standard delivery, tap Continue to payment.\n' +
    '6. On the payment page check the total and the address.',
  success: 'The order confirmation page ("Thank you, your order is placed") with an order number. Report order_id, total and delivery_date exactly as the page shows them.',
  confirm: 'before_payment',
  details: {product: 'Ethiopia Guji', quantity: 2, grind: 'Whole bean'}
};

async function loadTaskConfig() {
  let base = {};
  try { const d = await relay.data('task.' + TASK_NAME); if (d && d.value) base = d.value; } catch (e) {}
  let mine = {};
  try { mine = JSON.parse(localStorage.getItem('task.' + TASK_NAME) || '{}'); } catch (e) {}
  const cfg = Object.assign({}, DEFAULT_TASK, base, mine);
  cfg.details = Object.assign({}, DEFAULT_TASK.details, base.details || {}, mine.details || {});
  return cfg;
}

function saveTaskConfig(edits) {
  localStorage.setItem('task.' + TASK_NAME, JSON.stringify(edits));
  try { relay.agent.tell('task_config_edited', {task: TASK_NAME, config: edits}); } catch (e) {}
}

function startBuy(cfg) {
  return relay.agent.task({
    name: TASK_NAME, title: cfg.title, url: cfg.url, instructions: cfg.instructions, success: cfg.success,
    data: cfg.details, confirm: cfg.confirm, into: 'last_order', status_key: 'buy_status',
    result_keys: ['order_id', 'total', 'delivery_date']
  });
}

const STATE_TEXT = {queued: 'Starting…', running: 'Buying…', needs_you: 'Needs you', done: 'Ordered', failed: 'Failed', cancelled: 'Cancelled'};
