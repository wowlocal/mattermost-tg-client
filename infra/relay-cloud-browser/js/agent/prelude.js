// Relay Agent Browser prelude (docs/relay/AGENT-BROWSER.md §4.1, §8.6). Installed per WebView with
// WebViewCompat.addDocumentStartJavaScript(webView, this, {"*"}), so it runs in every frame before any page script.
// __RELAY_NS__ is the WebView's random namespace. It captures the built-ins the agent's scripts use and keeps them in a
// frozen, non-configurable, non-enumerable property (`<ns>_p`):
//  - the agent's entry points run through `pristine`, which puts the captured originals back for the duration of the
//    call where a page replaced them (and restores the page's afterwards), so Gepetto's verbatim code calls real
//    built-ins too;
//  - Gepetto and the extras are evaluated inside a function whose parameters shadow the global constructors;
//  - async results wait in slots here and are collected by polling (no page-reachable native channel on websites).
// A page can still see this property and call the agent's functions; what the agent tells the bot is never taken from
// the page's own objects. Residual risk accepted in §4.1 / §7.4.
(function () {
  var K = '__RELAY_NS__';
  var KP = K + '_p';
  var O = Object, gopd = O.getOwnPropertyDescriptor, defp = O.defineProperty, hasOwn = O.prototype.hasOwnProperty;
  if (hasOwn.call(window, KP)) return;
  var applyFn = Reflect.apply;
  // Captured before the page's scripts (document start) or later, lazily: then a page that patched them first can lie.
  var early = document.readyState === 'loading';
  var protos = [
    [Element.prototype, 'getBoundingClientRect'], [Element.prototype, 'getClientRects'], [Element.prototype, 'querySelectorAll'],
    [Element.prototype, 'querySelector'], [Element.prototype, 'closest'], [Element.prototype, 'matches'],
    [Element.prototype, 'getAttribute'], [Element.prototype, 'setAttribute'], [Element.prototype, 'hasAttribute'],
    [Element.prototype, 'removeAttribute'], [Element.prototype, 'scrollIntoView'], [Element.prototype, 'scrollBy'],
    [Element.prototype, 'getRootNode'], [Document.prototype, 'querySelectorAll'], [Document.prototype, 'querySelector'],
    [Document.prototype, 'getElementById'], [Document.prototype, 'elementFromPoint'], [Document.prototype, 'createElement'],
    [Document.prototype, 'createRange'], [Document.prototype, 'getSelection'], [Document.prototype, 'execCommand'],
    [DocumentFragment.prototype, 'querySelectorAll'], [DocumentFragment.prototype, 'querySelector'],
    [ShadowRoot.prototype, 'elementFromPoint'], [EventTarget.prototype, 'dispatchEvent'],
    [EventTarget.prototype, 'addEventListener'], [EventTarget.prototype, 'removeEventListener'],
    [HTMLElement.prototype, 'click'], [HTMLElement.prototype, 'focus'], [HTMLElement.prototype, 'blur'],
    [Node.prototype, 'appendChild'], [Node.prototype, 'contains'], [Node.prototype, 'getRootNode'],
    [window, 'getComputedStyle'], [window, 'scrollBy'], [window, 'requestAnimationFrame'], [window, 'getSelection'],
    [JSON, 'stringify'], [JSON, 'parse'],
    [Array.prototype, 'map'], [Array.prototype, 'filter'], [Array.prototype, 'forEach'], [Array.prototype, 'push'],
    [Array.prototype, 'indexOf'], [Array.prototype, 'slice'], [Array.prototype, 'sort'], [Array.prototype, 'concat'],
    [Array.prototype, 'join'], [Array.prototype, 'reduce'], [Array, 'from'],
    [Function.prototype, 'call'], [Function.prototype, 'apply'],
    [String.prototype, 'replace'], [String.prototype, 'trim'], [String.prototype, 'slice'], [String.prototype, 'indexOf'],
    [String.prototype, 'toLowerCase'], [String.prototype, 'split'], [RegExp.prototype, 'test'], [RegExp.prototype, 'exec'],
    [Object, 'assign'], [Object, 'keys'],
    [Node.prototype, 'textContent'], [Node.prototype, 'parentNode'], [Node.prototype, 'childNodes'],
    [HTMLElement.prototype, 'innerText'], [Element.prototype, 'tagName'], [Element.prototype, 'shadowRoot'],
    [Element.prototype, 'id'], [Element.prototype, 'className']
  ];
  var saved = [];
  for (var i = 0; i < protos.length; i++) {
    var d = gopd(protos[i][0], protos[i][1]);
    if (d) saved.push({ o: protos[i][0], n: protos[i][1], d: d });
  }
  var G = {
    JSON: JSON, Map: Map, Set: Set, WeakMap: WeakMap, WeakRef: window.WeakRef, MutationObserver: MutationObserver,
    PointerEvent: window.PointerEvent, MouseEvent: MouseEvent, KeyboardEvent: KeyboardEvent, InputEvent: InputEvent,
    Event: Event, TouchEvent: window.TouchEvent, Touch: window.Touch, CSSStyleSheet: window.CSSStyleSheet
  };
  var GLOBAL_NAMES = ['JSON', 'Map', 'Set', 'WeakMap', 'WeakRef', 'MutationObserver', 'PointerEvent', 'MouseEvent',
    'KeyboardEvent', 'InputEvent', 'Event', 'TouchEvent', 'Touch', 'CSSStyleSheet'];
  var globalsList = [];
  for (var g = 0; g < GLOBAL_NAMES.length; g++) globalsList.push(G[GLOBAL_NAMES[g]]);
  var stringify = JSON.stringify;
  var ns = null;
  var slots = new Map();
  var mapGet = Map.prototype.get, mapSet = Map.prototype.set, mapDelete = Map.prototype['delete'];
  var restoredCount = 0, lockedCount = 0;

  function same(a, b) {
    return a.value === b.value && a.get === b.get && a.set === b.set;
  }

  // Runs fn with the captured originals in place where the page replaced them; the page's versions come back after.
  function pristine(fn) {
    var swapped = [];
    for (var i = 0; i < saved.length; i++) {
      var s = saved[i], cur = gopd(s.o, s.n);
      if (cur && same(cur, s.d)) continue;
      if (cur && !cur.configurable) { lockedCount++; continue; }
      try {
        defp(s.o, s.n, s.d);
        swapped.push({ s: s, cur: cur });
      } catch (e) { lockedCount++; }
    }
    if (swapped.length) restoredCount++;
    try {
      return fn();
    } finally {
      for (var j = swapped.length - 1; j >= 0; j--) {
        try {
          if (swapped[j].cur) defp(swapped[j].s.o, swapped[j].s.n, swapped[j].cur);
          else delete swapped[j].s.o[swapped[j].s.n];
        } catch (e) {}
      }
    }
  }

  var P = {
    globalsList: globalsList,
    globalNames: GLOBAL_NAMES,
    pristine: pristine,
    ns: function () { return ns; },
    adopt: function (value) { if (!ns && value && typeof value === 'object') ns = value; return !!ns; },
    // Async results: a slot per call id, collected by the native side's polling.
    put: function (id, value) { applyFn(mapSet, slots, [id, value]); },
    take: function (id) {
      var v = applyFn(mapGet, slots, [id]);
      if (v === undefined) return null;
      applyFn(mapDelete, slots, [id]);
      return v;
    },
    json: function (v) {
      try { return applyFn(stringify, JSON, [v === undefined ? null : v]); } catch (e) { return applyFn(stringify, JSON, [String(v)]); }
    },
    trust: function () { return { restored: restoredCount, locked: lockedCount, captured: saved.length, early: early }; }
  };
  O.freeze(P);
  defp(window, KP, { value: P, enumerable: false, configurable: false, writable: false });
})();
