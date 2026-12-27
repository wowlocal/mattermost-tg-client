// What the agent is shown of a page: the snapshot that replaces Gepetto's (`Vendor/PageScript.swift`), for
// docs/relay-agent-driving.md (D1–D5). Gepetto listed an element only when one probe at its centre hit it, which
// dropped icons beside clickable headings, half-clipped controls, controls inside a scrolling panel (even from a full
// snapshot) and anything hidden from assistive tech; and it named icon-only controls only by aria-label or text.
//
// The rules follow, without copying code: page-agent's isTopElement (several probes) and data-scrollable, browser-use's
// paint-order rule (a transparent layer does not hide what is under it), distinct-child propagation and image context,
// and Playwright's click-target root and accessible-name order (credits in the design doc).
//
// It is evaluated after Gepetto's script and before PageScriptExtras, in the same isolated content world; Extras wraps
// the `snapshot` defined here (hoverables, agent indexes, rich editors' values). Gepetto's other functions (blockers,
// consent, click, type) are untouched. Refs are Gepetto's `data-gep-ref`; this script keeps its own map of them and
// answers `elementForRef` first, then Gepetto's.

import Foundation

enum PageScriptObserve {
    static let source: String = #"""
    (function () {
      var NS = window.__gepetto;
      if (!NS || NS.observe === 2) { return; }
      var baseElementForRef = NS.elementForRef;

      // ---- Helpers (Gepetto's are private to its closure) -----------------------------------------------------------
      function flatParent(n) { return n.assignedSlot || n.parentNode || n.host || null; }
      function flatParentElement(n) { var p = flatParent(n); while (p && p.nodeType !== 1) p = flatParent(p); return p; }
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
      function win(el) { return el.ownerDocument.defaultView || window; }
      function norm(s) { return String(s || '').replace(/ /g, ' ').replace(/\s+/g, ' ').trim(); }
      function cut(s, n) { s = norm(s); return s.length > n ? s.slice(0, n - 1) + '…' : s; }
      function frameOffset(el) {
        var x = 0, y = 0, w = win(el);
        while (w && w !== window.top && w.frameElement) {
          var f = w.frameElement, r = f.getBoundingClientRect();
          x += r.left + f.clientLeft; y += r.top + f.clientTop; w = w.parent;
        }
        return { x: x, y: y };
      }
      function collectRoots(doc) {
        var roots = [doc], all = doc.querySelectorAll('*');
        for (var i = 0; i < all.length; i++) {
          var el = all[i];
          if (el.shadowRoot) roots = roots.concat(collectRoots(el.shadowRoot));
          if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') { try { if (el.contentDocument) roots = roots.concat(collectRoots(el.contentDocument)); } catch (e) {} }
        }
        return roots;
      }

      // Per-snapshot caches: computed styles are the cost on big pages.
      var styleCache = null;
      function style(el) {
        var s = styleCache && styleCache.get(el);
        if (!s) { s = win(el).getComputedStyle(el); if (styleCache) styleCache.set(el, s); }
        return s;
      }

      // ---- What is interactive ---------------------------------------------------------------------------------------
      var ROLES = 'button|link|checkbox|radio|switch|tab|menuitem|menuitemcheckbox|menuitemradio|option|textbox|searchbox|combobox|slider|spinbutton|treeitem';
      var INTERACTIVE = 'a[href], button, input:not([type=hidden]), select, textarea, summary, ' +
        ROLES.split('|').map(function (r) { return '[role=' + r + ']'; }).join(', ') +
        ', [contenteditable=""], [contenteditable=true], [contenteditable=plaintext-only], [onclick], [tabindex]:not([tabindex="-1"]), ' +
        '[aria-haspopup]:not([aria-haspopup=false])';
      var CONTROL = 'a[href], button, summary, select, textarea, input, ' +
        ['button', 'link', 'checkbox', 'radio', 'switch', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'option', 'slider', 'spinbutton', 'treeitem']
          .map(function (r) { return '[role=' + r + ']'; }).join(', ');
      var NATIVE = 'a[href], button, input, select, textarea';

      // Inside a control the snapshot lists (a control wrapping other controls is skipped as a wrapper, so the nodes
      // inside it stand in for it): Gepetto's rule.
      function insideListedControl(el) {
        for (var a = flatParentElement(el); a; a = flatParentElement(a)) {
          if (!a.matches(CONTROL)) continue;
          if (a.matches(NATIVE) || !a.querySelector(INTERACTIVE)) return true;
        }
        return false;
      }
      function pointer(el) { return style(el).cursor === 'pointer'; }

      // Icon-like: no text of its own (or a glyph such as + × …) and an icon inside or itself.
      var ICON_CLASS = /(^|[\s_-])(icon|ico|glyph|symbol|svg|fa|bi|material-icons|material-symbols)([\s_-]|$)/i;
      function iconLike(el) {
        var t = norm(el.innerText);
        if (t.length > 2 || /[a-z0-9]{2}/i.test(t)) return false;
        if (el.matches('svg, img, i, [role=img]')) return true;
        var cls = typeof el.className === 'string' ? el.className : '';
        if (ICON_CLASS.test(cls)) return true;
        return !!el.querySelector('svg, img, i, [role=img], [class*=icon], [class*=Icon]');
      }

      // The pointer region an element is in: the outermost ancestor run with cursor pointer (Playwright's
      // click-target root), or null.
      function pointerRegion(el) {
        var region = null;
        for (var a = flatParentElement(el); a && a !== a.ownerDocument.body; a = flatParentElement(a)) {
          if (!pointer(a)) break;
          region = a;
        }
        return region;
      }

      // An icon's action word, from the icon itself only: an SVG <use> sprite id, data-icon / data-testid, or a class
      // with an icon prefix (icon-plus, fa-trash, bi-x, glyph-…, material-symbols text). Never bare class words of the
      // element (text-left, pull-right). Decorative words (chevron, caret, arrow, check) are not actions.
      var ACTION_WORDS = /\b(add|plus|new|create|close|cancel|dismiss|x|menu|hamburger|more|ellipsis|dots|kebab|meatballs|search|edit|pencil|delete|trash|remove|share|settings|gear|cog|filter|sort|heart|like|star|favorite|bookmark|cart|bag|bell|notification|download|upload|copy|refresh|reload|play|pause|info|help|camera|mic|send|attach|calendar|location|phone|mail|lock|eye|invite|user|profile|account|home|back|forward|next|prev|previous|expand|collapse)\b/;
      var DECOR_WORDS = /\b(chevron|caret|arrow|check|checkmark|tick|dot|bullet|external)\b/;
      function iconWord(el) {
        var bits = [];
        var nodes = [el].concat(Array.prototype.slice.call(el.querySelectorAll ? el.querySelectorAll('svg, use, i, img, [class*=icon], [class*=Icon], [data-icon]') : [], 0, 8));
        for (var i = 0; i < nodes.length; i++) {
          var n = nodes[i];
          if (n.matches('use')) bits.push(n.getAttribute('href') || n.getAttribute('xlink:href') || '');
          var d = n.getAttribute('data-icon') || n.getAttribute('data-testid') || (n.matches('img') ? (n.getAttribute('src') || '').split('/').pop() : '');
          if (d) bits.push(d);
          var c = n.getAttribute('class') || '';
          c.split(/\s+/).forEach(function (t) { if (/^(icon|ico|fa|bi|glyph|symbol|svg|i|lucide|tabler|feather|heroicon|octicon|mdi|ri|ti)[-_]/i.test(t) || /[-_]icon$|Icon$/.test(t)) bits.push(t); });
          if (n.matches('i, .material-icons, .material-symbols-outlined, .material-symbols-rounded') && norm(n.textContent).length < 24) bits.push(norm(n.textContent));
        }
        var s = bits.join(' ').replace(/([a-z])([A-Z])/g, '$1 $2').toLowerCase().replace(/[_#:.\/-]+/g, ' ');
        var m = s.match(ACTION_WORDS);
        if (m) return m[1] === 'x' ? 'close' : m[1];
        var dm = s.match(DECOR_WORDS);
        return dm ? 'decor:' + dm[1] : '';
      }

      // A distinct icon target inside a pointer region R (D2, after the review): no letters or digits of its own, 16–64
      // px on both sides with an aspect between 1:2 and 2:1, at most 40% of R (a heading with its "+" is small), R has text outside it, and some
      // sign that it is an action of its own: its own label, title, tooltip, role or tabindex, its own background or
      // border, or an action icon word. At most two per region, twelve per snapshot.
      function distinctIcon(el, region, budget) {
        if (budget.total >= 12) return false;
        var t = norm(el.innerText);
        if (/[\p{L}\p{N}]/u.test(t) || t.length > 2) return false;
        var r = el.getBoundingClientRect();
        if (r.width < 16 || r.height < 16 || r.width > 64 || r.height > 64) return false;
        if (r.width / r.height > 2 || r.height / r.width > 2) return false;
        var rr = region.getBoundingClientRect();
        if (r.width * r.height > 0.4 * rr.width * rr.height) return false;
        if (norm(region.innerText).length <= t.length) return false;
        if ((budget.perRegion.get(region) || 0) >= 2) return false;
        var own = el.hasAttribute('aria-label') || el.hasAttribute('title') || el.hasAttribute('role') || el.hasAttribute('tabindex') ||
          el.hasAttribute('data-tooltip') || el.hasAttribute('data-tip') || el.hasAttribute('data-original-title');
        if (!own) {
          var s = style(el), rs = style(region);
          var bg = s.backgroundColor, painted = bg && bg !== rs.backgroundColor && !/rgba\([^)]*,\s*0(\.0+)?\)$/.test(bg) && bg !== 'transparent';
          var border = parseFloat(s.borderTopWidth) > 0 && s.borderTopStyle !== 'none' && s.borderTopColor !== rs.borderTopColor;
          var word = iconWord(el);
          own = painted || border || (word && word.indexOf('decor:') !== 0);
        }
        if (!own) return false;
        // Counted against the caps only once the snapshot lists it (consider): an icon that turns out covered or
        // hidden must not use up the budget of the icons after it.
        budget.regionOf.set(el, region);
        return true;
      }

      // How an element would be listed: 'control', 'pointer' (introduces cursor:pointer) or 'icon' (a distinct icon
      // target inside a pointer region, D2); null when it is not a target of its own.
      function interactiveKind(el, chosenIcons, budget) {
        if (el.matches(INTERACTIVE)) return 'control';
        if (el.ownerSVGElement) return null;
        if (!pointer(el)) return null;
        var p = flatParentElement(el);
        var parentPointer = p && p !== p.ownerDocument.body && pointer(p);
        if (!parentPointer || p.querySelector(INTERACTIVE)) return insideListedControl(el) ? null : 'pointer';
        // The cursor is inherited: a target of its own only as a distinct icon (D2).
        if (!budget || insideListedControl(el) || !iconLike(el)) return null;
        var region = pointerRegion(el);
        if (!region || region.matches(NATIVE)) return null;
        for (var a = p; a && a !== region; a = flatParentElement(a)) { if (chosenIcons.has(a)) return null; }
        return distinctIcon(el, region, budget) ? 'icon' : null;
      }

      var TOGGLE_KINDS = /^(checkbox|radio|switch|menuitemcheckbox|menuitemradio)$/;
      function kind(el) {
        var tag = el.tagName.toLowerCase();
        if (tag === 'input') {
          var t = (el.type || 'text').toLowerCase();
          if (t === 'submit' || t === 'button' || t === 'image' || t === 'reset') return 'button';
          if (t === 'checkbox' || t === 'radio') return t;
          return 'input';
        }
        var role = (el.getAttribute('role') || '').toLowerCase();
        if (TOGGLE_KINDS.test(role)) return role;
        if (tag === 'textarea' || el.isContentEditable && el.matches('[contenteditable]')) return 'textarea';
        if (tag === 'select') return 'select';
        if (tag === 'a') {
          var h = (el.getAttribute('href') || '').trim().toLowerCase();
          if (h === '' || h === '#' || h.indexOf('javascript:') === 0) return 'button';
          return 'link';
        }
        if (tag === 'button' || role === 'button' || el.matches('[onclick]')) return 'button';
        if (role) return role;
        return 'clickable';
      }
      function isChecked(el) {
        if (el.matches('input') && typeof el.checked === 'boolean') return el.checked;
        return (el.getAttribute('aria-checked') || '').toLowerCase() === 'true';
      }
      function isSecretField(el) {
        if (el.matches('input') && (el.type || '').toLowerCase() === 'password') return true;
        var ac = (el.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/);
        for (var i = 0; i < ac.length; i++) { if (/^cc-/.test(ac[i]) || /^(one-time-code|new-password|current-password)$/.test(ac[i])) return true; }
        return /card|cvv|cvc|ssn|passcode|passw(or)?d|otp|pin\b/i.test((el.getAttribute('name') || '') + ' ' + (el.id || ''));
      }
      function submitControl(form) {
        if (!form || !form.elements) return null;
        for (var i = 0; i < form.elements.length; i++) {
          var c = form.elements[i];
          if (c.matches('button, input') && (c.type || '').toLowerCase() === 'submit') return c;
        }
        return form.querySelector('input[type=image]');
      }
      function hrefOf(el) { return typeof el.href === 'string' ? el.href : (el.getAttribute('href') || el.getAttribute('xlink:href') || ''); }

      // ---- Names (D4) ------------------------------------------------------------------------------------------------
      function byIds(el, attr) {
        var ids = (el.getAttribute(attr) || '').split(/\s+/).filter(Boolean);
        if (!ids.length) return '';
        var root = el.getRootNode ? el.getRootNode() : el.ownerDocument;
        if (!root || !root.getElementById) root = el.ownerDocument;
        return norm(ids.map(function (id) { var n = root.getElementById(id); return n ? (n.innerText || n.textContent || '') : ''; }).join(' '));
      }
      function labelFor(el) {
        var root = el.getRootNode ? el.getRootNode() : el.ownerDocument;
        if (!root || !root.querySelector) root = el.ownerDocument;
        if (el.id) { var l = root.querySelector('label[for="' + CSS.escape(el.id) + '"]'); if (l) return norm(l.textContent); }
        var p = el.closest('label');
        if (p) return norm(p.textContent);
        var td = el.closest('td');
        if (td && td.previousElementSibling) return norm(td.previousElementSibling.textContent);
        return '';
      }
      // A name the markup gives an icon: an SVG's title or label, an image's alt, a descendant's aria-label, a tooltip.
      function iconName(el) {
        var t = el.querySelector && el.querySelector('svg title, svg [aria-label], svg[aria-label]');
        if (t) { var s = t.matches('title') ? norm(t.textContent) : norm(t.getAttribute('aria-label')); if (s) return s; }
        if (el.matches('svg')) { var own = el.querySelector(':scope > title'); if (own && norm(own.textContent)) return norm(own.textContent); }
        var img = el.matches('img') ? el : el.querySelector && el.querySelector('img[alt]:not([alt=""]), img[title]');
        if (img && norm(img.alt || img.title)) return norm(img.alt || img.title);
        var al = el.querySelector && el.querySelector('[aria-label]:not([aria-label=""])');
        if (al && !al.matches(INTERACTIVE)) return norm(al.getAttribute('aria-label'));
        var tip = el.getAttribute('data-tooltip') || el.getAttribute('data-tip') || el.getAttribute('data-title') ||
          el.getAttribute('data-original-title') || el.getAttribute('data-tooltip-content');
        if (norm(tip)) return norm(tip);
        return byIds(el, 'aria-describedby');
      }
      function name(el) {
        var t = '';
        var ty = el.matches('input') ? (el.type || 'text').toLowerCase() : '';
        if (ty === 'submit' || ty === 'button' || ty === 'reset' || ty === 'image') {
          t = el.getAttribute('aria-label') || el.value || (ty === 'image' ? el.alt : '') || el.title ||
              (ty === 'submit' ? 'Submit' : ty === 'reset' ? 'Reset' : '') || labelFor(el) || el.name || '';
        } else if (el.matches('input, textarea, select')) {
          t = el.getAttribute('aria-label') || byIds(el, 'aria-labelledby') || el.placeholder || labelFor(el) || el.title || el.name || '';
        } else if (el.matches('img')) {
          t = el.alt || el.title || '';
        } else {
          t = byIds(el, 'aria-labelledby') || el.getAttribute('aria-label') || el.innerText || '';
          if (!norm(t)) {
            var root = el.getRootNode ? el.getRootNode() : null;
            var host = root && root.host;
            if (host) t = host.getAttribute('aria-label') || host.getAttribute('title') || '';
          }
          if (!norm(t)) t = el.title || iconName(el) || '';
        }
        return norm(t);
      }
      // The nearest short text in the element's row to the left, else just above it (top document coordinates).
      function nearText(el, box) {
        var tries = [[box.x - 10, box.y + box.h / 2], [box.x - 50, box.y + box.h / 2], [box.x - 120, box.y + box.h / 2],
                     [box.x + box.w / 2, box.y - 12], [box.x + box.w + 10, box.y + box.h / 2]];
        var words = ['next to', 'next to', 'next to', 'below', 'before'];
        for (var i = 0; i < tries.length; i++) {
          var x = tries[i][0], y = tries[i][1];
          if (x < 0 || y < 0 || x >= window.innerWidth || y >= window.innerHeight) continue;
          var h = deepHit(document, x, y);
          if (!h || h === el || flatContains(el, h) || flatContains(h, el)) continue;
          var t = norm(h.innerText || '');
          if (t && t.length <= 40) return words[i] + ' “' + t + '”';
        }
        return '';
      }

      // ---- Where it is (D1) -----------------------------------------------------------------------------------------
      function inter(a, b) {
        var l = Math.max(a.l, b.l), t = Math.max(a.t, b.t), r = Math.min(a.r, b.r), bo = Math.min(a.b, b.b);
        return { l: l, t: t, r: r, b: bo };
      }
      function empty(r) { return r.r - r.l < 1 || r.b - r.t < 1; }
      function scrolls(cs, el) {
        return (/(auto|scroll|overlay)/.test(cs.overflowY) && el.scrollHeight > el.clientHeight + 2) ||
               (/(auto|scroll|overlay)/.test(cs.overflowX) && el.scrollWidth > el.clientWidth + 2);
      }
      // The part of `el` a person can see, in its own document's viewport coordinates: its box clipped by the
      // viewport and by every ancestor that clips overflow (an absolutely positioned element escapes ancestors below
      // its containing block; a fixed one escapes all). `scroller`: the innermost scrolling ancestor that hides it.
      function visibleRect(el) {
        var rb = el.getBoundingClientRect();
        var w = win(el);
        var r = { l: rb.left, t: rb.top, r: rb.right, b: rb.bottom };
        var full = { l: rb.left, t: rb.top, r: rb.right, b: rb.bottom };
        var scroller = null, cs = style(el), escape = cs.position === 'absolute' ? 1 : cs.position === 'fixed' ? 2 : 0;
        for (var a = flatParentElement(el); a && escape < 2 && a !== el.ownerDocument.documentElement; a = flatParentElement(a)) {
          if (a.ownerDocument !== el.ownerDocument) break;
          var as = style(a);
          var positioned = as.position !== 'static' || as.transform !== 'none';
          // Overflow clips only on a box that has one: not on an inline or display:contents element (no box: its
          // rectangle is empty), and not on <body> when it hands its overflow to the viewport (the root's is visible).
          var clips = (as.overflowX !== 'visible' || as.overflowY !== 'visible') && as.display !== 'inline' && as.display !== 'contents' &&
            !(a === a.ownerDocument.body && style(a.ownerDocument.documentElement).overflowX === 'visible' && style(a.ownerDocument.documentElement).overflowY === 'visible');
          if (escape === 0 || positioned) {
            if (clips) {
              var ab = a.getBoundingClientRect();
              var box = { l: ab.left + a.clientLeft, t: ab.top + a.clientTop, r: ab.left + a.clientLeft + a.clientWidth, b: ab.top + a.clientTop + a.clientHeight };
              if (as.overflowX === 'visible') { box.l = -1e9; box.r = 1e9; }
              if (as.overflowY === 'visible') { box.t = -1e9; box.b = 1e9; }
              var before = empty(r);
              r = inter(r, box);
              if (!before && empty(r) && !scroller && scrolls(as, a)) scroller = a;
            }
            if (escape === 1 && positioned) escape = 0;
          }
          if (as.position === 'fixed') escape = 2;
          else if (as.position === 'absolute' && escape === 0) escape = 1;
        }
        // The viewport: the element's own window, and the top window's (a frame scrolled away shows nothing).
        var off = frameOffset(el);
        var view = inter({ l: 0, t: 0, r: w.innerWidth, b: w.innerHeight }, { l: -off.x, t: -off.y, r: window.innerWidth - off.x, b: window.innerHeight - off.y });
        var inView = !empty(inter(full, view));
        r = inter(r, view);
        return { rect: r, full: full, scroller: scroller, inViewport: inView };
      }
      function toTop(r, off) { return { x: r.l + off.x, y: r.t + off.y, w: Math.max(0, r.r - r.l), h: Math.max(0, r.b - r.t) }; }

      // Something painted between the hit and `el`'s ancestors: a background, an image, a video, a canvas, a frame,
      // text of its own.
      function paints(n) {
        if (n.matches('img, video, canvas, iframe, svg, input, textarea, select, button')) return true;
        var s = style(n);
        var bg = s.backgroundColor;
        if (bg && bg !== 'transparent' && !/rgba\([^)]*,\s*0(\.0+)?\)$/.test(bg)) return true;
        if (s.backgroundImage && s.backgroundImage !== 'none') return true;
        for (var c = n.firstChild; c; c = c.nextSibling) { if (c.nodeType === 3 && norm(c.nodeValue)) return true; }
        return false;
      }
      function boxIoU(a, b) {
        var l = Math.max(a.left, b.left), t = Math.max(a.top, b.top), r = Math.min(a.right, b.right), bo = Math.min(a.bottom, b.bottom);
        var inter = Math.max(0, r - l) * Math.max(0, bo - t);
        var u = a.width * a.height + b.width * b.height - inter;
        return u > 0 ? inter / u : 0;
      }
      // Whether `hit` (not inside `el`) takes a finger's tap away from `el`. Anything that receives hit tests does,
      // painted or not (a transparent click-outside catcher under an open menu, a shield over a form), with one
      // exception: a transparent layer about the control's own size (a stretched hit area, a tooltip trigger), which
      // a tap on the control would also land on. A layer over half the viewport always covers (review item 4).
      function takesTap(hit, el) {
        var top = hit;
        for (var n = hit; n && n.nodeType === 1 && !flatContains(n, el); n = flatParentElement(n)) top = n;
        var tb = top.getBoundingClientRect(), eb = el.getBoundingClientRect(), w = win(el);
        if (tb.width * tb.height >= 0.5 * w.innerWidth * w.innerHeight) return true;
        for (var m = hit; m && m.nodeType === 1 && !flatContains(m, el); m = flatParentElement(m)) { if (paints(m)) return true; }
        return boxIoU(tb, eb) < 0.5;
      }
      var PROBES = [[0.5, 0.5], [0.2, 0.2], [0.8, 0.2], [0.2, 0.8], [0.8, 0.8]];
      // Past the snapshot's time budget: one probe per element (the review's item 10).
      var onlyCentre = false;
      // 'top' with the point a finger reaches it at (`point`, the first probe that hits it, centre first), 'covered',
      // or why not: 'scroll' (a scrolling ancestor hides it), 'away' (out of the viewport), 'hidden' (clipped away by
      // a non-scrolling ancestor), 'nohit' (nothing answers a hit test there).
      function reach(el, vis) {
        if (empty(vis.rect)) return { where: vis.scroller ? 'scroll' : vis.inViewport ? 'hidden' : 'away' };
        var r = vis.rect, doc = el.ownerDocument, covered = false, any = false;
        // Each fragment of a wrapped inline element is a place a finger can land too.
        var rects = [r];
        if (el.getClientRects().length > 1) {
          var frs = el.getClientRects();
          for (var f = 0; f < frs.length && f < 4; f++) { var fr = inter({ l: frs[f].left, t: frs[f].top, r: frs[f].right, b: frs[f].bottom }, r); if (!empty(fr)) rects.push(fr); }
        }
        for (var q = 0; q < rects.length; q++) {
          if (q > 0 && onlyCentre) break;
          var rr = rects[q], pts = q === 0 && !onlyCentre ? PROBES : [[0.5, 0.5]];
          for (var i = 0; i < pts.length; i++) {
            var x = rr.l + (rr.r - rr.l) * pts[i][0], y = rr.t + (rr.b - rr.t) * pts[i][1];
            var hit = deepHit(doc, x, y);
            if (!hit) continue;
            any = true;
            var point = { x: x, y: y };
            if (hit === el || flatContains(el, hit)) return { where: 'top', point: point };
            if (el.labels) { for (var k = 0; k < el.labels.length; k++) { if (flatContains(el.labels[k], hit)) return { where: 'top', point: point }; } }
            // An ancestor there: the element lets the pointer through (pointer-events none); a tap still reaches it.
            if (flatContains(hit, el) && style(el).pointerEvents === 'none') return { where: 'top', point: point };
            if (flatContains(hit, el)) continue;
            if (takesTap(hit, el)) covered = true;
            else return { where: 'top', point: point };
          }
        }
        return { where: !any ? 'nohit' : covered ? 'covered' : 'nohit' };
      }

      // Opacity of the element and its first ancestors (a fading menu, a visually hidden input).
      function opacity(el) {
        var o = 1;
        for (var n = el, d = 0; n && n.nodeType === 1 && d < 6; n = flatParentElement(n), d++) o *= parseFloat(style(n).opacity || '1');
        return o;
      }
      // An invisible native control over a styled box (a custom checkbox, a file button): the finger hits it, and
      // what the person sees is its label or the box under it. Never a text field or a link (honeypots).
      function invisibleControlShown(el) {
        // A field whose own opacity is normal but an ancestor hides it until focus (MUI's date field shows its
        // MM/DD/YYYY sections only then), inside a group a visible label names: what the person taps is that field.
        if (el.matches('[contenteditable], [role=spinbutton], [role=textbox], [role=combobox]') && parseFloat(style(el).opacity || '1') >= 0.05) {
          for (var g = flatParentElement(el), d = 0; g && d < 5; g = flatParentElement(g), d++) {
            var lid = (g.getAttribute('aria-labelledby') || '').split(/\s+/)[0];
            var lab = lid ? ((g.getRootNode && g.getRootNode().getElementById) ? g.getRootNode().getElementById(lid) : null) : null;
            if (lab && opacity(lab) > 0.05 && lab.getBoundingClientRect().width >= 1) return true;
          }
          return false;
        }
        if (!el.matches('input[type=checkbox], input[type=radio], input[type=file], select')) return false;
        var b = el.getBoundingClientRect();
        var labels = el.labels || [];
        for (var i = 0; i < labels.length; i++) { var lb = labels[i].getBoundingClientRect(); if (lb.width >= 4 && lb.height >= 4 && opacity(labels[i]) > 0.05) return true; }
        var p = flatParentElement(el);
        if (p) { var pb = p.getBoundingClientRect(); if (opacity(p) > 0.05 && boxIoU(b, pb) >= 0.5) return true; }
        return false;
      }
      function visible(el) {
        var s = style(el);
        if (s.visibility === 'hidden' || s.visibility === 'collapse' || s.display === 'none') return false;
        var b = el.getBoundingClientRect();
        if (b.width < 1 || b.height < 1) return false;
        if (opacity(el) < 0.05) return invisibleControlShown(el);
        return true;
      }
      function disabled(el) {
        try { if (el.matches(':disabled')) return true; } catch (e) {}
        return el.getAttribute('aria-disabled') === 'true';
      }
      // A disabled control worth telling the model about (D3, capped): a field, or a button that moves a form on.
      var MOVES_ON = /\b(next|continue|submit|save|done|send|invite|create|add|confirm|apply|sign|log ?in|buy|pay|book|search|finish|ok|update|post|reply)\b/i;
      function worthListingDisabled(el) {
        if (el.matches('input, select, textarea, [role=textbox], [role=combobox]')) return true;
        if (el.closest('form') && el.matches('button, [type=submit]')) return true;
        return MOVES_ON.test(norm(el.innerText || el.value || el.getAttribute('aria-label') || ''));
      }
      function inDialog(el) {
        for (var n = el; n && n.nodeType === 1; n = flatParentElement(n)) {
          if (n.matches('[role=dialog], [role=alertdialog], [aria-modal=true], dialog[open]')) return true;
        }
        return false;
      }
      function pinned(el) {
        for (var n = el, d = 0; n && n.nodeType === 1 && d < 12; n = flatParentElement(n), d++) {
          var p = style(n).position;
          if (p === 'fixed' || p === 'sticky') return true;
        }
        return false;
      }

      // ---- Refs ------------------------------------------------------------------------------------------------------
      var refs = new Map(), docToken = 'o' + Date.now().toString(36) + Math.random().toString(36).slice(2, 5), nextRef = 1;
      NS.docToken = docToken;
      function refFor(el) {
        var existing = el.getAttribute('data-gep-ref');
        if (existing) {
          var w = refs.get(existing);
          if (w && w.deref && w.deref() === el) return existing;
          if (!w && baseElementForRef(existing) === el) return existing;
        }
        var ref = docToken + '-' + (nextRef++);
        el.setAttribute('data-gep-ref', ref);
        try { refs.set(ref, new WeakRef(el)); } catch (e) { refs.set(ref, { deref: function () { return el; } }); }
        return ref;
      }
      // A stable ref for any element (tap_at names what it hit by ref, and the next observation keeps it listed).
      NS.refFor = refFor;
      NS.elementForRef = function (ref) {
        var w = refs.get(String(ref));
        var el = w ? w.deref() : null;
        if (el && el.isConnected) return el;
        return baseElementForRef(ref);
      };

      // ---- Snapshot --------------------------------------------------------------------------------------------------
      // opts as Gepetto's: { viewportOnly, maxElements, textMax, includeText }. Elements carry Gepetto's fields plus
      // `disabled` and `hint`; the result adds `scrollAreas` (D5: scrolling panels on screen that hide controls) and
      // `notListed` (controls on screen left out by maxElements).
      var lastAreas = [];
      NS.snapshot = function (opts) {
        try {
          return snapshot(opts || {});
        } finally {
          // Even when a pass throws: the next snapshot, and reach() between snapshots, probe in full.
          onlyCentre = false;
          styleCache = null;
        }
      };
      function snapshot(opts) {
        var maxElements = opts.maxElements || 60;
        var viewportOnly = opts.viewportOnly !== false;
        styleCache = new Map();
        // Huge documents: the icon and hint passes are skipped (the frozen-page watchdog allows 10 s per call).
        var big = document.getElementsByTagName('*').length > 15000;
        var budget = big ? null : { total: 0, perRegion: new Map(), regionOf: new Map() };
        // A time budget (default 1.5 s): past it the rest of the page gets one probe per element and no icon or hint
        // passes, so a page where everything has cursor:pointer never reaches the watchdog (the review's item 10).
        var deadline = performance.now() + (opts.budgetMs || 1500), degraded = false;
        onlyCentre = false;
        function late() {
          if (!degraded && performance.now() > deadline) { degraded = true; onlyCentre = true; budget = null; }
          return degraded;
        }
        var found = [], seen = new Set(), chosenIcons = new Set(), areas = new Map(), wrappers = [], disabledCount = { n: 0 };
        function consider(el, how) {
          if (disabled(el)) {
            if (disabledCount.n >= 5 || !worthListingDisabled(el)) return;
          }
          var vis = visibleRect(el);
          if (!visible(el)) return;
          var rc = reach(el, vis);
          if (rc.where === 'scroll' && vis.scroller) {
            var a = areas.get(vis.scroller) || { below: 0, above: 0 };
            var sb = vis.scroller.getBoundingClientRect();
            if (vis.full.t >= sb.bottom - 1) a.below++; else a.above++;
            areas.set(vis.scroller, a);
          }
          var inView = rc.where === 'top';
          if (!inView && (viewportOnly || rc.where === 'covered' || rc.where === 'hidden' || rc.where === 'nohit')) return;
          if (disabled(el)) disabledCount.n++;
          if (how === 'icon') {
            chosenIcons.add(el);
            var region = budget && budget.regionOf.get(el);
            if (region) { budget.total++; budget.perRegion.set(region, (budget.perRegion.get(region) || 0) + 1); }
          }
          seen.add(el);
          var off = frameOffset(el);
          found.push({ el: el, inView: inView, box: inView ? toTop(vis.rect, off) : toTop(vis.full, off),
                       rank: inDialog(el) ? 0 : pinned(el) ? 1 : el.matches('input, select, textarea, [contenteditable]') ? 2 : 3 });
        }
        var roots = collectRoots(document);
        for (var ri = 0; ri < roots.length; ri++) {
          var list = roots[ri].querySelectorAll ? roots[ri].querySelectorAll('*') : [];
          for (var i = 0; i < list.length; i++) {
            var el = list[i];
            if ((i & 63) === 0) late();
            if (seen.has(el) || el.id === '__gep_overlay' || el.id === '__gep_overlay_doc' || el.id === '__relay_hover_css') continue;
            if (el === el.ownerDocument.body || el === el.ownerDocument.documentElement) continue;
            var how = interactiveKind(el, chosenIcons, budget);
            if (!how) continue;
            if (el.closest('#__gep_overlay, #__gep_overlay_doc')) continue;
            // Hidden from assistive tech AND out of the tab order: a duplicate of a control listed elsewhere (D3).
            if (el.getAttribute('aria-hidden') === 'true' && el.getAttribute('tabindex') === '-1') continue;
            if (el.closest('[inert]')) continue;
            // A container wrapping other controls: decided after them (review item 2).
            // Past the budget the descendant query is skipped too: such an element is listed as it is (a wrapper may then be
            // listed beside its controls).
            if (how !== 'icon' && !degraded && !el.matches(NATIVE) && el.querySelector(INTERACTIVE)) { wrappers.push(el); continue; }
            consider(el, how);
          }
        }
        // A wrapper is listed only when nothing inside it was (its controls hidden, disabled, opacity 0: the kit's
        // invisible input under a styled box), so the model still has the thing a finger taps. Not past the budget.
        if (wrappers.length && !late()) {
          var holds = new Set();
          for (var h = 0; h < found.length; h++) {
            for (var up = flatParentElement(found[h].el), d = 0; up && d < 40; up = flatParentElement(up), d++) holds.add(up);
          }
          for (var w = 0; w < wrappers.length; w++) { if (!holds.has(wrappers[w]) && !seen.has(wrappers[w])) consider(wrappers[w], 'control'); }
        }
        // Elements the agent was just told about by ref (tap_at's field, dropdown or nearest controls) stay listed in
        // this observation, so the index it reports names them (the review's item 1).
        var keep = opts.keep || [];
        for (var kk = 0; kk < keep.length; kk++) {
          var kel = NS.elementForRef(keep[kk]);
          if (!kel || !kel.isConnected) continue;
          var listedAt = -1;
          for (var fi = 0; fi < found.length; fi++) { if (found[fi].el === kel) { listedAt = fi; break; } }
          if (listedAt >= 0) { found[listedAt].kept = true; continue; }
          var kvis = visibleRect(kel), krc = reach(kel, kvis), kin = krc.where === 'top', koff = frameOffset(kel);
          found.push({ el: kel, inView: kin, box: kin ? toTop(kvis.rect, koff) : toTop(kvis.full, koff), rank: 3, kept: true });
          seen.add(kel);
        }
        // A control hidden from assistive tech that duplicates a listed one (same box) goes.
        var nonHidden = found.filter(function (f) { return f.el.getAttribute('aria-hidden') !== 'true'; });
        found = found.filter(function (f) {
          if (f.kept || f.el.getAttribute('aria-hidden') !== 'true') return true;
          var b = f.el.getBoundingClientRect();
          return !nonHidden.some(function (o) { return boxIoU(b, o.el.getBoundingClientRect()) >= 0.5; });
        });
        function reading(a, b) { return (a.inView === b.inView ? 0 : a.inView ? -1 : 1) || (a.box.y - b.box.y) || (a.box.x - b.box.x); }
        var truncated = false, notListed = 0;
        if (found.length > maxElements) {
          // Keep what matters when there is too much: a dialog's controls, pinned bars, fields, then reading order.
          found.sort(function (a, b) { return (a.kept === b.kept ? 0 : a.kept ? -1 : 1) || (a.inView === b.inView ? 0 : a.inView ? -1 : 1) || (a.rank - b.rank) || reading(a, b); });
          notListed = found.slice(maxElements).filter(function (f) { return f.inView; }).length;
          found = found.slice(0, maxElements);
          truncated = true;
        }
        found.sort(reading);
        var out = [];
        for (var k = 0; k < found.length; k++) {
          var e = found[k].el, kd = kind(e);
          var entry = { index: k, ref: refFor(e), kind: kd, tag: e.tagName.toLowerCase(), text: cut(name(e), 80),
                        box: found[k].box, inView: found[k].inView };
          if (disabled(e)) entry.disabled = true;
          if (kd === 'input' || kd === 'textarea' || kd === 'select') {
            var raw = typeof e.value === 'string' ? e.value : '';
            entry.inputType = (e.type || '').toLowerCase();
            entry.filled = raw.length > 0;
            if (isSecretField(e)) {
              entry.secret = true; entry.value = '';
              if (!e.matches('input, textarea, select')) entry.text = e.getAttribute('aria-label') || '';
            } else {
              entry.value = raw.slice(0, 60);
            }
            if (e.placeholder) entry.placeholder = e.placeholder.slice(0, 60);
            if (kd === 'select') {
              entry.options = Array.prototype.slice.call(e.options || [], 0, 12).map(function (o) { return (o.text || '').trim().slice(0, 40); });
            } else {
              var btn = submitControl(e.form || e.closest('form'));
              if (btn) entry.submitLabel = cut(name(btn), 60);
            }
          }
          if (TOGGLE_KINDS.test(kd)) entry.checked = isChecked(e);
          if (kd === 'link') entry.href = hrefOf(e).slice(0, 200);
          if ((k & 15) === 0) late();
          if (!big && !degraded && !entry.text && !entry.placeholder && kd !== 'input' && kd !== 'textarea' && kd !== 'select') {
            var word = iconWord(e).replace(/^decor:/, '');
            var hint = [word, entry.inView ? nearText(e, entry.box) : ''].filter(Boolean).join(', ');
            if (hint) entry.hint = cut(hint, 40);
          }
          out.push(entry);
        }
        // Scroll areas that hide controls, with the refs of the listed elements inside them (D5).
        lastAreas = [];
        areas.forEach(function (count, sc) {
          var r = sc.getBoundingClientRect();
          if (r.bottom <= 0 || r.top >= window.innerHeight || r.width < 40 || r.height < 40) return;
          var inside = [];
          for (var q = 0; q < out.length; q++) { if (found[q].inView && flatContains(sc, found[q].el)) inside.push(out[q].ref); }
          lastAreas.push({ label: areaLabel(sc), below: count.below, above: count.above, refs: inside });
        });
        var scrollH = Math.max(document.body ? document.body.scrollHeight : 0, document.documentElement.scrollHeight);
        var pageText = opts.includeText !== false ? NS.visibleText(opts.textMax || 1500, viewportOnly, deadline + 500) : '';
        styleCache = null;
        onlyCentre = false;
        return { url: location.href, title: document.title, elements: out, truncated: truncated, notListed: notListed, degraded: degraded,
                 scroll: { y: window.scrollY, viewport: window.innerHeight, total: scrollH },
                 text: pageText, readyState: document.readyState, mutations: NS.mutationCount(), scrollAreas: lastAreas };
      };

      // A scroll area's name: its label, a heading in it or just before it, else its first words.
      function areaLabel(el) {
        var n = el.getAttribute('aria-label') || byIds(el, 'aria-labelledby');
        if (!n) { var h = el.querySelector('h1, h2, h3, h4, h5, h6, legend, [role=heading]'); if (h) n = h.innerText; }
        if (!n) { var d = el.closest('[role=dialog], dialog, [aria-modal=true]'); if (d) n = d.getAttribute('aria-label') || byIds(d, 'aria-labelledby') || ((d.querySelector('h1, h2, h3, [role=heading]') || {}).innerText); }
        if (!n) n = el.innerText;
        return cut(n || '', 40) || '<' + el.tagName.toLowerCase() + '>';
      }

      // Gepetto's visible text (its function is private): text of elements in or near the viewport, in reading order.
      var TEXT_SKIP = 'script, style, noscript, template, head, #__gep_overlay, #__gep_overlay_doc';
      function walk(node, visit) {
        var kids = node.childNodes;
        for (var i = 0; i < kids.length; i++) {
          var c = kids[i];
          if (visit(c) === false || c.nodeType !== 1) continue;
          if (c.shadowRoot) walk(c.shadowRoot, visit);
          if (c.tagName === 'IFRAME' || c.tagName === 'FRAME') {
            var d = null; try { d = c.contentDocument; } catch (e) {}
            if (d) walk(d, visit);
          }
          walk(c, visit);
        }
      }
      // `until`: a performance.now() past which the walk stops (the snapshot's budget, plus a little).
      NS.visibleText = function (max, viewportOnly, until) {
        var out = [], total = 0, seen = 0;
        walk(document.body || document.documentElement, function (n) {
          if (total >= max) return false;
          if (until && (++seen & 255) === 0 && performance.now() > until) { total = max; return false; }
          if (n.nodeType === 1) return !n.matches(TEXT_SKIP) && !(n.matches('textarea') && isSecretField(n)) && style(n).display !== 'none';
          if (n.nodeType !== 3) return false;
          var t = n.nodeValue.replace(/\s+/g, ' ').trim();
          if (!t) return false;
          var p = n.parentElement || (n.parentNode && n.parentNode.host) || null;
          if (!p) return false;
          var s = style(p);
          if (s.visibility === 'hidden' || s.display === 'none') return false;
          // Invisible text never reaches the model (an injection channel, review item 9).
          if (opacity(p) < 0.05) return false;
          if (p.shadowRoot && !n.assignedSlot) return false;
          var r = p.getBoundingClientRect();
          if (r.width < 1 || r.height < 1) return false;
          if (viewportOnly) {
            var off = frameOffset(p);
            if (r.bottom + off.y < -40 || r.top + off.y > window.innerHeight + 40 || r.right + off.x < -40 || r.left + off.x > window.innerWidth + 40) return false;
          }
          out.push(t); total += t.length + 1;
          return false;
        });
        var s = out.join(' ');
        if (!s && document.body) s = norm(document.body.innerText || '');
        return s.length > max ? s.slice(0, max - 1) + '…' : s;
      };

      // The point a tap on `el` lands on (review item 5): the first probe that reaches it, centre first, in its own
      // document's coordinates; else the centre of what is visible of it; null when nothing of it is.
      NS.tapPoint = function (el) {
        styleCache = new Map();
        try {
          var v = visibleRect(el);
          if (empty(v.rect)) return null;
          var rc = reach(el, v);
          if (rc.point) return rc.point;
          return { x: (v.rect.l + v.rect.r) / 2, y: (v.rect.t + v.rect.b) / 2 };
        } finally { styleCache = null; }
      };
      // Brings `el` into view inside the scrolling panels that hide it (overflow auto or scroll only: an
      // overflow-hidden carousel is never moved, review item 6). True when a panel moved.
      NS.revealInContainers = function (el) {
        styleCache = new Map();
        try {
          var moved = false;
          for (var a = flatParentElement(el); a && a !== el.ownerDocument.documentElement && a !== el.ownerDocument.body; a = flatParentElement(a)) {
            if (a.ownerDocument !== el.ownerDocument) break;
            var as = style(a);
            var sy = /(auto|scroll|overlay)/.test(as.overflowY) && a.scrollHeight > a.clientHeight + 2;
            var sx = /(auto|scroll|overlay)/.test(as.overflowX) && a.scrollWidth > a.clientWidth + 2;
            if (!sx && !sy) continue;
            var ab = a.getBoundingClientRect(), eb = el.getBoundingClientRect();
            var top = ab.top + a.clientTop, left = ab.left + a.clientLeft;
            if (sy && (eb.top < top || eb.bottom > top + a.clientHeight)) { a.scrollTop += (eb.top + eb.height / 2) - (top + a.clientHeight / 2); moved = true; }
            if (sx && (eb.left < left || eb.right > left + a.clientWidth)) { a.scrollLeft += (eb.left + eb.width / 2) - (left + a.clientWidth / 2); moved = true; }
          }
          return moved;
        } finally { styleCache = null; }
      };

      // The element at a point of the viewport (top document coordinates), through open shadow roots and same-origin
      // frames: { el, x, y (in its document), frame: 'cross-origin' when a frame of another site is there }.
      NS.elementAt = function (x, y) {
        var doc = document, lx = x, ly = y, hit = null, crossOrigin = false;
        for (var d = 0; d < 8; d++) {
          hit = deepHit(doc, lx, ly);
          if (hit && (hit.tagName === 'IFRAME' || hit.tagName === 'FRAME')) {
            var cd = null; try { cd = hit.contentDocument; } catch (e) {}
            if (!cd) { crossOrigin = true; break; }
            var fr = hit.getBoundingClientRect();
            lx -= fr.left + hit.clientLeft; ly -= fr.top + hit.clientTop; doc = cd;
            continue;
          }
          break;
        }
        return hit ? { el: hit, x: lx, y: ly, crossOrigin: crossOrigin } : null;
      };
      // An element's icon action word (trash, send, plus…), '' for none or a decorative one.
      NS.iconWord = function (el) { var w = iconWord(el); return w.indexOf('decor:') === 0 ? '' : w; };
      NS.describeElement = function (el) {
        var n = name(el), k = kind(el);
        var s = '<' + el.tagName.toLowerCase() + (k !== el.tagName.toLowerCase() && k !== 'clickable' ? ' ' + k : '') + '>';
        if (n) s += ' “' + cut(n, 40) + '”';
        else { var w = iconWord(el); if (w) s += ' (icon: ' + w + ')'; }
        return s;
      };

      // The visual viewport (what the screen shows) in layout viewport CSS pixels: a page without a mobile viewport
      // is laid out wider than the screen and shown zoomed out, and a pinch moves and scales it. Screenshots show
      // exactly this rectangle; `toCss` turns a screenshot pixel (of an image `sw`×`sh`) into a client point.
      // Its origin is taken from pageLeft / pageTop (document coordinates) minus the scroll position, not from
      // offsetLeft / offsetTop: zoomed in on the simulator, WebKit reported offsetTop = scrollY while client
      // coordinates were already relative to the scrolled position (measured, calib-wide-zoomed).
      NS.viewport = function () {
        var v = window.visualViewport;
        if (!v) return { x: 0, y: 0, w: window.innerWidth, h: window.innerHeight };
        return { x: v.pageLeft - window.scrollX, y: v.pageTop - window.scrollY, w: v.width, h: v.height };
      };

      // A ring around the element at a screenshot point (Gepetto's highlight takes an index or a selector).
      // `m`: the screenshot's mapping (origin ox, oy; scales sx, sy, image pixels per CSS pixel), as tapAt takes it.
      NS.highlightAt = function (x, y, m, accent) {
        var p = { x: m.ox + x / (m.sx || 1), y: m.oy + y / (m.sy || 1) };
        var at = NS.elementAt(p.x, p.y);
        if (!at || !at.el) return false;
        var el = at.el, r = el.getBoundingClientRect(), off = frameOffset(el);
        var o = document.getElementById('__gep_overlay');
        if (!o) {
          o = document.createElement('div');
          o.id = '__gep_overlay';
          o.setAttribute('aria-hidden', 'true');
          o.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483646;';
          (document.body || document.documentElement).appendChild(o);
        }
        var olds = o.querySelectorAll('.__gep_ring'); for (var i = 0; i < olds.length; i++) olds[i].remove();
        var ring = document.createElement('div');
        ring.className = '__gep_ring';
        ring.style.cssText = 'position:absolute;left:' + (r.left + off.x - 4) + 'px;top:' + (r.top + off.y - 4) + 'px;width:' + (r.width + 8) + 'px;height:' + (r.height + 8) + 'px;' +
          'border:2px solid ' + (accent || '#111') + ';border-radius:8px;box-sizing:border-box;box-shadow:0 0 0 1px rgba(255,255,255,.9);';
        o.appendChild(ring);
        return true;
      };

      // Why an element is or is not listed (diagnostics: the eval, and a bot's `eval` in the isolated world).
      NS.explainElement = function (el) {
        styleCache = new Map();
        try {
          var how = interactiveKind(el, new Set(), { total: 0, perRegion: new Map() });
          var vis = visibleRect(el);
          var rc = reach(el, vis);
          return { how: how, visible: visible(el), opacity: opacity(el), disabled: disabled(el), inert: !!(el.closest && el.closest('[inert]')),
                   rect: vis.rect, full: vis.full, scroller: vis.scroller ? vis.scroller.tagName : null, inViewport: vis.inViewport, reach: rc.where,
                   wrapper: !!(how && how !== 'icon' && !el.matches(NATIVE) && el.querySelector(INTERACTIVE)) };
        } finally { styleCache = null; }
      };

      // For the eval harness (tools/relay-agent-driving-eval): what the last snapshot said about scroll areas.
      NS.evalExtras = function () { return { scrollAreas: lastAreas }; };
      NS.observe = 2;
    })();
    """#
}
