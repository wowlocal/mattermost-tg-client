// Taps, hover, rich text editors and sideways scrolling for Gepetto's page script (`Vendor/PageScript.swift`).
//
// The event sequences, the rich text editor strategy (synthetic beforeinput / input, a check, then execCommand) and
// the nearest-scroller search follow page-agent (https://github.com/alibaba/page-agent, MIT, see
// Vendor/LICENSE-page-agent): `clickElement`, `inputTextElement`, `scrollHorizontally` and `scrollIntoViewIfNeeded`
// in packages/page-controller/src/actions.ts at d8dd334487cb2de14206aa8ca939a1613cd612dc. The tap differs from
// page-agent's mouse click: on a phone it is the sequence iOS WebKit sends for a real finger, measured on the
// simulator (docs/relay-agent-browser.md, "Taps").
//
// It is evaluated after Gepetto's script, in the same content world, and replaces or adds functions of the
// `__gepetto` namespace. Gepetto's own helpers are private to its closure, so the ones needed here are written again.

import Foundation

enum PageScriptExtras {
    static let source: String = #"""
    (function () {
      var NS = window.__gepetto;
      if (!NS || NS.extras === true) { return; }
      var baseType = NS.type;
      var baseSnapshot = NS.snapshot;

      // Indexes mean what the agent was shown. Gepetto renumbers on every snapshot, and the native side also
      // observes the page for itself (before an action, for its receipt): those must not move the agent's
      // numbers. Only a snapshot taken with forAgent sets them; until then, in a new document, no index resolves,
      // so an index from another page is never taken for an element of this one. Gepetto's own functions resolve
      // through NS.elementForIndex, so they follow this too.
      var agentRefs = null;
      var agentContexts = null;
      NS.elementForIndex = function (index) {
        var ref = agentRefs ? agentRefs[index] : null;
        return ref ? NS.elementForRef(ref) : null;
      };

      // ---- Helpers (Gepetto's, written again: its own are private) ---------
      function flatParent(n) { return n.assignedSlot || n.parentNode || n.host || null; }
      function flatParentElement(n) {
        var p = flatParent(n);
        while (p && p.nodeType !== 1) p = flatParent(p);
        return p;
      }
      function flatContains(a, b) {
        for (var n = b; n; n = flatParent(n)) { if (n === a) return true; }
        return false;
      }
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
      function probePoint(el) {
        // The centre of what a person sees of it, clipped by scrolling panels too (docs/relay-agent-driving.md, D1).
        var seen = NS.tapPoint ? NS.tapPoint(el) : null;
        if (seen) return seen;
        var w = win(el), vw = w.innerWidth || 1, vh = w.innerHeight || 1;
        var rs = el.getClientRects();
        if (!rs.length) rs = [el.getBoundingClientRect()];
        for (var i = 0; i < rs.length; i++) {
          var r = rs[i];
          var l = Math.max(r.left, 0), t = Math.max(r.top, 0), rt = Math.min(r.right, vw), b = Math.min(r.bottom, vh);
          if (rt - l >= 1 && b - t >= 1) return { x: (l + rt) / 2, y: (t + b) / 2 };
        }
        var c = el.getBoundingClientRect();
        return { x: c.left + c.width / 2, y: c.top + c.height / 2 };
      }
      function resolve(target) {
        if (typeof target === 'number') return NS.elementForIndex(target);
        if (typeof target === 'string' && /^\d+$/.test(target)) return NS.elementForIndex(parseInt(target, 10));
        if (typeof target === 'string') return document.querySelector(target);
        return null;
      }
      function norm(s) { return String(s || '').replace(/ /g, ' ').replace(/\s+/g, ' ').trim(); }
      function label(el) {
        // Never a secret field's value (review item 11): a click result prints this.
        var value = el.matches && el.matches('input, textarea, select') && !isSecretField(el) ? el.value : '';
        return norm(el.getAttribute('aria-label') || el.innerText || value || el.getAttribute('placeholder') || el.title || '').slice(0, 60);
      }
      function isSecretField(el) {
        if (el.matches('input') && (el.type || '').toLowerCase() === 'password') return true;
        var ac = (el.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/);
        for (var i = 0; i < ac.length; i++) {
          if (/^cc-/.test(ac[i]) || /^(one-time-code|new-password|current-password)$/.test(ac[i])) return true;
        }
        return /card|cvv|cvc|ssn|passcode|passw(or)?d|otp|pin\b/i.test((el.getAttribute('name') || '') + ' ' + (el.id || ''));
      }

      // Associate a cart control with its nearest small product container. Ambiguous groups have no context.
      var CART_ACTION = /\badd\b.*\b(?:cart|basket)\b|в корзину/i;
      function cartContext(el) {
        var titleSelector = '[itemprop="name"],h2,h3,h4,[role="heading"]';
        for (var n = flatParentElement(el), depth = 0; n && n !== el.ownerDocument.body && depth < 5; n = flatParentElement(n), depth++) {
          var text = norm(n.innerText);
          if (!text || text === norm(el.innerText)) continue;
          if (text.length > 200 || n.querySelector('input,textarea,[contenteditable="true"]')) return null;
          var controls = n.querySelectorAll('button,a[href],[role="button"]');
          var count = 0;
          for (var i = 0; i < controls.length; i++) {
            if (CART_ACTION.test(label(controls[i])) && shown(controls[i]) && ++count > 1) return null;
          }
          if (!count) continue;
          var names = n.querySelectorAll(titleSelector);
          if (!names.length) names = n.querySelectorAll('a[href]');
          var titles = new Set();
          for (var j = 0; j < names.length; j++) {
            var title = norm(names[j].innerText);
            if (names[j] !== el && title && shown(names[j]) && !CART_ACTION.test(title)) titles.add(title);
          }
          if (titles.size > 1) return null;
          if (titles.size === 1) return { title: titles.values().next().value, text: text };
        }
        return null;
      }

      function contextStillMatches(index, el) {
        var expected = agentContexts && agentContexts[index];
        if (!expected) return true;
        var current = cartContext(el);
        return current && current.title === expected.title && current.text === expected.text;
      }

      // Into view only when it is not wholly there already (page-agent's scrollIntoViewIfNeeded): a tap on a
      // control in view does not move the page under the person. A control in a frame brings its frame along.
      function reveal(el) {
        // A scrolling panel that hides it first (docs/relay-agent-driving.md, D1), then the page.
        if (NS.revealInContainers) NS.revealInContainers(el);
        var w = win(el), r = el.getBoundingClientRect();
        if (r.top < 0 || r.left < 0 || r.bottom > w.innerHeight || r.right > w.innerWidth) {
          el.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
        }
        try { if (w.frameElement) reveal(w.frameElement); } catch (e) {}
      }
      NS.reveal = function (target) {
        var el = resolve(target);
        if (!el) return false;
        reveal(el);
        return true;
      };

      // ---- Pointer, mouse and touch events ----------------------------------
      // A device with a touch screen gets the events of a finger; anything else page-agent's mouse click.
      function touchScreen(w) { return (w.navigator.maxTouchPoints || 0) > 0 && typeof w.Touch === 'function' && typeof w.TouchEvent === 'function'; }
      var nextTouchId = 2;   // every touch is a new pointer; the mouse is pointer 1
      // What a mouse is over: the last tap's or hover's target. As on iOS, a tap leaves it there until the next.
      var hovered = null;

      function dispatch(el, Ctor, type, init) {
        try { return el.dispatchEvent(new Ctor(type, init)); } catch (e) { return true; }
      }
      // enter / leave do not bubble and cannot be cancelled; every element entered or left gets its own.
      function eventInit(el, type, p, extra) {
        var w = win(el), bubbles = !/enter$|leave$/.test(type);
        return Object.assign({ bubbles: bubbles, cancelable: bubbles, composed: bubbles, view: w,
                               clientX: p.x, clientY: p.y, screenX: p.x, screenY: p.y }, extra || {});
      }
      function firePointer(el, type, p, extra) {
        var w = win(el), down = type === 'pointerdown';
        return dispatch(el, w.PointerEvent || w.MouseEvent, type, eventInit(el, type, p, Object.assign({
          pointerId: p.id, pointerType: p.type, isPrimary: true,
          width: p.type === 'touch' ? 20 : 1, height: p.type === 'touch' ? 20 : 1, pressure: down ? 0.5 : 0,
          button: down || type === 'pointerup' ? 0 : -1, buttons: down ? 1 : 0 }, extra || {})));
      }
      function fireMouse(el, type, p, extra) {
        var w = win(el);
        return dispatch(el, w.MouseEvent, type, eventInit(el, type, p, Object.assign({
          button: 0, buttons: type === 'mousedown' ? 1 : 0, detail: /down|up|click/.test(type) ? 1 : 0 }, extra || {})));
      }
      function fireTouch(el, type, p) {
        var w = win(el);
        try {
          var t = new w.Touch({ identifier: p.id, target: el, clientX: p.x, clientY: p.y, screenX: p.x, screenY: p.y,
                                pageX: p.x + w.scrollX, pageY: p.y + w.scrollY, radiusX: 10, radiusY: 10, force: 1 });
          var live = type === 'touchstart' ? [t] : [];
          return el.dispatchEvent(new w.TouchEvent(type, { bubbles: true, cancelable: true, composed: true, view: w,
                                                           touches: live, targetTouches: live, changedTouches: [t] }));
        } catch (e) { return true; }
      }
      function ancestors(el) {
        var out = [];
        for (var n = el; n && n.nodeType === 1; n = flatParentElement(n)) out.push(n);
        return out;
      }
      // The pointer moves from `from` to `to` (either may be null): out and leave on what it left, then over and
      // enter on what it reached (outermost first), for each kind in turn ('pointer', 'mouse'), in UI Events order.
      function move(from, to, p, kinds) {
        if (from === to) return;
        var a = from && from.isConnected ? ancestors(from) : [], b = to ? ancestors(to) : [];
        var fire = { pointer: firePointer, mouse: fireMouse };
        var k, i;
        if (a.length) {
          for (k = 0; k < kinds.length; k++) {
            fire[kinds[k]](from, kinds[k] + 'out', p, { relatedTarget: to });
            for (i = 0; i < a.length; i++) { if (b.indexOf(a[i]) === -1) fire[kinds[k]](a[i], kinds[k] + 'leave', p, { relatedTarget: to }); }
          }
        }
        if (b.length) {
          for (k = 0; k < kinds.length; k++) {
            fire[kinds[k]](to, kinds[k] + 'over', p, { relatedTarget: from && from.isConnected ? from : null });
            for (i = b.length - 1; i >= 0; i--) { if (a.indexOf(b[i]) === -1) fire[kinds[k]](b[i], kinds[k] + 'enter', p, { relatedTarget: from && from.isConnected ? from : null }); }
          }
        }
      }
      // The deepest element at the point, when it is part of the target (a label's span, a button's icon), as for
      // a real tap; otherwise the target itself.
      function hitTarget(el, p) {
        var hit = deepHit(el.ownerDocument, p.x, p.y);
        return hit && (hit === el || flatContains(el, hit)) ? hit : el;
      }
      function focusTarget(el) {
        try { if (el.focus) el.focus({ preventScroll: true }); } catch (e) {}
      }
      // Activation (follow a link, submit, toggle a checkbox, open a <summary>) runs for any dispatched click.
      // iOS's own click is a PointerEvent of type mouse (measured).
      function fireClick(el, p) {
        var w = win(el);
        return dispatch(el, w.PointerEvent || w.MouseEvent, 'click', eventInit(el, 'click', p, {
          pointerId: 1, pointerType: 'mouse', isPrimary: true, button: 0, buttons: 0, detail: 1 }));
      }

      // A tap on `el`. Touch screen, as iOS WebKit sends a finger's tap: pointerover / pointerenter, pointerdown,
      // touchstart, pointerup, pointerout / pointerleave, touchend, then, unless the page cancelled the touch
      // (preventDefault on touchstart or touchend, which ends a real tap there too), the compatibility mouse
      // events mouseover / mouseenter, mousemove, mousedown, focus, mouseup and click. A cancelled pointerdown drops
      // mousedown / mouseup but keeps the click (Pointer Events). Elsewhere page-agent's mouse click: hover, then
      // pointerdown / mousedown, focus, pointerup / mouseup, click.
      function tap(el, at) {
        if (!at) reveal(el);
        var p = at || probePoint(el), t = at ? el : hitTarget(el, p), w = win(el);
        var mouse = { x: p.x, y: p.y, id: 1, type: 'mouse' };
        if (touchScreen(w)) {
          var finger = { x: p.x, y: p.y, id: nextTouchId++, type: 'touch' };
          move(null, t, finger, ['pointer']);
          var down = firePointer(t, 'pointerdown', finger);
          var started = fireTouch(t, 'touchstart', finger);
          firePointer(t, 'pointerup', finger);
          move(t, null, finger, ['pointer']);
          var ended = fireTouch(t, 'touchend', finger);
          if (!started || !ended) return { handled: 'touch' };
          move(hovered, t, mouse, ['mouse']);
          hovered = t;
          markHover(t);
          fireMouse(t, 'mousemove', mouse);
          if (!down || fireMouse(t, 'mousedown', mouse)) focusTarget(el);
          if (down) fireMouse(t, 'mouseup', mouse);
          fireClick(t, p);
          return { handled: 'click' };
        }
        move(hovered, t, mouse, ['pointer', 'mouse']);
        hovered = t;
        markHover(t);
        var pressed = firePointer(t, 'pointerdown', mouse);
        if (!pressed || fireMouse(t, 'mousedown', mouse)) focusTarget(el);
        firePointer(t, 'pointerup', mouse);
        if (pressed) fireMouse(t, 'mouseup', mouse);
        fireClick(t, p);
        return { handled: 'click' };
      }

      // ---- CSS :hover --------------------------------------------------------
      // Script cannot set :hover, and many menus and reveals open only with it (`nav li:hover > ul`, `.card:hover
      // .caption`). So every same-origin :hover rule is copied once into a style element of the document with
      // [data-relay-hover] in place of :hover, and the pointer marks the element it rests on and its ancestors
      // with that attribute: hover, and a tap too, which on iOS leaves :hover on the tapped element until the next
      // tap ("sticky hover"). Rules of cross-origin style sheets cannot be read and are not emulated. The elements
      // such a rule reveals something from (the part of the selector up to its :hover, when a combinator follows)
      // are listed in snapshots as kind "hoverable", since nothing else would give them an index.
      var HOVER_ATTR = 'data-relay-hover', HOVER_STYLE = '__relay_hover_css';
      function splitSelectors(text) {
        var out = [], depth = 0, start = 0, quote = null;
        for (var i = 0; i < text.length; i++) {
          var c = text[i];
          if (quote) { if (c === quote && text[i - 1] !== '\\') quote = null; continue; }
          if (c === '"' || c === "'") quote = c;
          else if (c === '(' || c === '[') depth++;
          else if (c === ')' || c === ']') depth--;
          else if (c === ',' && depth === 0) { out.push(text.slice(start, i).trim()); start = i + 1; }
        }
        out.push(text.slice(start).trim());
        return out.filter(function (s) { return s.length > 0; });
      }
      function eachStyleRule(rules, wrappers, fn) {
        for (var i = 0; i < rules.length; i++) {
          var r = rules[i];
          if (typeof r.selectorText === 'string' && r.style) fn(r, wrappers);
          else if (r.cssRules && typeof r.conditionText === 'string') {
            var at = (typeof CSSMediaRule !== 'undefined' && r instanceof CSSMediaRule) ? '@media ' : '@supports ';
            eachStyleRule(r.cssRules, wrappers.concat([at + r.conditionText]), fn);
          } else if (r.cssRules && typeof CSSLayerBlockRule !== 'undefined' && r instanceof CSSLayerBlockRule) {
            eachStyleRule(r.cssRules, wrappers, fn);
          }
        }
      }
      // The document's :hover rules: [{parts: [selectors with :hover], style, wrappers}], cached per style sheet set.
      var hoverCache = new WeakMap();
      function hoverRules(doc) {
        var sheets = doc.styleSheets, key = sheets.length;
        for (var k = 0; k < sheets.length; k++) { try { key += ':' + (sheets[k].cssRules ? sheets[k].cssRules.length : 0); } catch (e) { key += ':x'; } }
        var cached = hoverCache.get(doc);
        if (cached && cached.key === key) return cached.rules;
        var out = [];
        for (var s = 0; s < sheets.length; s++) {
          var sheet = sheets[s], rules;
          if (sheet.ownerNode && sheet.ownerNode.id === HOVER_STYLE) continue;
          try { rules = sheet.cssRules; } catch (e) { continue; }
          if (!rules) continue;
          eachStyleRule(rules, [], function (r, wrappers) {
            if (r.selectorText.indexOf(':hover') === -1) return;
            var parts = splitSelectors(r.selectorText).filter(function (p) { return p.indexOf(':hover') !== -1; });
            if (parts.length) out.push({ parts: parts, style: r.style.cssText, wrappers: wrappers });
          });
        }
        hoverCache.set(doc, { key: key, rules: out });
        return out;
      }
      // `.menu > li:hover > ul` → `.menu > li`: the element whose hover reveals something, or null when the rule
      // only restyles the hovered element itself.
      function hoverBase(part) {
        var at = part.lastIndexOf(':hover');
        var i = at + 6, depth = 0;
        for (; i < part.length; i++) {
          var c = part[i];
          if (c === '(' || c === '[') depth++;
          else if (c === ')' || c === ']') depth--;
          else if (depth === 0 && /[\s>+~]/.test(c)) break;
        }
        if (!/\S/.test(part.slice(i))) return null;
        var base = part.slice(0, i).replace(/:hover/g, '').trim();
        if (!base || /[>+~]$/.test(base)) base += '*';
        return base;
      }
      function installHoverStyle(doc) {
        var rules = hoverRules(doc);
        if (!rules.length) return false;
        var css = rules.map(function (r) {
          var rule = r.parts.map(function (p) { return p.replace(/:hover/g, '[' + HOVER_ATTR + ']'); }).join(', ') + ' { ' + r.style + ' }';
          for (var w = r.wrappers.length - 1; w >= 0; w--) rule = r.wrappers[w] + ' { ' + rule + ' }';
          return rule;
        }).join('\n');
        var style = doc.getElementById(HOVER_STYLE);
        if (!style) {
          style = doc.createElement('style');
          style.id = HOVER_STYLE;
          (doc.head || doc.documentElement).appendChild(style);
        }
        if (style.textContent !== css) style.textContent = css;
        return true;
      }
      var hoverMarked = [];
      function markHover(t) {
        for (var i = 0; i < hoverMarked.length; i++) { try { hoverMarked[i].removeAttribute(HOVER_ATTR); } catch (e) {} }
        hoverMarked = [];
        if (!t || !installHoverStyle(t.ownerDocument)) return;
        hoverMarked = ancestors(t);
        for (var j = 0; j < hoverMarked.length; j++) hoverMarked[j].setAttribute(HOVER_ATTR, '');
      }
      function hoverableName(el) {
        var img = el.querySelector ? el.querySelector('img[alt]') : null;
        return norm(el.getAttribute('aria-label') || el.title || (img && img.alt) || el.innerText || '').slice(0, 60) ||
          el.tagName.toLowerCase() + (el.classList && el.classList.length ? '.' + el.classList[0] : '');
      }
      function shown(el) {
        var r = el.getBoundingClientRect();
        if (r.width < 2 || r.height < 2) return false;
        var cs = win(el).getComputedStyle(el);
        return cs.visibility !== 'hidden' && cs.display !== 'none' && parseFloat(cs.opacity || '1') > 0.05;
      }
      // Elements a :hover rule reveals something from, on screen (or anywhere with viewportOnly false), that the
      // snapshot does not list already and that hold no listed element (hovering that one hovers them too).
      function hoverables(listed, viewportOnly, max) {
        var out = [], seen = new Set(listed);
        var rules = hoverRules(document), bases = [];
        for (var i = 0; i < rules.length; i++) {
          for (var j = 0; j < rules[i].parts.length; j++) {
            var b = hoverBase(rules[i].parts[j]);
            if (b && bases.indexOf(b) === -1) bases.push(b);
          }
        }
        for (var k = 0; k < bases.length && out.length < max; k++) {
          var found;
          try { found = document.querySelectorAll(bases[k]); } catch (e) { continue; }
          for (var m = 0; m < found.length && out.length < max; m++) {
            var el = found[m];
            if (seen.has(el) || el === document.documentElement || el === document.body) continue;
            seen.add(el);
            if (el.closest && el.closest('#__gep_overlay, #__gep_overlay_doc')) continue;
            var holds = false;
            for (var n = 0; n < listed.length && !holds; n++) holds = listed[n] && (listed[n] === el || flatContains(el, listed[n]) || flatContains(listed[n], el));
            if (holds || !shown(el)) continue;
            var r = el.getBoundingClientRect(), vw = window.innerWidth, vh = window.innerHeight;
            var inView = r.bottom > 0 && r.right > 0 && r.top < vh && r.left < vw;
            if (viewportOnly && !inView) continue;
            if (inView) {
              var p = probePoint(el), hit = deepHit(document, p.x, p.y);
              if (hit && hit !== el && !flatContains(el, hit)) continue;
            }
            out.push({ el: el, box: { x: r.left, y: r.top, w: r.width, h: r.height }, inView: inView });
          }
        }
        return out;
      }
      var hoverRefCount = 0;

      // Preserve the interruption check on the native side between preparation and the actual click.
      // A product list may reuse a live DOM node for a different product during that interval.
      function contextReachable(index, el) {
        if (!agentContexts || !agentContexts[index]) return true;
        try {
          if (!contextStillMatches(index, el)) return false;
          var point = NS.tapPoint(el);
          if (!point) return false;
          var off = relayOffset(el);
          var hit = NS.elementAt(point.x + off.x, point.y + off.y);
          return !!(hit && !hit.crossOrigin && flatContains(el, hit.el));
        } catch (e) { return false; }
      }
      NS.prepareTap = function (target, accent, line) {
        var el = resolve(target);
        if (!el) return { ok: false, error: 'no element for ' + target };
        reveal(el);
        if (!contextReachable(target, el)) return { ok: false, error: 'element context or visibility changed; read the page again' };
        NS.highlight(target, accent, line);
        return { ok: true };
      };

      NS.click = function (target) {
        var el = resolve(target);
        if (!el) return { ok: false, error: 'no element for ' + target };
        if (!contextReachable(target, el)) return { ok: false, error: 'element context or visibility changed; read the page again' };
        // A finger cannot use a disabled control, and a synthetic click would still run the page's listeners. Only a
        // real `disabled` (the browser ignores a person's tap on it too): aria-disabled is a page's own word, and some
        // pages handle a tap on it (explaining what is missing), so the tap goes through.
        if (reallyDisabled(el)) {
          return { ok: false, error: 'it is disabled (the page does not accept it yet: fill in what the form needs first)' };
        }
        var before = location.href, r;
        try { r = tap(el); } catch (e) { return { ok: false, error: String(e) }; }
        return { ok: true, text: label(el), urlBefore: before, handled: r.handled };
      };

      // A tap at a point of the latest screenshot (docs/relay-agent-driving.md, D6, with both reviews' changes). (x, y)
      // are pixels of that image, mapped onto the page with the mapping recorded when it was taken (the marks' own).
      // The deepest element there that the page script can see (open shadow roots, same-origin frames) gets the
      // finger's events at that point, as for a tap by index. A point on a bare spot within 12 px of a listed
      // element snaps to it (iOS snaps a finger the same way), never onto one that deletes, pays, sends or invites.
      // Refused, with nothing dispatched: a stale screenshot, a point in a frame of another site or in a closed
      // component (not_reachable), on a page-sized container with nothing tappable (nothing_there), on a <select> or a
      // file input (the tool for it is named), on a disabled control. The element tapped (a field, a listed control)
      // and a dropdown come back by ref: the native side keeps them listed in the next observation and reports the
      // index they have there, so client_browser_type with it types into that field with every typing guard.
      function agentElements() {
        var out = [];
        for (var i = 0; agentRefs && i < agentRefs.length; i++) { var e = NS.elementForRef(agentRefs[i]); out.push(e && e.isConnected ? e : null); }
        return out;
      }
      function distance(p, r) {
        var dx = Math.max(r.left - p.x, 0, p.x - r.right), dy = Math.max(r.top - p.y, 0, p.y - r.bottom);
        return Math.sqrt(dx * dx + dy * dy);
      }
      function topPoint(el, p) {
        var x = p.x, y = p.y, w = win(el);
        while (w && w !== window.top && w.frameElement) { var r = w.frameElement.getBoundingClientRect(); x += r.left + w.frameElement.clientLeft; y += r.top + w.frameElement.clientTop; w = w.parent; }
        return { x: x, y: y };
      }
      function topRect(el) {
        var r = el.getBoundingClientRect(), o = topPoint(el, { x: 0, y: 0 });
        return { left: r.left + o.x, top: r.top + o.y, right: r.right + o.x, bottom: r.bottom + o.y, width: r.width, height: r.height };
      }
      function reallyDisabled(el) {
        if (el.disabled === true) return true;
        // Inside a disabled control (the icon or label of a disabled button): a finger's tap goes nowhere either.
        if (el.closest && el.closest('button:disabled, input:disabled, select:disabled, textarea:disabled')) return true;
        var off = el.closest ? el.closest('fieldset[disabled]') : null;
        return !!off && el.matches('button, input, select, textarea') && !(off.querySelector('legend') && off.querySelector('legend').contains(el));
      }
      // What a finger can use. Landmark and container roles (main, dialog, region…) and tabindex=-1 roots are not
      // targets, and neither is a page-sized box with cursor:pointer, so a tap on a page's empty background is
      // nothing_there rather than a tap on its root (the review's item 7).
      var TAPPABLE = 'a[href], button, input:not([type=hidden]), select, textarea, summary, label, [contenteditable]:not([contenteditable=false]), [onclick], ' +
        '[tabindex]:not([tabindex^="-"]), [role=button], [role=link], [role=checkbox], [role=radio], [role=switch], [role=tab], [role=menuitem], ' +
        '[role=menuitemcheckbox], [role=menuitemradio], [role=option], [role=combobox], [role=textbox], [role=searchbox], [role=slider], ' +
        '[role=spinbutton], [role=treeitem], [role=gridcell]';
      function pageSized(n) {
        var b = n.getBoundingClientRect(), w = win(n);
        return b.width * b.height >= 0.5 * (w.innerWidth || 1) * (w.innerHeight || 1);
      }
      function tappable(el) {
        for (var n = el, d = 0; n && n.nodeType === 1 && d < 8; n = flatParentElement(n), d++) {
          if (n === n.ownerDocument.body || n === n.ownerDocument.documentElement) break;
          if (n.matches(TAPPABLE)) return true;
          if (!pageSized(n) && win(n).getComputedStyle(n).cursor === 'pointer') return true;
        }
        return false;
      }
      // Something drawn at the point (an image, an icon, text, a filled or bordered box smaller than the page): a
      // point there is meant for that, so it is tapped as it is and never moved onto a control nearby.
      // A page-sized canvas, image or video is drawn too (a map, a game): a point on it is tapped, never nothing_there.
      function painted(el) {
        for (var n = el, d = 0; n && n.nodeType === 1 && d < 4; n = flatParentElement(n), d++) {
          if (n.matches('img, svg, canvas, video, picture')) return true;
          if (pageSized(n)) return false;
          if (n.matches('iframe, input, textarea, select, button')) return true;
          var cs = win(n).getComputedStyle(n);
          if (cs.backgroundImage && cs.backgroundImage !== 'none') return true;
          if (cs.backgroundColor && cs.backgroundColor !== 'transparent' && !/rgba\([^)]*,\s*0(\.0+)?\)$/.test(cs.backgroundColor)) return true;
          if (parseFloat(cs.borderTopWidth) > 0 && cs.borderTopStyle !== 'none') return true;
          for (var c = n.firstChild; c; c = c.nextSibling) { if (c.nodeType === 3 && /\S/.test(c.nodeValue)) return true; }
        }
        return false;
      }
      // A point is never moved onto a control that deletes, pays, sends or invites (the hand-over brakes' words), read
      // from its label, its icon (trash, send…) and its title, in English and Russian (stems: \b does not work there).
      var BRAKE = /(^|\b)(delete|remove|erase|discard|destroy|trash|unsubscribe|cancel (my )?(account|subscription|order)|pay|purchase|buy|checkout|place order|order now|send|submit|post|publish|invite|transfer|confirm|sign out|log ?out)(\b|$)/i;
      var BRAKE_RU = /(удал|оплат|купи|покуп|отправ|пригла|подтверд|выйти|выход|перевод|перевест)/i;
      function brake(el) {
        var own = label(el);
        if (/^\s*[×✕✖x]\s*$/i.test(own)) return true;
        var text = [own, NS.iconWord ? NS.iconWord(el) : '', el.getAttribute('title') || '', el.getAttribute('aria-label') || '',
                    el.getAttribute('data-tooltip') || ''].join(' ');
        return BRAKE.test(text) || BRAKE_RU.test(text);
      }
      function indexOf(el, list) {
        for (var n = el; n; n = flatParentElement(n)) { var i = list.indexOf(n); if (i >= 0) return i; }
        return -1;
      }
      // The element's stable ref: the native side keeps it listed in the observation after the tap and reports the
      // index it has there (the agent's list is replaced by that observation, so an index given now would be stale).
      function giveRef(el) {
        if (NS.refFor) return NS.refFor(el);
        var ref = el.getAttribute('data-gep-ref');
        if (!ref || NS.elementForRef(ref) !== el) {
          ref = 'f' + Date.now().toString(36) + '-' + (focusRefCount++);
          el.setAttribute('data-gep-ref', ref);
          focusRefs.set(ref, el);
        }
        return ref;
      }
      // The agent's actions and the person's input: a screenshot is stale once either acted after it.
      var actionCount = 0;
      NS.noteAction = function () { actionCount++; return actionCount; };
      ['pointerdown', 'keydown', 'wheel'].forEach(function (t) {
        document.addEventListener(t, function (e) { if (e.isTrusted) actionCount++; }, { capture: true, passive: true });
      });
      // An image point -> CSS client coordinates, through the mapping recorded when the screenshot was taken
      // (`m`: origin ox, oy and scales sx, sy, image pixels per CSS pixel), the inverse of the marks' mapping.
      function fromShot(x, y, m) {
        return { x: m.ox + x / (m.sx || 1), y: m.oy + y / (m.sy || 1) };
      }
      function sameView(a, b) {
        function near(p, q) { return Math.abs((p || 0) - (q || 0)) <= 2; }
        return a.url === b.url && a.token === b.token && a.actions === b.actions && near(a.sx, b.sx) && near(a.sy, b.sy) &&
          near(a.vx, b.vx) && near(a.vy, b.vy) && near(a.vw, b.vw) && near(a.vh, b.vh);
      }
      // `shot`: { w, h, ox, oy, sx, sy, state }, what the screenshot was taken in. The staleness check runs here, in the
      // same call as the tap, so nothing can move the page between the check and the tap (the review's item 9).
      NS.tapAt = function (x, y, shot) {
        x = Number(x); y = Number(y);
        if (!shot || !shot.state) return { ok: false, code: 'no_screenshot', error: 'no screenshot to take the point from' };
        if (!sameView(shot.state, NS.viewState())) {
          return { ok: false, code: 'stale_screenshot', error: 'the page moved or changed since the screenshot (scroll, navigation, zoom, or something acted on it)' };
        }
        if (!(x >= 0 && y >= 0 && x < shot.w && y < shot.h)) {
          return { ok: false, code: 'bad_args', error: 'the point (' + x + ', ' + y + ') is outside the screenshot (' + shot.w + '×' + shot.h + ' px)' };
        }
        var c = fromShot(x, y, shot);
        var at = NS.elementAt ? NS.elementAt(c.x, c.y) : null;
        if (!at || !at.el) return { ok: false, code: 'nothing_there', error: 'nothing at (' + x + ', ' + y + ')' };
        if (at.crossOrigin) {
          return { ok: false, code: 'not_reachable', what: '<iframe>', error: 'the point is inside a frame from another site; taps cannot reach into it' };
        }
        var el = at.el, listed = agentElements(), point = { x: at.x, y: at.y }, snapped = 0;
        var tag = el.tagName.toLowerCase();
        if (tag.indexOf('-') > 0 && !el.shadowRoot && el.childElementCount === 0 && window.customElements && customElements.get(tag)) {
          return { ok: false, code: 'not_reachable', what: '<' + tag + '>', error: 'a component the page script cannot look into (a closed shadow root); taps do not reach its inside' };
        }
        var index = indexOf(el, listed);
        if (index < 0 && !tappable(el)) {
          var tp = { x: c.x, y: c.y };
          // Snap to the nearest listed element within 12 px (top document coordinates): only from a bare spot (never
          // from something drawn there) and never onto a control that deletes, pays, sends or invites.
          var best = -1, bestD = 13;
          if (!painted(el)) {
            for (var i = 0; i < listed.length; i++) {
              if (!listed[i]) continue;
              var dd = distance(tp, topRect(listed[i]));
              if (dd < bestD && !brake(listed[i])) { best = i; bestD = dd; }
            }
          }
          if (best >= 0) {
            el = listed[best]; index = best; snapped = Math.round(bestD);
            point = (NS.tapPoint && NS.tapPoint(el)) || null;
          } else if (!painted(el) && (pageSized(el) || el === el.ownerDocument.body || el === el.ownerDocument.documentElement)) {
            var near = listed.map(function (e, k) { return e ? { e: e, d: distance(tp, topRect(e)) } : null; }).filter(Boolean)
              .sort(function (p, q) { return p.d - q.d; }).slice(0, 3).map(function (n) { return giveRef(n.e); });
            return { ok: false, code: 'nothing_there', what: NS.describeElement ? NS.describeElement(el) : tag, nearRefs: near,
                     error: 'nothing tappable at (' + x + ', ' + y + '): only the page\'s background' };
          }
        }
        if (el.matches('select')) {
          return { ok: false, code: 'use_select', ref: giveRef(el), error: 'a dropdown (<select>): choose with client_browser_select' };
        }
        if (el.matches('input[type=file]') || (el.closest && el.closest('label') && el.closest('label').control && el.closest('label').control.type === 'file')) {
          return { ok: false, code: 'file_input_blocked', error: 'it opens a file picker on the person\'s phone: hand the page over saying which file to choose' };
        }
        if (reallyDisabled(el)) {
          return { ok: false, code: 'disabled', what: NS.describeElement ? NS.describeElement(el) : tag, error: 'it is disabled (the page does not accept it yet)' };
        }
        var before = location.href;
        var field = editable(el) || !!el.isContentEditable;
        if (field && editable(el)) keyboardOff(el);
        actionCount++;
        // The finger lands on what is at the point (events reach the listed control by bubbling); the result names the
        // listed control the point is in, or the field's editing host.
        try { tap(el, point); } catch (e) { return { ok: false, error: String(e) }; }
        var shown = index >= 0 && listed[index] ? listed[index] : (field && !editable(el) && el.closest ? (el.closest('[contenteditable]:not([contenteditable=false])') || el) : el);
        var ref = field || index >= 0 ? giveRef(shown) : null;
        return { ok: true, what: NS.describeElement ? NS.describeElement(shown) : tag, ref: ref, snapped: snapped, field: field,
                 urlBefore: before, note: el.matches('canvas') ? 'a canvas: the page reads the tap\'s position' : '' };
      };
      var focusRefs = new Map(), focusRefCount = 0;
      var baseForRef = NS.elementForRef;
      NS.elementForRef = function (ref) {
        var el = focusRefs.get(String(ref));
        if (el && el.isConnected) return el;
        return baseForRef(ref);
      };
      // The page's state a screenshot was taken in: a tap_at on a page that moved since is refused (review item 14).
      NS.viewState = function () {
        var v = NS.viewport ? NS.viewport() : { x: 0, y: 0, w: window.innerWidth, h: window.innerHeight };
        return { url: location.href, token: NS.docToken || '', sx: window.scrollX, sy: window.scrollY, vx: v.x, vy: v.y, vw: v.w, vh: v.h,
                 actions: actionCount };
      };

      // The pointer rests on `el` without pressing: menus that open on mouseenter / pointerenter. Always a mouse
      // (pointerType mouse): a finger has no hover, so pages only open such menus for a mouse. CSS :hover cannot
      // be set from script; only a real pointer does that.
      NS.hover = function (target) {
        var el = resolve(target);
        if (!el) return { ok: false, error: 'no element for ' + target };
        try {
          reveal(el);
          var p = probePoint(el), t = hitTarget(el, p), mouse = { x: p.x, y: p.y, id: 1, type: 'mouse' };
          move(hovered, t, mouse, ['pointer', 'mouse']);
          hovered = t;
          markHover(t);
          firePointer(t, 'pointermove', mouse);
          fireMouse(t, 'mousemove', mouse);
        } catch (e) { return { ok: false, error: String(e) }; }
        return { ok: true, text: label(el) };
      };

      // A synthetic key event moves no slider: on a focused <input type=range> the arrow keys, Home and End do
      // what the browser does for a real key (unless the page cancels the keydown), then input and change.
      var basePressKey = NS.pressKey;
      var RANGE_KEYS = { ArrowRight: 1, ArrowUp: 1, ArrowLeft: -1, ArrowDown: -1, Home: 'min', End: 'max' };
      NS.pressKey = function (key) {
        var el = document.activeElement;
        for (var d = 0; el && el.shadowRoot && el.shadowRoot.activeElement && d < 16; d++) el = el.shadowRoot.activeElement;
        if (!el || !el.matches || !el.matches('input[type=range]') || !(key in RANGE_KEYS) || el.disabled) return basePressKey(key);
        var codes = { ArrowRight: 39, ArrowUp: 38, ArrowLeft: 37, ArrowDown: 40, Home: 36, End: 35 };
        var opts = { bubbles: true, cancelable: true, key: key, code: key, keyCode: codes[key], which: codes[key] };
        var before = el.value;
        if (el.dispatchEvent(new KeyboardEvent('keydown', opts))) {
          var how = RANGE_KEYS[key];
          if (how === 'min') el.value = el.min || '0';
          else if (how === 'max') el.value = el.max || '100';
          else { try { how > 0 ? el.stepUp() : el.stepDown(); } catch (e) {} }
          if (el.value !== before) {
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          }
        }
        el.dispatchEvent(new KeyboardEvent('keyup', opts));
        return { ok: true, target: 'input', value: el.value };
      };

      // ---- Rich text editors -----------------------------------------------
      // The element that takes the text: the editing host (the outermost contenteditable) of `el` or of the first
      // editable element inside it.
      function editingHost(el) {
        if (!el.isContentEditable) {
          var inner = el.querySelector ? el.querySelector('[contenteditable]:not([contenteditable="false"])') : null;
          if (!inner || !inner.isContentEditable) return null;
          el = inner;
        }
        for (var p = flatParentElement(el); p && p.isContentEditable; p = flatParentElement(p)) el = p;
        return el;
      }
      function selectContents(el) {
        var doc = el.ownerDocument, sel = win(el).getSelection(), range = doc.createRange();
        range.selectNodeContents(el);
        sel.removeAllRanges();
        sel.addRange(range);
      }
      // The agent types without a keyboard: inputmode="none" keeps the on-screen keyboard down while the field has
      // focus, and the page's own inputmode comes back when it loses focus (as Gepetto's type does).
      function keyboardOff(el) {
        if (el.__gepInputMode === undefined) {
          el.__gepInputMode = el.hasAttribute('inputmode') ? el.getAttribute('inputmode') : null;
          el.addEventListener('blur', function restore() {
            el.removeEventListener('blur', restore);
            if (el.__gepInputMode === null) el.removeAttribute('inputmode');
            else el.setAttribute('inputmode', el.__gepInputMode);
            el.__gepInputMode = undefined;
          });
        }
        el.setAttribute('inputmode', 'none');
      }
      function inputEvent(type, inputType, data) {
        return new InputEvent(type, { bubbles: true, cancelable: type === 'beforeinput', composed: true, inputType: inputType, data: data });
      }

      // Inputs, textareas and selects keep Gepetto's typing. Anything else is tapped first (an editor may set
      // itself up on a tap), then its editing host gets the text: beforeinput / input for deleteContent and
      // insertText, the DOM written only where the page did not cancel them. The native side waits for the editor
      // to take that in, then calls typeRichFinish.
      NS.type = function (target, value, submit) {
        var el = resolve(target);
        if (!el) return { ok: false, error: 'no element for ' + target };
        if (el.matches('input, textarea, select')) return baseType(target, value, submit);
        tap(el);
        var host = editingHost(el);
        if (!host) return { ok: false, error: 'not a text field; type into a field, or tap this first' };
        keyboardOff(host);
        focusTarget(host);
        selectContents(host);
        var text = String(value);
        if (host.dispatchEvent(inputEvent('beforeinput', 'deleteContent', null))) {
          host.innerText = '';
          host.dispatchEvent(inputEvent('input', 'deleteContent', null));
        }
        if (host.dispatchEvent(inputEvent('beforeinput', 'insertText', text))) {
          host.innerText = text;
          host.dispatchEvent(inputEvent('input', 'insertText', text));
        }
        return { ok: true, rich: true, label: label(host) };
      };

      // Checks that the text landed; if not, selects the editor's contents and types with the browser's editing
      // commands (execCommand delete + insertText, which editors handle like typing). Then change, Enter when
      // asked, and blur.
      NS.typeRichFinish = function (target, value, submit) {
        var el = resolve(target);
        var host = el && editingHost(el);
        if (!host) return { ok: false, error: 'the field is gone' };
        var method = 'events';
        if (norm(host.innerText) !== norm(value)) {
          method = 'execCommand';
          focusTarget(host);
          selectContents(host);
          host.ownerDocument.execCommand('delete', false);
          host.ownerDocument.execCommand('insertText', false, String(value));
        }
        var landed = norm(host.innerText) === norm(value);
        host.dispatchEvent(new Event('change', { bubbles: true }));
        if (submit) {
          var k = { bubbles: true, cancelable: true, key: 'Enter', code: 'Enter', keyCode: 13, which: 13 };
          host.dispatchEvent(new KeyboardEvent('keydown', k));
          host.dispatchEvent(new KeyboardEvent('keypress', k));
          host.dispatchEvent(new KeyboardEvent('keyup', k));
        }
        if (host.blur) host.blur();
        return { ok: true, method: method, landed: landed, shown: isSecretField(host) ? '' : norm(host.innerText).slice(0, 80) };
      };

      // Whether a rich editor still shows `value` (an editor may put its own model back a moment later).
      NS.richShows = function (target, value) {
        var el = resolve(target);
        var host = el && editingHost(el);
        if (!host) return { ok: false };
        var shown = norm(host.innerText);
        return { ok: true, matches: shown === norm(value), shown: isSecretField(host) ? '' : shown.slice(0, 80) };
      };

      // Gepetto lists a contenteditable element as a textarea but reads its value from .value, which it lacks:
      // report the text it holds as its value instead (never a secret's), and its label without that text.
      NS.snapshot = function (opts) {
        if (opts && opts.clearHighlight) NS.clearHighlight();
        var snap = baseSnapshot(opts);
        // Elements that reveal something only on CSS :hover get an index too (kind "hoverable"), in reading order.
        // Not past the snapshot's time budget (snap.degraded).
        try {
          if (snap.degraded) throw 0;
          var listedEls = snap.elements.map(function (e) { return NS.elementForRef(e.ref); });
          var room = Math.max(0, ((opts && opts.maxElements) || 60) + 15 - snap.elements.length);
          var extra = room ? hoverables(listedEls, !opts || opts.viewportOnly !== false, Math.min(room, 15)) : [];
          if (extra.length) {
            for (var h = 0; h < extra.length; h++) {
              var hel = extra[h].el, href = hel.getAttribute('data-gep-ref');
              if (!href) { href = 'hv' + Date.now().toString(36) + '-' + (hoverRefCount++); hel.setAttribute('data-gep-ref', href); }
              snap.elements.push({ index: -1, ref: href, kind: 'hoverable', tag: hel.tagName.toLowerCase(), text: hoverableName(hel),
                                   box: extra[h].box, inView: extra[h].inView });
            }
            snap.elements.sort(function (a, b) { return (a.box.y - b.box.y) || (a.box.x - b.box.x); });
            for (var q = 0; q < snap.elements.length; q++) snap.elements[q].index = q;
          }
        } catch (e) {}
        if (opts && opts.forAgent) {
          agentRefs = snap.elements.map(function (e) { return e.ref; });
          agentContexts = null;
        }
        for (var i = 0; i < snap.elements.length; i++) {
          var entry = snap.elements[i];
          if (opts && opts.structured && (entry.kind === 'button' || entry.kind === 'link') && CART_ACTION.test(entry.text)) {
            var control = NS.elementForRef(entry.ref);
            var context = null;
            try { context = control && cartContext(control); } catch (e) {}
            if (context) {
              entry.context = context;
              if (opts.forAgent) {
                if (!agentContexts) agentContexts = [];
                agentContexts[entry.index] = context;
              }
            }
          }
          if (entry.kind !== 'textarea' || entry.tag === 'textarea') continue;
          var el = NS.elementForRef(entry.ref);
          if (!el || !el.isContentEditable) continue;
          var t = norm(el.innerText);
          entry.filled = t.length > 0;
          if (isSecretField(el)) { entry.secret = true; entry.value = ''; } else { entry.value = t.slice(0, 60); }
          if (!el.getAttribute('aria-label')) entry.text = '';
          var hint = el.getAttribute('data-placeholder') || el.getAttribute('placeholder') || el.getAttribute('aria-placeholder');
          if (hint) entry.placeholder = hint.slice(0, 60);
        }
        if (opts && opts.structured) {
          try { snap.blockers = NS.blockers(); } catch (e) {}
          try { snap.sideways = NS.sideways(snap.elements.length); } catch (e) {}
        }
        // The page's mark with this very walk (docs/relay-browser-speed.md): the next action compares the page with it.
        try { snap.mark = NS.pageMark(); } catch (e) {}
        return snap;
      };

      // ---- Scrolling ------------------------------------------------------
      var OVERFLOWS = /(auto|scroll|overlay)/;
      // Can `el` scroll along `axis` ('x' or 'y'), and, with a direction (+1 / -1), still move that way?
      function canScroll(el, axis, dir) {
        var cs = win(el).getComputedStyle(el);
        if (!OVERFLOWS.test(axis === 'x' ? cs.overflowX : cs.overflowY)) return false;
        var size = axis === 'x' ? el.scrollWidth - el.clientWidth : el.scrollHeight - el.clientHeight;
        if (size <= 2) return false;
        if (!dir) return true;
        var pos = axis === 'x' ? Math.abs(el.scrollLeft) : el.scrollTop;   // RTL scrollLeft runs negative
        return dir > 0 ? pos < size - 2 : pos > 1;
      }
      function edges(el, axis) {
        var size = axis === 'x' ? el.scrollWidth - el.clientWidth : el.scrollHeight - el.clientHeight;
        var pos = axis === 'x' ? Math.abs(el.scrollLeft) : el.scrollTop;
        return { atStart: pos <= 1, atEnd: pos >= size - 2, hiddenBefore: Math.round(pos), hiddenAfter: Math.round(Math.max(0, size - pos)) };
      }
      function pageEdges(axis) {
        var se = document.scrollingElement || document.documentElement;
        var size = axis === 'x' ? se.scrollWidth - window.innerWidth : se.scrollHeight - window.innerHeight;
        var pos = axis === 'x' ? window.scrollX : window.scrollY;
        return { atStart: pos <= 1, atEnd: pos >= size - 2, size: size };
      }
      function describe(el) {
        var name = el.getAttribute('aria-label') || '';
        var by = el.getAttribute('aria-labelledby');
        if (!name && by) { var l = el.ownerDocument.getElementById(by); if (l) name = l.textContent || ''; }
        name = norm(name || el.innerText || '');
        if (!name) return '<' + el.tagName.toLowerCase() + '>';
        return '“' + (name.length > 40 ? name.slice(0, 39) + '…' : name) + '”';
      }
      function scrollEl(el, axis, delta) {
        var before = axis === 'x' ? el.scrollLeft : el.scrollTop;
        el.scrollBy(axis === 'x' ? { left: delta, top: 0, behavior: 'instant' } : { left: 0, top: delta, behavior: 'instant' });
        var after = axis === 'x' ? el.scrollLeft : el.scrollTop;
        var e = edges(el, axis);
        return { ok: true, where: 'container', label: describe(el), moved: Math.round(Math.abs(after - before)), atStart: e.atStart, atEnd: e.atEnd };
      }
      function scrollPage(axis, delta) {
        var before = axis === 'x' ? window.scrollX : window.scrollY;
        window.scrollBy(axis === 'x' ? { left: delta, top: 0, behavior: 'instant' } : { left: 0, top: delta, behavior: 'instant' });
        var after = axis === 'x' ? window.scrollX : window.scrollY;
        var e = pageEdges(axis);
        return { ok: true, where: 'page', moved: Math.round(Math.abs(after - before)), atStart: e.atStart, atEnd: e.atEnd };
      }
      // Every element that scrolls sideways, through open shadow roots.
      function sidewaysScrollers() {
        var out = [];
        (function visit(root) {
          var all = root.querySelectorAll('*');
          for (var i = 0; i < all.length; i++) {
            var el = all[i];
            if (el.scrollWidth > el.clientWidth + 2 && el.id !== '__gep_overlay' && el.id !== '__gep_overlay_doc' && canScroll(el, 'x', 0)) out.push(el);
            if (el.shadowRoot) visit(el.shadowRoot);
          }
        })(document);
        return out;
      }
      function onScreen(el) {
        var r = el.getBoundingClientRect();
        return r.width >= 1 && r.height >= 8 && r.bottom > 0 && r.top < window.innerHeight && r.right > 0 && r.left < window.innerWidth;
      }

      // dir +1 right / -1 left. What a finger swiping at the viewport centre would move: the innermost sideways
      // scroller there that can still move that way, else the page, else the sideways scroller on screen nearest
      // to the centre (page-agent's fallback search; Gepetto's isScroller / largestScroller sideways).
      NS.scrollX = function (dir) {
        var cx = window.innerWidth / 2, cy = window.innerHeight / 2;
        for (var n = deepHit(document, cx, cy); n && n !== document.documentElement; n = flatParentElement(n)) {
          if (canScroll(n, 'x', dir)) return scrollEl(n, 'x', dir * Math.max(80, n.clientWidth * 0.8));
        }
        var page = pageEdges('x');
        if (page.size > 2 && (dir > 0 ? !page.atEnd : !page.atStart)) return scrollPage('x', dir * window.innerWidth * 0.8);
        var best = null, bestDistance = Infinity, stuck = null;
        var list = sidewaysScrollers();
        for (var i = 0; i < list.length; i++) {
          var el = list[i];
          if (!onScreen(el)) continue;
          var r = el.getBoundingClientRect();
          var dx = Math.max(r.left - cx, 0, cx - r.right), dy = Math.max(r.top - cy, 0, cy - r.bottom);
          var distance = Math.sqrt(dx * dx + dy * dy);
          if (!canScroll(el, 'x', dir)) { if (!stuck) stuck = el; continue; }
          if (distance < bestDistance) { best = el; bestDistance = distance; }
        }
        if (best) return scrollEl(best, 'x', dir * Math.max(80, best.clientWidth * 0.8));
        if (stuck) { var e = edges(stuck, 'x'); return { ok: true, where: 'container', label: describe(stuck), moved: 0, atStart: e.atStart, atEnd: e.atEnd }; }
        return { ok: false, error: 'nothing on screen scrolls sideways' };
      };

      // The nearest container of element `target` (the element itself included) that scrolls in `direction`
      // (up, down, left, right, top, bottom) and can still move that way; the page when none can.
      NS.scrollElement = function (target, direction) {
        var el = resolve(target);
        if (!el) return { ok: false, error: 'no element for ' + target };
        var axis = direction === 'left' || direction === 'right' ? 'x' : 'y';
        var dir = direction === 'right' || direction === 'down' || direction === 'bottom' ? 1 : -1;
        var toEdge = direction === 'top' || direction === 'bottom';
        for (var n = el; n && n !== document.documentElement && n !== document.body; n = flatParentElement(n)) {
          if (!canScroll(n, axis, dir)) continue;
          var size = axis === 'x' ? n.clientWidth : n.clientHeight;
          return scrollEl(n, axis, dir * (toEdge ? 1e7 : Math.max(80, size * 0.8)));
        }
        var page = pageEdges(axis);
        if (page.size > 2 && (dir > 0 ? !page.atEnd : !page.atStart)) {
          return scrollPage(axis, dir * (toEdge ? 1e7 : (axis === 'x' ? window.innerWidth : window.innerHeight) * 0.8));
        }
        return { ok: false, error: 'nothing that holds it can scroll ' + (toEdge ? 'to the ' : '') + direction + ' any further' };
      };

      // Sideways scrollers on screen with something hidden to a side (a carousel, a wide table), with the
      // indexes of the last snapshot's elements inside them (`count` of them), so the agent knows to scroll them.
      NS.sideways = function (count) {
        var out = [];
        var list = sidewaysScrollers();
        for (var i = 0; i < list.length && out.length < 4; i++) {
          var el = list[i];
          if (!onScreen(el)) continue;
          var e = edges(el, 'x');
          if (e.hiddenBefore < 8 && e.hiddenAfter < 8) continue;
          var inside = [];
          for (var k = 0; k < count; k++) {
            var c = NS.elementForIndex(k);
            if (c && flatContains(el, c)) inside.push(k);
          }
          out.push({ label: describe(el), left: e.hiddenBefore, right: e.hiddenAfter, indexes: inside });
        }
        var page = pageEdges('x');
        if (page.size > 8) out.push({ page: true, left: Math.round(window.scrollX), right: Math.round(page.size - window.scrollX), indexes: [] });
        return out;
      };

      // Where the element of an agent index is in the viewport (a fraction of its height, top to bottom), for placing
      // things beside it (the hand-over's request card: docs/relay-agent-offscreen.md); null when there is none.
      NS.elementSpan = function (index) {
        var el = NS.elementForIndex(index);
        if (!el) return null;
        var r = el.getBoundingClientRect(), vh = window.innerHeight || 1;
        return [r.top / vh, r.bottom / vh];
      };

      // The person on a page they watch (docs/relay-agent-offscreen.md, "Focus"): the agent's own taps, typing and
      // keys are synthetic (isTrusted false), the person's are not. A field the person just focused (a trusted tap
      // before it), or keys they pressed, in the last 4 s while a field has the focus, mean they are typing there,
      // and the agent's typing is refused rather than mixed into theirs. Both expire, and the native side clears
      // them when the person hands the page back (Done, I can't, Give back) or puts it away. Listening from this
      // world sees the page's events without the page seeing the listeners.
      var person = { keyAt: 0, pointerAt: 0, field: null, fieldAt: 0 };
      var personWindow = 4000;
      function editable(el) {
        return !!el && el.nodeType === 1 && (el.matches('input, textarea, select') || el.isContentEditable);
      }
      function deepActive() {
        var a = document.activeElement;
        while (a && a.shadowRoot && a.shadowRoot.activeElement) a = a.shadowRoot.activeElement;
        return a;
      }
      document.addEventListener('keydown', function (e) { if (e.isTrusted) person.keyAt = Date.now(); }, true);
      ['pointerdown', 'touchstart', 'mousedown'].forEach(function (t) {
        document.addEventListener(t, function (e) { if (e.isTrusted) person.pointerAt = Date.now(); }, true);
      });
      document.addEventListener('focusin', function (e) {
        var t = e.composedPath ? e.composedPath()[0] : e.target;
        if (Date.now() - person.pointerAt < 1500) { person.field = t; person.fieldAt = Date.now(); } else { person.field = null; }
      }, true);
      document.addEventListener('focusout', function (e) {
        var t = e.composedPath ? e.composedPath()[0] : e.target;
        if (person.field === t) person.field = null;
      }, true);
      NS.personTyping = function () {
        var a = deepActive(), now = Date.now();
        if (!editable(a) || !document.hasFocus()) return false;
        return (person.field === a && now - person.fieldAt < personWindow) || now - person.keyAt < personWindow;
      };
      // The person gave the page back (or put it away): what they did no longer holds the agent back.
      NS.personReset = function () {
        person.keyAt = 0; person.pointerAt = 0; person.field = null; person.fieldAt = 0;
        return true;
      };
      // Whether field `index` shows `value` after the agent typed (the person may have typed into it too); a secret
      // field's text is never returned.
      NS.fieldShows = function (index, value) {
        var el = NS.elementForIndex(index);
        if (!el) return null;
        var host = el.matches('input, textarea, select') ? el : editingHost(el);
        if (!host) return null;
        var shown = host.matches('input, textarea, select') ? String(host.value || '') : norm(host.innerText);
        var matches = host.matches('input, textarea, select') ? shown === String(value) : shown === norm(value);
        return { matches: matches, shown: isSecretField(host) ? '' : shown.slice(0, 80) };
      };
      // Every action of the agent's counts for the screenshot's staleness (NS.viewState's `actions`).
      ['click', 'type', 'select', 'setChecked', 'pressKey', 'hover', 'scrollBy', 'scrollIntoView', 'reveal', 'scrollElement', 'scrollX',
       'dismissConsent', 'typeRichFinish'].forEach(function (name) {
        var f = NS[name];
        if (typeof f !== 'function' || f.__counted) return;
        var counted = function () { actionCount++; return f.apply(this, arguments); };
        counted.__counted = true;
        NS[name] = counted;
      });

      // ---- Relay browser v2 (docs/relay-browser-v2.md, 1.4 and 1.5) ----------
      // The step's label beside the ring, the "needs you" spotlight, and the focused field brought back into view when
      // the page's height changes (the dock under it, the keyboard). All of it lives in #__gep_overlay, which settle
      // and snapshots ignore, and none of it takes a touch (pointer-events: none).
      function relayOverlay() {
        var o = document.getElementById('__gep_overlay');
        if (!o) {
          o = document.createElement('div');
          o.id = '__gep_overlay';
          o.setAttribute('aria-hidden', 'true');
          o.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483646;';
          (document.body || document.documentElement).appendChild(o);
        }
        return o;
      }
      // The spotlight's layer in the document's own coordinates: it moves and zooms with the page natively. iOS keeps
      // a fixed layer where the layout viewport was while the keyboard is up and the page zooms onto a small field, so
      // a ring in #__gep_overlay framed the picture above the field (QA, chat #6). Ignored like #__gep_overlay.
      function relayDocOverlay() {
        var o = document.getElementById('__gep_overlay_doc');
        if (!o) {
          o = document.createElement('div');
          o.id = '__gep_overlay_doc';
          o.setAttribute('aria-hidden', 'true');
          o.style.cssText = 'position:absolute;left:0;top:0;width:0;height:0;overflow:visible;pointer-events:none;z-index:2147483646;';
          document.documentElement.appendChild(o);
        }
        return o;
      }
      function relayRemove(cls) {
        var o = document.getElementById('__gep_overlay'); if (!o) return;
        var l = o.querySelectorAll('.' + cls); for (var i = 0; i < l.length; i++) l[i].remove();
      }
      // Where an element of a same-origin frame is in this window.
      function relayOffset(el) {
        var x = 0, y = 0, w = el.ownerDocument && el.ownerDocument.defaultView;
        try {
          while (w && w !== window && w.frameElement) {
            var fr = w.frameElement.getBoundingClientRect();
            x += fr.left + (w.frameElement.clientLeft || 0); y += fr.top + (w.frameElement.clientTop || 0);
            w = w.parent;
          }
        } catch (e) {}
        return { x: x, y: y };
      }
      function relayLabelAt(rect, text, color) {
        relayRemove('__relay_label');
        if (!text) return;
        var o = relayOverlay();
        var tag = document.createElement('div');
        tag.className = '__relay_label';
        tag.textContent = text;
        tag.style.cssText = 'position:absolute;left:0;top:0;max-width:' + Math.max(120, window.innerWidth - 24) + 'px;' +
          'white-space:nowrap;overflow:hidden;text-overflow:ellipsis;box-sizing:border-box;' +
          'font:600 13px/18px -apple-system,system-ui,sans-serif;color:#fff;background:' + color + ';' +
          'padding:3px 10px;border-radius:12px;box-shadow:0 2px 8px rgba(0,0,0,.25);opacity:0;transition:opacity .2s ease;';
        o.appendChild(tag);
        var w = tag.offsetWidth, h = tag.offsetHeight;
        var left = Math.min(Math.max(8, rect.left + rect.width / 2 - w / 2), window.innerWidth - w - 8);
        var top = rect.top - h - 6;
        if (top < 8) top = Math.min(rect.top + rect.height + 6, window.innerHeight - h - 8);
        tag.style.left = Math.max(8, left) + 'px';
        tag.style.top = Math.max(8, top) + 'px';
        requestAnimationFrame(function () { tag.style.opacity = '1'; });
      }
      function relayRingRect() {
        var o = document.getElementById('__gep_overlay'); if (!o) return null;
        var rings = o.querySelectorAll('.__gep_ring'); if (!rings.length) return null;
        var ring = rings[rings.length - 1];
        var l = parseFloat(ring.style.left), t = parseFloat(ring.style.top), w = parseFloat(ring.style.width), h = parseFloat(ring.style.height);
        if (!isFinite(l) || !isFinite(t)) return null;
        return { left: l, top: t, width: w, height: h };
      }
      // The agent's pointer (docs/relay-browser-v2.md, 2.3): an arrow that glides to the element before the act, with a
      // ripple where it lands; it stays where it was between steps, so the person sees where the next one comes from.
      var pointerAt = null;
      function relayPointer(rect, color) {
        var o = relayOverlay();
        var p = o.querySelector('.__relay_pointer');
        var x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
        if (!p) {
          p = document.createElement('div');
          p.className = '__relay_pointer';
          p.innerHTML = '<svg width="22" height="26" viewBox="0 0 22 26"><path d="M2 2 L2 21 L7.5 16 L11 24 L14.5 22.5 L11 15 L19 15 Z" fill="#111" stroke="#fff" stroke-width="2" stroke-linejoin="round"/></svg>';
          var start = pointerAt || { x: window.innerWidth - 40, y: window.innerHeight - 60 };
          p.style.cssText = 'position:absolute;left:' + start.x + 'px;top:' + start.y + 'px;width:22px;height:26px;' +
            'transition:left .28s cubic-bezier(.2,.8,.2,1),top .28s cubic-bezier(.2,.8,.2,1),opacity .3s ease;filter:drop-shadow(0 2px 3px rgba(0,0,0,.35));';
          o.appendChild(p);
          p.getBoundingClientRect();
        }
        p.style.opacity = '1';
        p.style.left = x + 'px';
        p.style.top = y + 'px';
        pointerAt = { x: x, y: y };
        setTimeout(function () {
          var r = document.createElement('div');
          r.className = '__relay_ripple';
          r.style.cssText = 'position:absolute;left:' + (x - 14) + 'px;top:' + (y - 14) + 'px;width:28px;height:28px;border-radius:14px;' +
            'border:2px solid ' + color + ';opacity:.9;transform:scale(.4);transition:transform .45s ease-out,opacity .45s ease-out;';
          relayOverlay().appendChild(r);
          requestAnimationFrame(function () { r.style.transform = 'scale(1.6)'; r.style.opacity = '0'; });
          setTimeout(function () { r.remove(); }, 520);
        }, 300);
      }
      var relayBaseHighlight = NS.highlight, relayBaseHighlightAt = NS.highlightAt, relayBaseClear = NS.clearHighlight;
      function relayDropFading() {
        var o = document.getElementById('__gep_overlay'); if (!o) return;
        var l = o.querySelectorAll('.__relay_fading'); for (var i = 0; i < l.length; i++) l[i].remove();
      }
      NS.highlight = function (target, accent, label) {
        relayDropFading();
        var ok = relayBaseHighlight(target, accent, '');
        var r = ok ? relayRingRect() : null;
        if (r && label) relayLabelAt(r, label, accent || '#7B61FF');
        if (r) relayPointer(r, accent || '#7B61FF');
        return ok;
      };
      NS.highlightAt = function (x, y, m, accent, label) {
        relayDropFading();
        var ok = relayBaseHighlightAt(x, y, m, accent);
        var r = ok ? relayRingRect() : null;
        if (r && label) relayLabelAt(r, label, accent || '#7B61FF');
        if (r) relayPointer(r, accent || '#7B61FF');
        return ok;
      };
      // The ring and its label stay a moment after the step (the person reads what the agent just did), then fade;
      // `now` takes them off at once (before the bot's own screenshot).
      NS.clearHighlight = function (now) {
        var o = document.getElementById('__gep_overlay');
        var marks = o ? Array.prototype.slice.call(o.querySelectorAll('.__gep_ring, .__relay_label')) : [];
        if (now === 'now' || !marks.length) {
          if (relayBaseClear) relayBaseClear();
          relayRemove('__relay_label');
          if (now === 'now') relayRemove('__relay_pointer');
          return true;
        }
        marks.forEach(function (m) { m.classList.add('__relay_fading'); m.style.transition = 'opacity .5s ease .7s'; m.style.opacity = '0'; });
        setTimeout(function () { marks.forEach(function (m) { if (m.parentNode) m.remove(); }); }, 1300);
        return true;
      };

      // The spotlight: an orange ring that follows the field and a dim around it, until the hand-over ends. The dim
      // goes at the person's first focus inside the field; the ring stays.
      var spot = null;
      function spotPlace() {
        if (!spot) return;
        if (!spot.el.isConnected) { NS.relayClearSpotlight(); return; }
        var r = spot.el.getBoundingClientRect(), off = relayOffset(spot.el);
        var s = spot.ring.style, sx = window.pageXOffset || 0, sy = window.pageYOffset || 0;
        s.left = (r.left + off.x + sx - 5) + 'px'; s.top = (r.top + off.y + sy - 5) + 'px';
        s.width = (r.width + 10) + 'px'; s.height = (r.height + 10) + 'px';
        spot.raf = requestAnimationFrame(spotPlace);
      }
      function spotFocus(e) {
        if (!spot || !spot.dim) return;
        var t = e.target;
        if (t && (t === spot.el || (spot.el.contains && spot.el.contains(t)))) {
          spot.dim = false;
          spot.ring.style.boxShadow = '0 0 0 4px ' + spot.color + '59';
        }
      }
      NS.relayHidePointer = function () { relayRemove('__relay_pointer'); pointerAt = null; return true; };
      NS.relaySpotlight = function (index, color) {
        color = color || '#FF9F0A';
        NS.relayHidePointer();
        NS.relayClearSpotlight();
        var el = NS.elementForIndex(index);
        if (!el) return false;
        var ring = document.createElement('div');
        ring.className = '__relay_spot';
        ring.style.cssText = 'position:absolute;border:2.5px solid ' + color + ';border-radius:10px;box-sizing:border-box;' +
          'box-shadow:0 0 0 4px ' + color + '59,0 0 0 200vmax rgba(0,0,0,.35);transition:box-shadow .3s ease;';
        relayDocOverlay().appendChild(ring);
        spot = { el: el, ring: ring, raf: 0, dim: true, color: color };
        document.addEventListener('focusin', spotFocus, true);
        spotPlace();
        // Into the middle of the page's view once the page has its new height (the dock under it is laid out on the
        // native side; the web process learns the size a moment later).
        var h0 = window.innerHeight, t0 = Date.now();
        (function settle() {
          if (!spot || spot.el !== el) return;
          if (window.innerHeight !== h0 || Date.now() - t0 > 500) {
            try { el.scrollIntoView({ block: 'center', inline: 'nearest' }); } catch (e) {}
          } else {
            setTimeout(settle, 50);
          }
        })();
        return true;
      };
      NS.relayClearSpotlight = function () {
        if (!spot) return true;
        cancelAnimationFrame(spot.raf);
        document.removeEventListener('focusin', spotFocus, true);
        spot.ring.remove();
        spot = null;
        return true;
      };
      // The field the person types in (or the spotlit one) back into view after the page's height changed.
      NS.relayRevealFocus = function () {
        var el = document.activeElement;
        if (!el || el === document.body || el === document.documentElement) el = spot ? spot.el : null;
        if (!el || !el.getBoundingClientRect) return false;
        var r = el.getBoundingClientRect();
        if (r.bottom > window.innerHeight - 8 || r.top < 0) {
          try { el.scrollIntoView({ block: 'center', inline: 'nearest' }); } catch (e) {}
          return true;
        }
        return false;
      };
      if (!NS.relayResizeWatch) {
        NS.relayResizeWatch = true;
        var resizeTimer = 0;
        window.addEventListener('resize', function () {
          clearTimeout(resizeTimer);
          resizeTimer = setTimeout(function () {
            var el = document.activeElement;
            if (el && el.matches && el.matches('input, textarea, select, [contenteditable=""], [contenteditable="true"]')) NS.relayRevealFocus();
          }, 120);
        });
      }
      // How long until the page has been quiet for quietMs (0: settled now; -1: the document is not ready). The native
      // wait sleeps exactly that long instead of polling on a fixed beat (docs/relay-browser-speed.md); isSettled's rule.
      NS.settleLeft = function (quietMs) {
        quietMs = quietMs || 300;
        if (document.readyState !== 'complete' && document.readyState !== 'interactive') return -1;
        var q = NS.quietMs();
        return q >= quietMs ? 0 : Math.ceil(quietMs - q);
      };

      // A load that runs long (docs/relay-browser-speed.md): which document this is (a new id in every document the
      // scripts go into), whether it is parsed, and how long its DOM has been quiet.
      var documentId = Date.now().toString(36) + Math.random().toString(36).slice(2, 8);
      // parsed: DOMContentLoaded has finished, so deferred and module scripts have run (an app shell's empty root
      // before its bundle is not a page yet).
      NS.loadState = function () {
        var nav = null;
        try { nav = performance.getEntriesByType('navigation')[0]; } catch (e) {}
        var parsed = document.readyState === 'complete' || (document.readyState === 'interactive' && !!nav && nav.domContentLoadedEventEnd > 0);
        return { doc: documentId, parsed: parsed, quiet: Math.round(NS.quietMs()) };
      };
      // What the page is now, cheaply: this document, its own DOM changes so far (Gepetto's count: not the agent's refs
      // and overlay), the scroll, the viewport and the address. Equal marks mean the agent's last look still shows it.
      NS.pageMark = function () {
        var vv = window.visualViewport;
        return [documentId, NS.mutationCount(), actionCount, Math.round(window.scrollX), Math.round(window.scrollY),
                window.innerWidth, window.innerHeight, vv ? [Math.round(vv.scale * 100), Math.round(vv.offsetLeft), Math.round(vv.offsetTop)].join(',') : '',
                location.href].join('|');
      };

      NS.extras = true;
    })();
    """#
}
