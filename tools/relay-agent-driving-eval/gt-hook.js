// Reference ("ground truth") for the snapshot eval (docs/relay-agent-driving.md, "Eval"). Runs in the PAGE world,
// never in the app: the app's script lives in an isolated world and cannot see any of these signals, which is the
// point (the reference must not share the heuristics it grades).
//
// GT_HOOK is a document-start user script (every frame): it records which elements get a pointer/click listener
// through addEventListener (vanilla JS, Lit, Vue, Angular/zone.js, Svelte all attach that way).
// GT_COLLECT runs once the page has settled: every element with a signal of being something a person taps or types
// in gets data-gt-id; the subset a finger can reach in the viewport right now is the reference ("targets").
//
// Signals: native control (a[href], button, input, select, textarea, summary, [contenteditable]), ARIA widget role,
// a listener from the hook, an inline on* handler, React props (onClick & co. on __reactProps$*), Vue 3 invokers
// (_vei), jQuery data events. Not seen: listeners delegated to a container (jQuery .on(sel), React <17 on document
// are covered by the props), and canvas-drawn controls.

(function () {
  if (window.__gtHook) return;
  window.__gtHook = true;
  var TYPES = { click: 1, mousedown: 1, mouseup: 1, pointerdown: 1, pointerup: 1, touchstart: 1, touchend: 1 };
  var marked = new WeakSet();
  var orig = EventTarget.prototype.addEventListener;
  EventTarget.prototype.addEventListener = function (type, fn, opts) {
    try { if (TYPES[type] && this && this.nodeType === 1) marked.add(this); } catch (e) {}
    return orig.apply(this, arguments);
  };
  window.__gtHasListener = function (el) { return marked.has(el); };
})();
