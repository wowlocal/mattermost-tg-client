import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// Relay Agent Browser (`docs/relay-agent-browser.md`): the `org.relaychat.browser` plugin's WebSocket events of an
/// account, and the plugin requests that answer them. Decoding and the browser itself live in RelayAgentBrowser and
/// TelegramUI; this keeps MattermostSync free of WebKit.
public struct MattermostAgentBrowserEvent {
    /// The full event name (`custom_org.relaychat.browser_command`, `…_resolved`), or `hello` (the WebSocket
    /// connected: bot apps pull then).
    public let name: String
    /// The event's `data` object as JSON.
    public let data: Data
}

extension MattermostSync {
    static let agentBrowserPrefix = "custom_org.relaychat.browser_"
    private static let agentBrowserPipes = MMLocked<[AccountRecordId: ValuePipe<MattermostAgentBrowserEvent>]>([:])

    static func agentBrowserPipe(accountId: AccountRecordId) -> ValuePipe<MattermostAgentBrowserEvent> {
        return self.agentBrowserPipes.with { pipes in
            if let pipe = pipes[accountId] {
                return pipe
            }
            let pipe = ValuePipe<MattermostAgentBrowserEvent>()
            pipes[accountId] = pipe
            return pipe
        }
    }

    /// The plugin's events for an account, whether or not the sync has bootstrapped. Delivered on the sync's tasks.
    public static func agentBrowserEvents(accountId: AccountRecordId) -> Signal<MattermostAgentBrowserEvent, NoError> {
        return self.agentBrowserPipe(accountId: accountId).signal()
    }

    /// `POST /plugins/org.relaychat.browser/v1/<path>` with the account's session; the HTTP status, nil when the
    /// request could not be made.
    public static func agentBrowserPost(accountId: AccountRecordId, path: String, body: Data?) async -> Int? {
        return await self.agentBrowserRequest(accountId: accountId, method: "POST", path: "v1/" + path, body: body)?.status
    }

    /// A request to the plugin (`/plugins/org.relaychat.browser/<path>`, path with its version and query, e.g.
    /// `v2/commands/<id>/ack`) with the account's session: the HTTP status and body, nil when the request could not
    /// be made (no session, the network). Contract v2 never holds a request long, so `timeout` stays short.
    public static func agentBrowserRequest(accountId: AccountRecordId, method: String, path: String, body: Data?, timeout: TimeInterval = 20.0) async -> (status: Int, body: Data)? {
        guard let client = self.sync(accountId: accountId)?.client, let token = client.token, !token.isEmpty,
              let url = URL(string: client.serverURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/plugins/org.relaychat.browser/" + path) else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await MattermostURLSession.current.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else {
                return nil
            }
            return (status, data)
        } catch {
            let verb = path.split(separator: "?").first?.split(separator: "/").last ?? ""
            MMLog.log("agent browser: \(verb) failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Browsing context (`docs/relay-agent-browser.md`, "Browsing context"): what the person was looking at in Relay
    /// (the browser's page, the pages before it, the bot app they used), as the JSON object Relay attaches to a post
    /// the person sends in a DM with a bot (`props.relay_context`). Called with the account, the DM's channel id, the
    /// post's thread root ("" for none) and the DM's bot's user id (nil when unknown) while the post is built (on the
    /// Postbox queue, so it must not touch UIKit); nil attaches nothing (nothing changed since the last post that carried
    /// it in that thread). Set by the app (RelayAgentSessionRelay's coordinator).
    public static var relayContextProvider: ((_ accountId: AccountRecordId, _ channelId: String, _ rootId: String, _ botUserId: String?) -> Data?)? {
        get { return self.relayContextProviderBox.with { $0 } }
        set { self.relayContextProviderBox.with { $0 = newValue } }
    }
    private static let relayContextProviderBox = MMLocked<((AccountRecordId, String, String, String?) -> Data?)?>(nil)

    /// The props key of the browsing context.
    public static let relayContextPropsKey = "relay_context"

    /// Agent control (docs/relay-agent-control.md, decision 2): this device's id for the agent's command channel, put on
    /// every post the person sends to a bot (`props.relay_device`) so the bot's agent-control commands come back to the
    /// device the person asked from. Set by the app; called on the Postbox queue.
    public static var relayDeviceIdProvider: ((_ accountId: AccountRecordId) -> String?)? {
        get { return self.relayDeviceIdProviderBox.with { $0 } }
        set { self.relayDeviceIdProviderBox.with { $0 = newValue } }
    }
    private static let relayDeviceIdProviderBox = MMLocked<((AccountRecordId) -> String?)?>(nil)

    /// Agent control: the screen a message to a bot was written over (the agent's sheet), as a JSON object for
    /// `props.relay_screen`; nil for a message written in the DM itself. Called with the account, the channel and the
    /// thread root on the Postbox queue (a locked snapshot, never UIKit).
    public static var relayScreenProvider: ((_ accountId: AccountRecordId, _ channelId: String, _ rootId: String) -> Data?)? {
        get { return self.relayScreenProviderBox.with { $0 } }
        set { self.relayScreenProviderBox.with { $0 = newValue } }
    }
    private static let relayScreenProviderBox = MMLocked<((AccountRecordId, String, String) -> Data?)?>(nil)

    #if DEBUG
    /// Drops the account's WebSocket and connects again at once (with resume), as a network change would: the
    /// durability tests' forced reconnect. False when the account has no socket.
    public static func agentBrowserReconnectWebSocket(accountId: AccountRecordId) async -> Bool {
        guard let socket = self.sync(accountId: accountId)?.socket else {
            return false
        }
        await socket.reconnectNow()
        return true
    }
    #endif
}

extension MattermostAccountSync {
    static func isAgentBrowserEvent(_ name: String) -> Bool {
        return name.hasPrefix(MattermostSync.agentBrowserPrefix)
    }

    /// Handled before the bootstrap guard of `handleEvent`, like the calls plugin's events.
    func handleAgentBrowserEvent(_ event: WebSocketEvent) {
        if event.event == MattermostAccountSync.topicTitleEvent {
            // Bot topics: a topic was named (BotTopicsSync.swift).
            self.addTask(Task { [weak self] in
                await self?.applyTopicTitleEvent(event)
            })
            return
        }
        guard let data = try? JSONEncoder().encode(event.data) else {
            return
        }
        MattermostSync.agentBrowserPipe(accountId: self.account.id).putNext(MattermostAgentBrowserEvent(name: event.event, data: data))
    }
}
