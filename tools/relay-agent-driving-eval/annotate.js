// Runs in the driver's world right after its snapshot (gt-hook.js explains the reference). For each listed element:
// the reference ids on it, its ancestors and descendants (as before), and what a tap on it reaches: the driver's own
// tap point (NS.tapPoint when the driver has one, else the before driver's point: the centre of the first fragment
// clipped to the viewport), the node the driver dispatches to there (the deepest hit when it is inside the element,
// else the element), and the reference ids from that node up, with their depth. score.py credits each listed element
// with the innermost reference target on that chain: one target per element, by effect.
(function (refs) {
  var NS = window.__gepetto;
  function flatParent(n) { return n.assignedSlot || n.parentNode || n.host || null; }
  function flatContains(a, b) { for (var n = b; n; n = flatParent(n)) { if (n === a) return true; } return false; }
  function deepHit(doc, x, y) {
    var hit = doc.elementFromPoint(x, y);
    for (var d = 0; hit && hit.shadowRoot && d < 16; d++) {
      var inner = hit.shadowRoot.elementFromPoint ? hit.shadowRoot.elementFromPoint(x, y) : null;
      if (!inner || inner === hit) break;
      hit = inner;
    }
    return hit;
  }
  function legacyPoint(el) {
    var w = el.ownerDocument.defaultView, vw = w.innerWidth || 1, vh = w.innerHeight || 1;
    var rs = el.getClientRects();
    if (!rs.length) rs = [el.getBoundingClientRect()];
    for (var i = 0; i < rs.length; i++) {
      var r = rs[i], l = Math.max(r.left, 0), t = Math.max(r.top, 0), rt = Math.min(r.right, vw), b = Math.min(r.bottom, vh);
      if (rt - l >= 1 && b - t >= 1) return { x: (l + rt) / 2, y: (t + b) / 2 };
    }
    var c = el.getBoundingClientRect();
    return { x: c.left + c.width / 2, y: c.top + c.height / 2 };
  }
  return JSON.stringify(refs.map(function (ref) {
    var el = NS.elementForRef(ref);
    if (!el) return null;
    var anc = [];
    for (var n = flatParent(el), d = 0; n && d < 12; n = flatParent(n), d++) { if (n.nodeType === 1 && n.getAttribute('data-gt-id')) anc.push(n.getAttribute('data-gt-id')); }
    var desc = [];
    var inner = el.querySelectorAll ? el.querySelectorAll('[data-gt-id]') : [];
    for (var i = 0; i < inner.length && i < 40; i++) desc.push(inner[i].getAttribute('data-gt-id'));
    if (el.shadowRoot) { var sh = el.shadowRoot.querySelectorAll('[data-gt-id]'); for (var j = 0; j < sh.length && j < 40; j++) desc.push(sh[j].getAttribute('data-gt-id')); }
    var p = (NS.tapPoint && NS.tapPoint(el)) || legacyPoint(el);
    var hit = p ? deepHit(el.ownerDocument, p.x, p.y) : null;
    var target = hit && (hit === el || flatContains(el, hit)) ? hit : el;
    var chain = [];
    for (var m = target, k = 0; m && k < 16; m = flatParent(m), k++) {
      if (m.nodeType === 1 && m.getAttribute('data-gt-id')) chain.push([m.getAttribute('data-gt-id'), k]);
    }
    return { ref: ref, self: el.getAttribute('data-gt-id') || null, anc: anc, desc: desc, chain: chain, point: p };
  }));
})
