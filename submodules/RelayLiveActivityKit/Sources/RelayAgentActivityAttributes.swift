import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif
@_exported import RelayBrowserKit

#if canImport(ActivityKit)
/// The one app-wide agent activity (docs/relay-live-activity.md, "Review and decisions" 16): the attributes never
/// change for an activity's life, so they hold nothing but a version; the account, the task and every word are in the
/// content (`RelayActivityContent`), which a later push (phase B) replaces whole.
@available(iOS 16.2, *)
public struct RelayAgentActivityAttributes: ActivityAttributes {
    public typealias ContentState = RelayActivityContent

    /// The content's layout version: an activity left by an older Relay is ended at launch, not adopted.
    public var version: Int

    public static let currentVersion = 1

    public init(version: Int = RelayAgentActivityAttributes.currentVersion) {
        self.version = version
    }
}
#endif
