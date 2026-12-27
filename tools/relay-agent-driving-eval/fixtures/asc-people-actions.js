// Run by `harness run --actions` in the last driver's world on fixtures/asc-people.html: for every case, a tap by
// index when the snapshot lists it (or something around it), else a tap at its centre (tap_at), and whether the
// page's own handler saw it (#log). Answers {case: {how, index?, reached}}.
(function () {
  var NS = window.__gepetto, out = {};
  function flatParent(n) { return n.assignedSlot || n.parentNode || n.host || null; }
  function flatContains(a, b) { for (var n = b; n; n = flatParent(n)) { if (n === a) return true; } return false; }
  var snap, els;
  function look() {
    snap = NS.snapshot({ viewportOnly: true, maxElements: 80, textMax: 100, includeText: false, forAgent: true });
    els = snap.elements.map(function (e) { return NS.elementForRef(e.ref); });
  }
  function indexFor(el) {
    for (var i = 0; i < els.length; i++) { if (els[i] && (els[i] === el || flatContains(el, els[i]))) return i; }
    for (var j = 0; j < els.length; j++) { if (els[j] && flatContains(els[j], el) && els[j].getBoundingClientRect().width < 100) return j; }
    return -1;
  }
  function log() { return document.getElementById('log').textContent; }
  var cases = document.querySelectorAll('[data-case]');
  for (var c = 0; c < cases.length; c++) {
    var el = cases[c], name = el.getAttribute('data-case');
    (el.getRootNode().host || el).scrollIntoView({ block: 'center' });
    look();
    var before = log(), i = indexFor(el), r;
    if (i >= 0) { r = NS.click(i); out[name] = { how: 'index', index: i }; }
    else {
      var b = el.getBoundingClientRect(), x = b.left + Math.min(b.width / 2, 8), y = b.top + b.height / 2;
      r = NS.tapAt ? NS.tapAt(x, y, window.innerWidth, window.innerHeight) : { ok: false, error: 'no tapAt' };
      out[name] = { how: 'point', what: r.what, error: r.error };
    }
    var added = log().slice(before.length);
    out[name].reached = added.indexOf('tapped ' + name) !== -1 || (name === 'H' && added.indexOf('tapped H') !== -1);
    out[name].log = added.trim();
  }
  // Negatives: never listed (a control under a click-outside catcher, a honeypot).
  var negs = document.querySelectorAll('[data-neg]');
  for (var g = 0; g < negs.length; g++) {
    var ne = negs[g];
    ne.scrollIntoView({ block: 'center' });
    look();
    var listed = els.some(function (x) { return x === ne; });
    out['neg-' + ne.getAttribute('data-neg')] = { how: 'negative', reached: !listed, log: listed ? 'LISTED' : 'not listed' };
  }
  return JSON.stringify(out);
})()
