import Foundation
import MattermostKit
import RelayAppsCore
import RelayAgentBrowser
import RelayAgentSession

/// The plugin through the Lab's own Mattermost session: `/plugins/org.relaychat.browser/<path>` with the token, as
/// Relay's `MattermostSync.agentBrowserRequest` sends it.
final class LabPluginTransport: RelayPluginTransport, @unchecked Sendable {
    let client: MattermostClient

    init(client: MattermostClient) {
        self.client = client
    }

    func request(method: String, path: String, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        guard let token = self.client.token, !token.isEmpty,
              let url = URL(string: self.client.serverURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/plugins/org.relaychat.browser/" + path) else {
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
            let (data, response) = try await self.client.session.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else {
                return nil
            }
            return (status, data)
        } catch {
            return nil
        }
    }
}

/// A real session: the Lab's user (`me`), the plugin transport and the WebSocket. The plugin's events go to the agent
/// session through `hub` (bot apps' `app_changed`, the browser commands, `hello` on a fresh connection), as Relay's
/// MattermostSync delivers them to its coordinator.
///
/// The plugin sends a command only to its target user's clients. The Lab passes commands on only when it is signed in
/// as its own agent user (`LabConfig.agentUser`, @dave by default), so it never claims a command meant for Relay's user
/// even if it is given that user's token.
@MainActor
final class LabMattermostSession {
    let serverURL: URL
    let client: MattermostClient
    let transport: LabPluginTransport
    private(set) var me: User?
    private(set) var socket: MattermostWebSocket?
    private(set) var state = "not connected"
    private(set) var events: [String] = []
    /// Commands reach the agent (the user is the Lab's agent user).
    private(set) var acceptsCommands = false
    private var tasks: [Task<Void, Never>] = []
    var onChange: (() -> Void)?

    init(serverURL: URL, token: String) {
        self.serverURL = serverURL
        self.client = MattermostClient(serverURL: serverURL, token: token, userAgent: "RelayLab/1.0")
        self.transport = LabPluginTransport(client: self.client)
    }

    /// Who the token belongs to.
    func signIn() async throws -> User {
        let me = try await self.client.me()
        self.me = me
        self.acceptsCommands = me.username.lowercased() == LabConfig.agentUser.lowercased()
        return me
    }

    /// Connects the WebSocket and sends the plugin's events to `hub`.
    func connect(hub: LabPluginEventHub) {
        let socket = self.client.makeWebSocket()
        self.socket = socket
        self.tasks.append(Task { @MainActor [weak self, weak hub] in
            for await event in socket.events() {
                guard event.event.hasPrefix("custom_org.relaychat.browser_") else { continue }
                let name = event.event.replacingOccurrences(of: "custom_org.relaychat.browser_", with: "")
                guard let self else { return }
                if event.event == AgentBrowserCommand.commandEvent, !self.acceptsCommands {
                    self.note("\(name) ignored (@\(self.me?.username ?? "?") is not the Lab's agent user @\(LabConfig.agentUser))")
                    continue
                }
                self.note(name)
                if let data = try? JSONEncoder().encode(event.data) {
                    hub?.post(AgentPluginEvent(name: event.event, data: data))
                }
            }
        })
        self.tasks.append(Task { @MainActor [weak self, weak hub] in
            for await state in socket.connectionStates() {
                switch state {
                case let .connected(info):
                    self?.state = info.resumed ? "connected (resumed)" : "connected"
                    if !info.resumed {
                        // As Relay's sync forwards the server's `hello`: bot apps pull on every fresh connection.
                        hub?.post(AgentPluginEvent(name: "hello", data: Data("{}".utf8)))
                    }
                case .connecting:
                    self?.state = "connecting"
                case .waitingToReconnect:
                    self?.state = "waiting to reconnect"
                case .disconnected:
                    self?.state = "disconnected"
                default:
                    self?.state = "\(state)"
                }
                self?.onChange?()
            }
        })
        Task {
            await socket.connect()
        }
    }

    func disconnect() {
        self.tasks.forEach { $0.cancel() }
        self.tasks.removeAll()
        if let socket = self.socket {
            Task {
                await socket.disconnect()
            }
        }
        self.socket = nil
    }

    private func note(_ text: String) {
        self.events.append(text)
        if self.events.count > 20 {
            self.events.removeFirst(self.events.count - 20)
        }
        self.onChange?()
    }
}
