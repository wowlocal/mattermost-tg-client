import Foundation
import Display
import TelegramCore

// MATTERMOST: Relay screens that upstream modules open without depending on MattermostUI (Phase 3F). Installed once
// by MattermostUI (`MattermostAppHooks.sharedContextCreated`); nil while the Mattermost backend is off.
public enum MattermostUIHooks {
    /// Settings → Notifications → Push and Mentions (the user's Mattermost notify props).
    public static var makeNotificationPreferencesController: ((AccountContext) -> ViewController)?
    /// Settings → About Relay → Diagnostics (Phase 4G: diagnostic logs, MetricKit reports, the export).
    public static var makeDiagnosticsController: ((AccountContext) -> ViewController)?
    /// 4H: the server an account is on (by the account's own peer id), shown under the user's name in the account
    /// switcher and the Settings account list, so the same user on two servers can be told apart.
    public static var accountServerLabel: ((EnginePeer.Id) -> String?)?
    /// Agent control (docs/relay-agent-control.md): runs a `ui_*` command from a bot on the app (settings, screen,
    /// navigation). Installed by TelegramUI (`RelayAgentControl.install`); the answer is the result's JSON object.
    public static var agentControl: ((AccountContext, RelayAgentControlRequest) async -> [String: Any])?
    /// Settings → Home Screen Widgets (docs/relay-home-widgets.md): the bots' home cards; set by TelegramUI.
    public static var makeHomeWidgetsController: ((AccountContext) -> ViewController)?
}

/// One agent-control command as the app runs it.
public struct RelayAgentControlRequest {
    public let id: String
    public let action: String
    public let args: [String: Any]
    public let botUserId: String
    public let botUsername: String
    public let botDisplayName: String
    /// The bot's DM with the person (the plugin allows agent control only there).
    public let channelId: String
    public let receivedAt: Date

    public init(id: String, action: String, args: [String: Any], botUserId: String, botUsername: String, botDisplayName: String, channelId: String, receivedAt: Date) {
        self.id = id
        self.action = action
        self.args = args
        self.botUserId = botUserId
        self.botUsername = botUsername
        self.botDisplayName = botDisplayName
        self.channelId = channelId
        self.receivedAt = receivedAt
    }
}
