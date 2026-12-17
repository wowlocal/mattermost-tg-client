import Foundation

/// The floating otter's product defaults, in one place (rc-3; the owner had not answered yet, so these are the
/// integration's defaults: change them here, and in Android's `RelayOtterGeometry.Defaults`, nowhere else).
public enum RelayOtterDefaults {
    /// The window at 1×: about 25 % smaller than relay/otter's first 124×136 (phone) and 148×162 (iPad).
    public static let phoneSize = CGSize(width: 96.0, height: 104.0)
    public static let padSize = CGSize(width: 112.0, height: 122.0)
    /// The pinch's range around that size.
    public static let minScale: CGFloat = 0.8
    public static let maxScale: CGFloat = 1.3
    /// Where a new otter sits: bottom right, above the tab bar and the composer (the bottom limit keeps it off them),
    /// clear of the search field and the first rows.
    public static let corner: RelayOtterGeometry.Corner = .bottomRight
    /// The setting «Плавающая выдра» before the person or the agent touches it.
    public static let enabled = true
    /// With the otter on, the agent sheet's swipe-down goes into the otter (not Telegram's minimized bar).
    public static let sheetCollapsesIntoOtter = true
}

/// Where the floating otter window goes (docs/relay-otter.md, decisions 3 and 4): Telegram's in-app video PiP
/// (`OverlayMediaControllerNode.nodePosition` / `nodeLocationForPosition`), ported line for line so the otter snaps,
/// flings and tucks exactly as the PiP does, plus what the PiP does not know: the bottom of the screen is not the
/// screen's bottom but the top of whatever must not be covered under each column (the tab bar, a chat's composer,
/// Telegram's minimized bar, the keyboard). Pure, so Android ports the same numbers.
public enum RelayOtterGeometry {
    public enum Corner: String, CaseIterable, Sendable {
        case topLeft = "tl"
        case topRight = "tr"
        case bottomLeft = "bl"
        case bottomRight = "br"

        public var isLeft: Bool {
            return self == .topLeft || self == .bottomLeft
        }

        public var isTop: Bool {
            return self == .topLeft || self == .topRight
        }

        public init(left: Bool, top: Bool) {
            switch (left, top) {
            case (true, true): self = .topLeft
            case (false, true): self = .topRight
            case (true, false): self = .bottomLeft
            case (false, false): self = .bottomRight
            }
        }
    }

    /// A corner, tucked off its side edge or not (Telegram: `isMinimized`).
    public struct Place: Equatable, Sendable {
        public var corner: Corner
        public var tucked: Bool

        public init(corner: Corner, tucked: Bool) {
            self.corner = corner
            self.tucked = tucked
        }

        /// The default corner (`RelayOtterDefaults.corner`), untucked.
        public static let initial = Place(corner: RelayOtterDefaults.corner, tucked: false)
    }

    /// The room the window has, in the overlay's coordinates.
    public struct Bounds: Equatable, Sendable {
        /// The overlay's size (the app window).
        public var size: CGSize
        /// The top limit: below the navigation bar (status bar + 44, as the PiP), and below a call's or the agent's bar.
        public var top: CGFloat
        public var leftInset: CGFloat
        public var rightInset: CGFloat
        /// The lowest y a window's bottom may reach on the left and on the right side (the top of the tab bar, the
        /// composer, the minimized bar or the keyboard under that side; else the bottom safe area).
        public var bottomLeft: CGFloat
        public var bottomRight: CGFloat

        public init(size: CGSize, top: CGFloat, leftInset: CGFloat, rightInset: CGFloat, bottomLeft: CGFloat, bottomRight: CGFloat) {
            self.size = size
            self.top = top
            self.leftInset = leftInset
            self.rightInset = rightInset
            self.bottomLeft = bottomLeft
            self.bottomRight = bottomRight
        }

        func bottom(left: Bool) -> CGFloat {
            return left ? self.bottomLeft : self.bottomRight
        }
    }

    /// The PiP's distance from the edges.
    public static let margin: CGFloat = 4.0
    /// How much of a tucked window stays on screen (the PiP's 40 pt with the pull arrow).
    public static let tuckedVisible: CGFloat = 40.0
    /// The PiP's fling: at least this speed (pt/s) picks the corner the finger threw it at.
    public static let flingSpeed: CGFloat = 500.0
    /// The PiP's sectors around each direction, in degrees.
    public static let angleEpsilon: CGFloat = 30.0

    /// The window's size (`RelayOtterDefaults`): smaller than a 16:9 video PiP, portrait for a face.
    public static func windowSize(regular: Bool, scale: CGFloat) -> CGSize {
        let base = regular ? RelayOtterDefaults.padSize : RelayOtterDefaults.phoneSize
        let s = self.clampScale(scale)
        return CGSize(width: (base.width * s).rounded(), height: (base.height * s).rounded())
    }

    /// The pinch's range (Telegram's PiP pinches too).
    public static func clampScale(_ scale: CGFloat) -> CGFloat {
        return min(RelayOtterDefaults.maxScale, max(RelayOtterDefaults.minScale, scale))
    }

    /// The window's frame at a place (`hidden`: just off its side edge, where it slides in from and out to).
    public static func frame(_ place: Place, size: CGSize, bounds: Bounds, hidden: Bool = false) -> CGRect {
        let inset = self.margin + bounds.leftInset
        let rightInset = self.margin + bounds.rightInset
        var x: CGFloat
        if place.corner.isLeft {
            if place.tucked {
                x = inset - size.width + self.tuckedVisible
            } else if hidden {
                x = -size.width - inset
            } else {
                x = inset
            }
        } else {
            if place.tucked {
                x = bounds.size.width - rightInset - self.tuckedVisible
            } else if hidden {
                x = bounds.size.width + rightInset
            } else {
                x = bounds.size.width - rightInset - size.width
            }
        }
        var y: CGFloat
        let topY = bounds.top + self.margin
        let bottomY = bounds.bottom(left: place.corner.isLeft) - self.margin - size.height
        if place.corner.isTop {
            y = topY
        } else {
            // Never above the top limit: with no room the window keeps the top (it is faded out then: `hasRoom`).
            y = max(topY, bottomY)
        }
        x = x.rounded()
        y = y.rounded()
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// Whether the window fits between the top and the bottom limit on a side (landscape with the keyboard does not).
    public static func hasRoom(_ corner: Corner, size: CGSize, bounds: Bounds) -> Bool {
        return bounds.bottom(left: corner.isLeft) - bounds.top - 2.0 * self.margin >= size.height
    }

    /// Where a released window goes: the corner of the half it is in, or the corner the fling points at; `tuck` when it
    /// was thrown off its side (the PiP's `shouldHide`) or let go with its centre past a side edge.
    public static func release(center: CGPoint, velocity: CGPoint, bounds: Bounds) -> (corner: Corner, tuck: Bool) {
        let left = center.x < bounds.size.width / 2.0
        let bottom = bounds.bottom(left: left)
        let top = center.y < bounds.top + (bottom - bounds.top) / 2.0
        var result = Corner(left: left, top: top)
        let current = result
        var shouldHide = false
        if velocity.x * velocity.x + velocity.y * velocity.y >= self.flingSpeed * self.flingSpeed {
            // OverlayMediaControllerNode.nodeLocationForPosition, the same sectors (angle counter-clockwise from +x,
            // y pointing down on screen).
            var angle = atan2(velocity.y, velocity.x) * 180.0 / CGFloat.pi * -1.0
            if angle < 0.0 {
                angle += 360.0
            }
            let e = self.angleEpsilon
            switch current {
            case .topLeft:
                if (angle > 0 && angle < 90 - e) || angle > 360 - e {
                    result = .topRight
                } else if angle > 180 + e && angle < 270 + e {
                    result = .bottomLeft
                } else if angle > 270 + e && angle < 360 - e {
                    result = .bottomRight
                } else {
                    shouldHide = true
                }
            case .topRight:
                if angle > 90 + e && angle < 180 + e {
                    result = .topLeft
                } else if angle > 270 - e && angle < 360 - e {
                    result = .bottomRight
                } else if angle > 180 + e && angle < 270 - e {
                    result = .bottomLeft
                } else {
                    shouldHide = true
                }
            case .bottomLeft:
                if angle > 90 - e && angle < 180 - e {
                    result = .topLeft
                } else if angle < e || angle > 270 + e {
                    result = .bottomRight
                } else if angle > e && angle < 90 - e {
                    result = .topRight
                } else {
                    shouldHide = true
                }
            case .bottomRight:
                if angle > e && angle < 90 + e {
                    result = .topRight
                } else if angle > 180 - e && angle < 270 - e {
                    result = .bottomLeft
                } else if angle > 90 + e && angle < 180 - e {
                    result = .topLeft
                } else {
                    shouldHide = true
                }
            }
        }
        // Let go with its centre past a side edge: tucked on that side (the pull arrow already showed while dragging).
        if !shouldHide && (center.x < 0.0 || center.x > bounds.size.width) {
            shouldHide = true
            result = Corner(left: center.x < 0.0, top: current.isTop)
        }
        return (result, shouldHide)
    }

    /// While dragged: the side whose pull arrow shows (true: left), nil while its centre is inside the screen.
    public static func dragEdgeIsLeft(center: CGPoint, width: CGFloat) -> Bool? {
        if center.x < 0.0 {
            return true
        } else if center.x > width {
            return false
        }
        return nil
    }

    /// The lowest a window's bottom may go over the horizontal range `span`: the top of the highest obstruction that
    /// overlaps it (an obstruction is anything that must not be covered: tab bar, composer, minimized bar, keyboard),
    /// else `screenBottom`. Rects are in the overlay's coordinates; empty and off-screen ones are ignored.
    public static func bottomLimit(span: ClosedRange<CGFloat>, obstructions: [CGRect], screenBottom: CGFloat) -> CGFloat {
        var limit = screenBottom
        for rect in obstructions {
            guard rect.width > 0.5, rect.height > 0.5, rect.minY < screenBottom else {
                continue
            }
            if rect.maxX > span.lowerBound && rect.minX < span.upperBound {
                limit = min(limit, rect.minY)
            }
        }
        return limit
    }

    /// The horizontal range a window of `width` covers in a corner of that side (for `bottomLimit`).
    public static func span(left: Bool, width: CGFloat, size: CGSize, leftInset: CGFloat, rightInset: CGFloat) -> ClosedRange<CGFloat> {
        if left {
            let x = self.margin + leftInset
            return x ... (x + width)
        } else {
            let x = size.width - self.margin - rightInset - width
            return x ... (x + width)
        }
    }
}
