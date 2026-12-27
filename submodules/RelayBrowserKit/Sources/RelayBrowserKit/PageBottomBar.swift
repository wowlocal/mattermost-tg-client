import Foundation

/// What a web page pins to the bottom of its viewport (a shop's «Корзина · Перейти к оформлению», a map's controls, a
/// form's Send): the floating otter keeps clear of it as it keeps clear of the browser's own bar (docs/relay-otter.md,
/// decision 3; rc-4 OTTE-017).
///
/// The script hit-tests a few points along the bottom of the visual viewport and keeps the `position: fixed` or
/// `sticky` element each point lies in (the nearest such ancestor), when it reaches the viewport's bottom and is a bar,
/// not a full-screen overlay. It reads computed styles of at most a few dozen elements, so it is cheap enough to run a
/// few times a second; it runs in the app's own content world, so the page can neither see nor change it.
public enum PageBottomBar {
    /// Points along the bottom of the visual viewport the script tests: fractions of its width, distances above its
    /// bottom edge in CSS px.
    static let sampleFractions: [Double] = [0.04, 0.2, 0.4, 0.6, 0.8, 0.96]
    static let sampleRises: [Double] = [2.0, 16.0, 36.0]
    /// An element counts when its bottom is at most this far above the viewport's bottom (CSS px).
    static let bottomSlack: Double = 48.0
    /// …and it is at most this share of the viewport's height (a cookie wall or a modal is not a bar to keep above).
    static let maxHeightShare: Double = 0.4

    /// The script: an array of `[x, y, width, height]` in document CSS px (client rect plus scroll), possibly empty.
    public static let script: String = {
        let xs = sampleFractions.map { String($0) }.joined(separator: ",")
        let ys = sampleRises.map { String($0) }.joined(separator: ",")
        return """
        (function () {
          var vv = window.visualViewport;
          var vh = vv ? vv.height : window.innerHeight;
          var bottom = vv ? vv.offsetTop + vv.height : window.innerHeight;
          var width = vv ? vv.width : window.innerWidth;
          var left = vv ? vv.offsetLeft : 0;
          if (!(bottom > 0) || !(width > 0) || !document.elementsFromPoint) { return []; }
          var xs = [\(xs)], ys = [\(ys)], seen = [], out = [];
          for (var i = 0; i < xs.length; i++) {
            for (var j = 0; j < ys.length; j++) {
              var list = document.elementsFromPoint(left + width * xs[i], bottom - ys[j]);
              for (var k = 0; k < list.length && k < 8; k++) {
                var el = list[k];
                for (var d = 0; el && el !== document.body && el !== document.documentElement && d < 12; d++, el = el.parentElement) {
                  var pos = getComputedStyle(el).position;
                  if (pos !== 'fixed' && pos !== 'sticky') { continue; }
                  if (seen.indexOf(el) < 0) {
                    seen.push(el);
                    var r = el.getBoundingClientRect();
                    if (r.width > 0 && r.height > 0 && r.top < bottom && r.bottom >= bottom - \(bottomSlack) && r.height <= vh * \(maxHeightShare)) {
                      out.push([r.left + window.scrollX, r.top + window.scrollY, r.width, Math.min(r.bottom, bottom) - r.top]);
                    }
                  }
                  break;
                }
              }
            }
          }
          return out;
        })();
        """
    }()

    /// The script's result as rects in document CSS px; anything malformed is dropped.
    public static func rects(from result: Any?) -> [CGRect] {
        guard let list = result as? [Any] else {
            return []
        }
        var rects: [CGRect] = []
        for item in list.prefix(32) {
            guard let values = item as? [Any], values.count == 4 else {
                continue
            }
            let numbers = values.compactMap { ($0 as? NSNumber)?.doubleValue ?? ($0 as? Double) }
            guard numbers.count == 4, numbers.allSatisfy({ $0.isFinite }), numbers[2] > 0.0, numbers[3] > 0.0 else {
                continue
            }
            rects.append(CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]))
        }
        return rects
    }
}
