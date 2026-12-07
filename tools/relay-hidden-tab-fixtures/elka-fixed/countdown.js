
'use strict';
const target = () => new Date(2027, 0, 1);
function display(now) {
  const left = target() - now;
  if (left <= 0) return 'С Новым годом!';
  const minutes = Math.ceil(left / 60000);
  return `${Math.floor(minutes / 60)} ч ${String(minutes % 60).padStart(2, '0')} мин`;
}
if (typeof module !== 'undefined') module.exports = {display, target};
if (typeof document !== 'undefined') {
  const paint = () => { document.getElementById('time').textContent = display(new Date()); };
  paint();
  setInterval(paint, 1000);
  document.addEventListener('visibilitychange', paint);
  const widget = globalThis.relay?.widget;
  widget?.onRefresh?.(paint);
  if (widget?.ready) requestAnimationFrame(() => widget.ready());
}
