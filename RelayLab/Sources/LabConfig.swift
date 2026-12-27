import Foundation
import Security
import RelayAppsCore

/// Where the Lab's apps come from.
enum LabMode: String, CaseIterable {
    /// Apps served from a local folder (RelayLab/MockApps): no server.
    case mock
    /// A real session through MattermostKit against the org.relaychat.browser plugin (mmdev by default).
    case server

    var title: String {
        switch self {
        case .mock: return "Mock"
        case .server: return "Server"
        }
    }
}

/// The Lab's settings. Launch environment (with `xcrun simctl launch`, prefix each with `SIMCTL_CHILD_`):
/// - `RELAYLAB_MODE=mock|server` (kept for later launches);
/// - `RELAYLAB_SERVER` (default `http://127.0.0.1:8065`, mmdev), `RELAYLAB_TOKEN` (a personal access token of the
///   Lab's own user, stored in the Lab's keychain, never logged);
/// - `RELAYLAB_ALLOW_PRODUCTION=1`: needed on every launch for a server that is not on this Mac or the local network.
///   Production is off by default;
/// - `RELAYLAB_AGENT_USER` (default `dave`, kept): the only user whose browser commands the Lab runs. The plugin
///   sends a command to its target user's clients; this keeps the Lab from claiming one meant for Relay's user;
/// - `RELAYLAB_MORPH_SLOW=10`: the morph ten times slower;
/// - `RELAYLAB_MOCK_DIR`: the mock apps' folder (default: the repo's RelayLab/MockApps when it is readable, which it is
///   on the simulator, else the copy in the app bundle).
enum LabConfig {
    static let defaultServer = "http://127.0.0.1:8065"
    private static let modeKey = "lab.mode"
    private static let serverKey = "lab.server"
    private static let agentUserKey = "lab.agentUser"
    private static let environment = ProcessInfo.processInfo.environment

    /// Reads the launch environment once: a mode, server or token passed in is kept.
    static func load() {
        if let raw = self.environment["RELAYLAB_MODE"], let mode = LabMode(rawValue: raw) {
            UserDefaults.standard.set(mode.rawValue, forKey: self.modeKey)
        }
        if let server = self.environment["RELAYLAB_SERVER"], !server.isEmpty {
            UserDefaults.standard.set(server, forKey: self.serverKey)
        }
        if let token = self.environment["RELAYLAB_TOKEN"], !token.isEmpty {
            let status = LabKeychain.set(token, account: self.server)
            self.tokenStoreStatus = status == errSecSuccess ? nil : status
        }
        if let user = self.environment["RELAYLAB_AGENT_USER"], !user.isEmpty {
            UserDefaults.standard.set(user, forKey: self.agentUserKey)
        }
        if let raw = self.environment["RELAYLAB_MORPH_SLOW"], let factor = Double(raw) {
            // As Relay's debug remote `apps do=morph-slow`: slows the tile ↔ app morph (frames can be captured).
            RelayAppMorph.slowFactor = max(0.1, min(40.0, factor))
        }
        self.ensureDeviceId()
    }

    static var mode: LabMode {
        get { return UserDefaults.standard.string(forKey: self.modeKey).flatMap(LabMode.init(rawValue:)) ?? .mock }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: self.modeKey) }
    }

    /// The username whose browser commands the Lab runs (the Lab's own mmdev user).
    static var agentUser: String {
        return UserDefaults.standard.string(forKey: self.agentUserKey) ?? "dave"
    }

    static var server: String {
        return UserDefaults.standard.string(forKey: self.serverKey) ?? self.defaultServer
    }

    /// Why the launch's token could not be kept (an OSStatus), nil when it was or none was passed.
    static private(set) var tokenStoreStatus: OSStatus?

    static var token: String? {
        return LabKeychain.get(account: self.server)
    }

    /// A server on this Mac or the local network (mmdev); anything else counts as production.
    static func isLocal(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4 {
            return parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16 ... 31).contains(parts[1]))
        }
        return false
    }

    /// The server URL the Lab may use, or why not.
    static func serverURL() -> Result<URL, LabError> {
        guard let url = URL(string: self.server), url.scheme == "http" || url.scheme == "https" else {
            return .failure(LabError("RELAYLAB_SERVER is not an http(s) URL: \(self.server)"))
        }
        if !self.isLocal(url) && self.environment["RELAYLAB_ALLOW_PRODUCTION"] != "1" {
            return .failure(LabError("\(url.host ?? "") is not a local server. Production is off: launch with RELAYLAB_ALLOW_PRODUCTION=1 to use it."))
        }
        return .success(url)
    }

    /// The mock apps' folder: RELAYLAB_MOCK_DIR, else the repo's (live: edits show up at once), else the bundle's copy.
    static func mockFolder() -> (url: URL, live: Bool) {
        if let raw = self.environment["RELAYLAB_MOCK_DIR"], !raw.isEmpty {
            return (URL(fileURLWithPath: raw, isDirectory: true), true)
        }
        // This file is RelayLab/Sources/LabConfig.swift: the folder is RelayLab/MockApps.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("MockApps", isDirectory: true)
        if FileManager.default.isReadableFile(atPath: repo.path) {
            return (repo, true)
        }
        return (Bundle.main.bundleURL.appendingPathComponent("MockApps", isDirectory: true), false)
    }

    /// The Lab's own device id for the plugin (presence, later the command claims): never Relay's.
    static var deviceId: String {
        return UserDefaults.standard.string(forKey: "relayAgentBrowser.deviceId") ?? ""
    }

    private static func ensureDeviceId() {
        // RelayAppsCore reads this key (RelayAppAgent's presence). The Lab is its own app, so its own defaults.
        if UserDefaults.standard.string(forKey: "relayAgentBrowser.deviceId") == nil {
            UserDefaults.standard.set("relaylab-" + UUID().uuidString.lowercased(), forKey: "relayAgentBrowser.deviceId")
        }
    }
}

struct LabError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// The token in the Lab's keychain (per server).
enum LabKeychain {
    private static let service = "org.relaychat.RelayLab.token"

    @discardableResult
    static func set(_ value: String, account: String) -> OSStatus {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: self.service, kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(add as CFDictionary, nil)
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: self.service, kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
