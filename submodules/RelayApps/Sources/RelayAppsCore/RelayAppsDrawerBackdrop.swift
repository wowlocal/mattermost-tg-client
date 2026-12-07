import UIKit

/// The Apps drawer's backdrop (docs/relay-apps-drawer.md, "Backdrop"): what the screen under the sheet looks like. One
/// factory for every place that draws it (the drawer, and the picture of it a full-screen morph carries), so they never
/// differ.
///
/// The owner (TestFlight 32296): "background blur is too much". A stock UIBlurEffect (.dark / .light) at full strength
/// (its tint and saturation) under a 0.45 black dim took the screen nearly to black; the design (Fable, 2026-12-07) is a
/// plain Gaussian blur (sigma 6 pt, calibrated against the design's renders) with no tint and no saturation boost, and a lighter black dim: 0.30 in the dark
/// theme, 0.22 in the light, the same at half and full. Reduce Transparency: no blur, a 0.40 dim.
@MainActor
public enum RelayAppsDrawerBackdrop {
    /// The Gaussian blur's radius (the filter's `inputRadius`), in points: a sigma (6 renders as a CIGaussianBlur of
    /// sigma 18 px on a 3x screenshot). The design's reference renders (Fable's target-ios-dark/light) match 6 pt:
    /// sharpness (mean luma gradient / luma std behind the sheet) dark 0.0194 vs 0.0197, light 0.0289 vs 0.0281.
    public static var blurRadius: CGFloat = 6.0
    /// The black dim at the drawer's resting level (half and full), per theme.
    public static var dimDark: CGFloat = 0.30
    public static var dimLight: CGFloat = 0.22
    /// The dim with Reduce Transparency (no blur).
    public static var dimNoBlur: CGFloat = 0.40
    /// The blur is whole from this share of the way from closed to half.
    public static var blurRamp: CGFloat = 0.6

    static var reduceTransparency: Bool {
        return UIAccessibility.isReduceTransparencyEnabled
    }

    /// A blur view with only the Gaussian filter at `blurRadius` (the tint and saturation layers off), as Telegram's
    /// NavigationBackgroundView builds its own. Apply again after a trait change (UIKit may rebuild the filters).
    public static func makeBlur() -> UIVisualEffectView {
        let view = RelayBackdropBlurView(effect: UIBlurEffect(style: .light))
        view.isUserInteractionEnabled = false
        self.configure(view)
        return view
    }

    /// The morph backdrop's blur as the last full-screen morph from the drawer started (`describe`), for the debug state.
    public static var lastMorph: [String: Any] = [:]

    /// The blur's filters now, for the debug state: each filter's name and its `inputRadius` when it has one.
    public static func describe(_ view: UIVisualEffectView) -> [String: Any] {
        let filters = (view.layer.sublayers?.first?.filters ?? []).compactMap { $0 as? NSObject }
        return [
            "filters": filters.map { String(describing: $0) },
            "radius": filters.compactMap { ($0.value(forKey: "inputRadius") as? NSNumber)?.doubleValue }.first ?? -1.0,
            "tintHidden": view.subviews.filter { $0.description.contains("VisualEffectSubview") }.allSatisfy(\.isHidden),
            "hidden": view.isHidden,
            "alpha": Double(view.alpha),
        ]
    }

    /// Whether the view still has only the Gaussian filter at `blurRadius` (UIKit sets the effect's own filters up
    /// late, when the view first goes in a window, and again on some changes).
    static func isConfigured(_ view: UIVisualEffectView) -> Bool {
        guard let filters = view.layer.sublayers?.first?.filters?.compactMap({ $0 as? NSObject }), !filters.isEmpty else {
            return false
        }
        return filters.allSatisfy { filter in
            String(describing: filter) == "gaussianBlur" && abs(((filter.value(forKey: "inputRadius") as? NSNumber)?.doubleValue ?? -1.0) - Double(self.blurRadius)) < 0.01
        } && view.subviews.filter { $0.description.contains("VisualEffectSubview") }.allSatisfy(\.isHidden)
    }

    public static func configure(_ view: UIVisualEffectView) {
        if view.effect == nil {
            view.effect = UIBlurEffect(style: .light)
        }
        for subview in view.subviews where subview.description.contains("VisualEffectSubview") {
            subview.isHidden = true
        }
        if let sublayer = view.layer.sublayers?.first, let filters = sublayer.filters {
            sublayer.backgroundColor = nil
            sublayer.isOpaque = false
            sublayer.filters = filters.filter { filter in
                guard let filter = filter as? NSObject else {
                    return true
                }
                guard String(describing: filter) == "gaussianBlur" else {
                    return false
                }
                filter.setValue(self.blurRadius as NSNumber, forKey: "inputRadius")
                return true
            }
        }
        view.isHidden = self.reduceTransparency
    }

    /// The dim's alpha at `level` (0 closed … 1 at half and above, following the sheet).
    public static func dimAlpha(dark: Bool, level: CGFloat) -> CGFloat {
        let level = max(0.0, min(1.0, level))
        if self.reduceTransparency {
            return self.dimNoBlur * level
        }
        return (dark ? self.dimDark : self.dimLight) * level
    }

    /// The blur's alpha at `level`: whole from `blurRamp` of the way to half.
    public static func blurAlpha(level: CGFloat) -> CGFloat {
        if self.reduceTransparency {
            return 0.0
        }
        return max(0.0, min(1.0, level / self.blurRamp))
    }

    /// The sheet's top hairline (its top edge and corners): 0.5 pt, white 0.12 in the dark theme, black 0.08 in the light.
    public static func hairlineColor(dark: Bool) -> UIColor {
        return dark ? UIColor(white: 1.0, alpha: 0.12) : UIColor(white: 0.0, alpha: 0.08)
    }

    /// The hairline's path along a sheet's top edge and its rounded top corners.
    public static func hairlinePath(width: CGFloat, cornerRadius: CGFloat) -> CGPath {
        let path = UIBezierPath()
        let inset: CGFloat = 0.25
        let radius = max(0.0, cornerRadius - inset)
        path.move(to: CGPoint(x: inset, y: cornerRadius))
        path.addArc(withCenter: CGPoint(x: cornerRadius, y: cornerRadius), radius: radius, startAngle: .pi, endAngle: .pi * 1.5, clockwise: true)
        path.addLine(to: CGPoint(x: width - cornerRadius, y: inset))
        path.addArc(withCenter: CGPoint(x: width - cornerRadius, y: cornerRadius), radius: radius, startAngle: .pi * 1.5, endAngle: 0.0, clockwise: true)
        return path.cgPath
    }
}

/// The backdrop's blur view: it applies `RelayAppsDrawerBackdrop.configure` again whenever UIKit has rebuilt the
/// effect's filters (in a window for the first time, after a layout or a trait change), so the stock blur (its larger
/// radius, tint and saturation) never comes back. Configured only at creation, the drawer kept the stock radius.
final class RelayBackdropBlurView: UIVisualEffectView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        self.reapply()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.reapply()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        self.reapply()
    }

    private func reapply() {
        if !RelayAppsDrawerBackdrop.isConfigured(self) {
            RelayAppsDrawerBackdrop.configure(self)
        }
    }
}
