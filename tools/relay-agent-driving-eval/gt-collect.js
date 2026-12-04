// See gt-hook.js.
(function () {
  var NATIVE = 'a[href], button, input:not([type=hidden]), select, textarea, summary, [contenteditable=""], [contenteditable=true], [contenteditable=plaintext-only]';
  var ROLES = /^(button|link|checkbox|radio|switch|tab|menuitem|menuitemcheckbox|menuitemradio|option|textbox|searchbox|combobox|slider|spinbutton|treeitem)$/;
  var PROPS = /^on(Click|MouseDown|MouseUp|PointerDown|PointerUp|TouchStart|TouchEnd)(Capture)?$/;
  var VUE = /^on(Click|Mousedown|Mouseup|Pointerdown|Pointerup|Touchstart|Touchend)/;
  var vw = window.innerWidth, vh = window.innerHeight;
  var nextId = 1;
  function flatParent(n) { return n.assignedSlot || n.parentNode || n.host || null; }
  function flatContains(a, b) { for (var n = b; n; n = flatParent(n)) { if (n === a) return true; } return false; }
  function deepHit(doc, x, y) {
    var hit = doc.elementFromPoint(x, y);
    for (var d = 0; hit && d < 16; d++) {
      if (hit.shadowRoot && hit.shadowRoot.elementFromPoint) {
        var inner = hit.shadowRoot.elementFromPoint(x, y);
        if (inner && inner !== hit) { hit = inner; continue; }
      }
      if ((hit.tagName === 'IFRAME' || hit.tagName === 'FRAME')) {
        var cd = null; try { cd = hit.contentDocument; } catch (e) {}
        if (cd) { var r = hit.getBoundingClientRect(); var ih = cd.elementFromPoint(x - r.left, y - r.top); if (ih) { hit = ih; continue; } }
      }
      break;
    }
    return hit;
  }
  function frameOffset(el) {
    var x = 0, y = 0, win = el.ownerDocument.defaultView;
    while (win && win !== window.top && win.frameElement) { var r = win.frameElement.getBoundingClientRect(); x += r.left; y += r.top; win = win.parent; }
    return { x: x, y: y };
  }
  function roots(doc, out) {
    out.push(doc);
    var all = doc.querySelectorAll('*');
    for (var i = 0; i < all.length; i++) {
      var el = all[i];
      if (el.shadowRoot) roots(el.shadowRoot, out);
      if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') { try { if (el.contentDocument) roots(el.contentDocument, out); } catch (e) {} }
    }
    return out;
  }
  function signals(el) {
    var s = [];
    try {
      if (el.matches(NATIVE) && !el.disabled) s.push('native');
      var role = (el.getAttribute('role') || '').toLowerCase().split(/\s+/)[0];
      if (ROLES.test(role)) s.push('aria');
      var w = el.ownerDocument.defaultView || window;
      if (w.__gtHasListener && w.__gtHasListener(el)) s.push('listener');
      if (typeof el.onclick === 'function' || el.hasAttribute('onclick') || typeof el.onmousedown === 'function' || typeof el.ontouchstart === 'function') s.push('inline');
      for (var k in el) {
        if (k.indexOf('__reactProps$') === 0 || k.indexOf('__reactEventHandlers$') === 0) {
          var p = el[k];
          if (p) for (var pk in p) { if (PROPS.test(pk) && typeof p[pk] === 'function') { s.push('react'); break; } }
        }
      }
      if (el._vei) { for (var vk in el._vei) { if (VUE.test(vk)) { s.push('vue'); break; } } }
      var jq = w.jQuery || w.$;
      if (jq && jq._data) { var ev = jq._data(el, 'events'); if (ev && (ev.click || ev.mousedown || ev.touchstart || ev.tap)) s.push('jquery'); }
    } catch (e) {}
    return s;
  }
  function textOf(n) { return (n && (n.textContent || '') || '').replace(/\s+/g, ' ').trim(); }
  function nameHints(el) {
    var h = {};
    var al = el.getAttribute('aria-label'); if (al) h.ariaLabel = al.slice(0, 60);
    var by = el.getAttribute('aria-labelledby');
    if (by) { var root = el.getRootNode(); var t = by.split(/\s+/).map(function (id) { var e = root.getElementById ? root.getElementById(id) : null; return textOf(e); }).join(' ').trim(); if (t) h.labelledBy = t.slice(0, 60); }
    if (el.title) h.title = String(el.title).slice(0, 60);
    var st = el.querySelector && el.querySelector('svg title'); if (st && textOf(st)) h.svgTitle = textOf(st).slice(0, 60);
    var img = el.querySelector && el.querySelector('img[alt]'); if (img && img.alt) h.alt = img.alt.slice(0, 60);
    var it = (el.innerText || '').replace(/\s+/g, ' ').trim(); if (it) h.text = it.slice(0, 60);
    if (el.placeholder) h.placeholder = String(el.placeholder).slice(0, 60);
    var desc = el.getAttribute('aria-describedby'); if (desc) { var root2 = el.getRootNode(); var d = root2.getElementById ? root2.getElementById(desc.split(/\s+/)[0]) : null; if (textOf(d)) h.describedBy = textOf(d).slice(0, 60); }
    return h;
  }
  var out = [], all = roots(document, []), crossFrames = [];
  for (var r = 0; r < all.length; r++) {
    var list = all[r].querySelectorAll ? all[r].querySelectorAll('*') : [];
    for (var i = 0; i < list.length; i++) {
      var el = list[i];
      if (el.closest && (el.closest('#__gep_overlay') || el.closest('#__relay_marks'))) continue;
      if (el.tagName === 'IFRAME') {
        var cdoc = null; try { cdoc = el.contentDocument; } catch (e) {}
        var fr = el.getBoundingClientRect();
        if (!cdoc && fr.width > 20 && fr.height > 20 && fr.bottom > 0 && fr.top < vh && fr.right > 0 && fr.left < vw) crossFrames.push({ x: fr.left, y: fr.top, w: fr.width, h: fr.height, src: (el.src || '').slice(0, 120) });
      }
      if (el === el.ownerDocument.documentElement || el === el.ownerDocument.body) continue;
      var s = signals(el);
      if (!s.length) continue;
      var id = 'g' + (nextId++);
      el.setAttribute('data-gt-id', id);
      var rect = el.getBoundingClientRect(), off = frameOffset(el);
      var box = { x: rect.left + off.x, y: rect.top + off.y, w: rect.width, h: rect.height };
      var cs = el.ownerDocument.defaultView.getComputedStyle(el);
      // Effective opacity: an element in a faded-out (opacity 0) banner is not visible, whatever its own opacity.
      var op = 1;
      for (var on = el; on; on = flatParent(on)) { if (on.nodeType === 1) op *= parseFloat(on.ownerDocument.defaultView.getComputedStyle(on).opacity || '1'); }
      var visible = cs.visibility !== 'hidden' && cs.display !== 'none' && op > 0.05 && box.w >= 2 && box.h >= 2;
      var inView = box.x + box.w > 0 && box.y + box.h > 0 && box.x < vw && box.y < vh;
      var huge = box.w * box.h > 0.5 * vw * vh && s.indexOf('native') === -1;
      var reachable = false;
      if (visible && inView && !huge) {
        var pts = [[0.5, 0.5]]; for (var gx = 0; gx < 4; gx++) for (var gy = 0; gy < 4; gy++) pts.push([0.125 + gx * 0.25, 0.125 + gy * 0.25]);
        for (var q = 0; q < pts.length && !reachable; q++) {
          var px = box.x + box.w * pts[q][0], py = box.y + box.h * pts[q][1];
          if (px < 0 || py < 0 || px >= vw || py >= vh) continue;
          var hit = deepHit(document, px, py);
          if (hit && (hit === el || flatContains(el, hit))) reachable = true;
          else if (hit && el.labels) { for (var L = 0; L < el.labels.length; L++) { if (flatContains(el.labels[L], hit)) reachable = true; } }
        }
      }
      out.push({ id: id, tag: el.tagName.toLowerCase(), role: el.getAttribute('role') || '', signals: s, box: box,
                 target: reachable, visible: visible, inView: inView, huge: huge,
                 shadow: el.getRootNode() instanceof ShadowRoot, frame: el.ownerDocument !== document, dataCase: el.getAttribute('data-case') || undefined,
                 iconOnly: !(el.innerText || '').trim() && !el.matches('input, select, textarea'),
                 names: nameHints(el) });
    }
  }
  return JSON.stringify({ url: location.href, title: document.title, vw: vw, vh: vh, elements: out, crossFrames: crossFrames,
                          canvases: Array.prototype.filter.call(document.querySelectorAll('canvas'), function (c) { var b = c.getBoundingClientRect(); return b.width * b.height > 0.2 * vw * vh && b.bottom > 0 && b.top < vh; }).length });
})()
