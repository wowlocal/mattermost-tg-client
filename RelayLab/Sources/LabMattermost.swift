import Foundation
import MattermostKit
import RelayAppsCore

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

/// A real session: the Lab's user (`me`), the plugin transport and the WebSocket. The plugin's `app_changed` events
/// go to the manager, as Relay's coordinator does; a connect pulls. The Lab handles no browser commands (it never
/// acks one), so it cannot claim a command meant for Relay.
@MainActor
final class LabMattermostSession {
    let serverURL: URL
    let client: MattermostClient
    let transport: LabPluginTransport
    private(set) var me: User?
    private(set) var socket: MattermostWebSocket?
    private(set) var state = "not connected"
    private(set) var events: [String] = []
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
        return me
    }

    /// Connects the WebSocket and sends the plugin's app events to `manager`.
    func connect(manager: RelayAppsManager) {
        let socket = self.client.makeWebSocket()
        self.socket = socket
        self.tasks.append(Task { @MainActor [weak self, weak manager] in
            for await event in socket.events() {
                guard event.event.hasPrefix("custom_org.relaychat.browser_") else { continue }
                self?.note(event.event.replacingOccurrences(of: "custom_org.relaychat.browser_", with: ""))
                if event.event == AgentEventNames.appChanged, let data = try? JSONEncoder().encode(event.data) {
                    manager?.handleEvent(data: data)
                }
            }
        })
        self.tasks.append(Task { @MainActor [weak self, weak manager] in
            for await state in socket.connectionStates() {
                switch state {
                case let .connected(info):
                    self?.state = info.resumed ? "connected (resumed)" : "connected"
                    if !info.resumed {
                        manager?.pull(reason: "connected")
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
