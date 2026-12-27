import Foundation

/// The chat's join banner around the end of this device's own call.
public enum RelayGroupCallBanner {
    /// How long the banner waits when the only participant left is this user.
    public static let ownTraceDelay: Double = 3.0

    /// This device's call just ended and the server still lists one participant: whether that is only this user's own
    /// trace, about to go (the banner would flash for a moment). Anybody else in the call means it goes on, and the
    /// banner must be there at once: after a failed join nothing in the server's list changes, so no later update would
    /// bring it back.
    public static func isOwnTrace<Id: Equatable>(justEnded: Bool, participantCount: Int, participants: [Id], own: Id) -> Bool {
        return justEnded && participantCount == 1 && participants.allSatisfy { $0 == own }
    }
}
