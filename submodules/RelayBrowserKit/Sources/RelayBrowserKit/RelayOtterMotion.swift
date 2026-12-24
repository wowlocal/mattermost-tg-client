/// A single jump, sampled by Core Animation and Android from the same clock.
/// Distances are fractions of the window height. Angles are in radians.
/// All poses are relative to the paws at rest, including the landing.
public struct RelayOtterMotion: Equatable, Sendable {
    public static let duration = 0.96
    public static let size = 0.837
    public static let ground = 0.96

    public let lift: Double
    public let drift: Double
    public let tilt: Double
    public let tail: Double
    public let feet: Double
    public let width: Double
    public let height: Double
    public let shadowSize: Double
    public let shadowOpacity: Double
    public let badgeScale: Double
    public let badgeOpacity: Double

    private static func ease(_ t: Double, _ start: Double, _ end: Double) -> Double {
        let u = max(0, min(1, (t - start) / (end - start)))
        return u * u * (3 - 2 * u)
    }

    private static func pulse(_ t: Double, _ start: Double, _ peak: Double, _ end: Double) -> Double {
        return t < peak ? ease(t, start, peak) : 1 - ease(t, peak, end)
    }

    public init(seconds t: Double, attention: Bool = false) {
        let strength = attention ? 0.52 : 1.0
        let crouch = Self.pulse(t, 0, 0.115, 0.185)
        let push = Self.pulse(t, 0.125, 0.195, 0.31)
        let land = Self.pulse(t, 0.565, 0.68, 0.792)
        let recover = Self.pulse(t, 0.70, 0.808, Self.duration)

        // Constant gravity in free flight, soft contact at either end.
        let u = max(0, min(1, (t - 0.17) / 0.44))
        let arc = 4 * u * (1 - u)
        let toe = min(1, arc / 0.16)
        let air = arc * toe * (2 - toe) * strength
        self.lift = 0.098 * air
        self.drift = -0.011 * air
        self.tilt = strength * (0.023 * crouch - 0.058 * Self.pulse(t, 0.12, 0.354, 0.568)
            + 0.031 * Self.pulse(t, 0.438, 0.63, 0.776) - 0.007 * recover)

        // The tail trails the hips on takeoff and swings forward on landing.
        self.tail = strength * (-0.13 * Self.pulse(t, 0.17, 0.276, 0.391)
            + 0.32 * Self.pulse(t, 0.335, 0.53, 0.745) + 0.046 * Self.pulse(t, 0.745, 0.823, Self.duration))
        self.feet = strength * Self.pulse(t, 0.19, 0.393, 0.592)
        let compression = strength * (0.064 * crouch - 0.023 * push + 0.066 * land - 0.012 * recover)
        self.width = 1 + 0.52 * compression
        self.height = 1 - compression
        self.shadowSize = 1 - 0.36 * air + 0.035 * strength * land
        self.shadowOpacity = 1 - 0.67 * air
        self.badgeScale = 0.72 + 0.28 * Self.ease(t, 0.17, 0.38) + 0.072 * Self.pulse(t, 0.29, 0.391, 0.54)
        self.badgeOpacity = Self.ease(t, 0.17, 0.282)
    }
}
