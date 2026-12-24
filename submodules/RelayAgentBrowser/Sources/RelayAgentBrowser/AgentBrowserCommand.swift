import Foundation

/// One command of the Relay Agent Browser plugin (`infra/relay-browser`): `custom_org.relaychat.browser_command`.
public struct AgentBrowserCommand: Equatable {
    public let id: String
    public let action: String
    public let args: [String: AgentBrowserValue]
    public let botUserId: String
    public let botUsername: String
    public let botDisplayName: String
    /// Scope of progress and answers. Missing on old servers, which cannot
    /// distinguish the main conversation from a topic in the same DM.
    public struct Conversation: Hashable {
        public let channelId: String
        public let botUserId: String
        public let rootId: String

        public init(channelId: String, botUserId: String, rootId: String) {
            self.channelId = channelId
            self.botUserId = botUserId
            self.rootId = rootId
        }
    }

    public let channelId: String
    public private(set) var rootId: String?

    public var conversation: Conversation? {
        guard let rootId, !channelId.isEmpty, !botUserId.isEmpty else { return nil }
        return Conversation(channelId: channelId, botUserId: botUserId, rootId: rootId)
    }
    /// When the bot stops waiting: the server's deadline as sent, then (contract v2) the device's own clock plus
    /// the remaining time the claim returned, so the two clocks are never compared.
    public var deadline: Date
    /// The plugin's contract version (1 before plugin 0.4.0): v2 commands are claimed and answered on `/v2`.
    public let contractVersion: Int
    /// `eval` only: the server's `EvalAllowedSites` host patterns (`AgentEvalSites`); empty for other actions.
    public let evalAllowedSites: [String]
    /// What the plugin supports beyond contract v2's base (`features` in the event; plugin 0.8.2:
    /// `handover_declined`, the hand-over end state for "I can't"). Empty from older plugins.
    public let features: [String]
    /// The bot's task this command belongs to (plugin 0.9.0, docs/relay-agent-tasks.md): "" for the bot's default task
    /// (an older bot or plugin).
    public let task: String
    /// The task's short label, cleaned (one line, at most 40 characters); nil without one.
    public let taskTitle: String?
    /// The arguments that are objects or arrays (`args` keeps only scalars), each as its JSON text: e.g.
    /// relevance_snapshot's `with` (SPEC.md §8).
    public var jsonArgs: [String: String] = [:]
    /// Cloud-first (plugin 0.22.0, docs/relay-cloud-first.md): the plugin sent this command to the phone only for the
    /// person's consent (`cloud_first`): after it, the phone returns the page to the cloud; or because the cloud could
    /// not take the page (`cloud_fallback`: cloud_unavailable, cloud_full, refused, kept_on_phone, site_on_phone).
    public var cloudFirst = false
    public var cloudFallback: String?

    public init(id: String, action: String, args: [String: AgentBrowserValue], botUserId: String, botUsername: String, botDisplayName: String, channelId: String, deadline: Date, contractVersion: Int, evalAllowedSites: [String], features: [String] = [], task: String = "", taskTitle: String? = nil) {
        self.id = id
        self.action = action
        self.args = args
        self.botUserId = botUserId
        self.botUsername = botUsername
        self.botDisplayName = botDisplayName
        self.channelId = channelId
        self.deadline = deadline
        self.contractVersion = contractVersion
        self.evalAllowedSites = evalAllowedSites
        self.features = features
        self.task = AgentBrowserCommand.cleanTask(task)
        self.taskTitle = taskTitle.flatMap { AgentBrowserCommand.cleanTitle($0) }
    }

    /// A task id the plugin accepts (1–64 of `[A-Za-z0-9._:-]`), else "" (the default task).
    public static func cleanTask(_ raw: String) -> String {
        guard !raw.isEmpty, raw.count <= 64, raw.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || "._:-".unicodeScalars.contains($0) }) else {
            return ""
        }
        return raw
    }

    /// A task title as the person may see it: control and format characters removed, whitespace collapsed, at most
    /// 40 characters; nil when nothing is left.
    public static func cleanTitle(_ raw: String) -> String? {
        var kept = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                // A line break or a tab separates words.
                kept.append(" ")
            case .format, .surrogate, .privateUse, .unassigned:
                break
            default:
                kept.append(scalar)
            }
        }
        let text = String(kept).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty else {
            return nil
        }
        return String(text.prefix(40))
    }

    public static let eventPrefix = "custom_org.relaychat.browser_"
    public static let commandEvent = eventPrefix + "command"
    public static let resolvedEvent = eventPrefix + "resolved"
    /// Contract v2: the bot cancelled a command this person's device claimed.
    public static let cancelEvent = eventPrefix + "cancel"

    public static func isAgentBrowserEvent(_ name: String) -> Bool {
        return name.hasPrefix(eventPrefix)
    }

    /// `data` is the event's `data` object as JSON. `args` arrives as a JSON string.
    public static func decode(data: Data) -> AgentBrowserCommand? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String, let action = object["action"] as? String,
              let botUserId = object["bot_user_id"] as? String, let channelId = object["channel_id"] as? String else {
            return nil
        }
        var args: [String: AgentBrowserValue] = [:]
        var jsonArgs: [String: String] = [:]
        var rawArgs: Any? = object["args"]
        if let string = rawArgs as? String, let argsData = string.data(using: .utf8) {
            rawArgs = try? JSONSerialization.jsonObject(with: argsData)
        }
        if let dict = rawArgs as? [String: Any] {
            for (key, value) in dict {
                args[key] = AgentBrowserValue(value)
                if value is [Any] || value is [String: Any], let data = try? JSONSerialization.data(withJSONObject: value), let text = String(data: data, encoding: .utf8) {
                    jsonArgs[key] = text
                }
            }
        }
        let deadlineMs = (object["deadline"] as? NSNumber)?.doubleValue ?? (Date().timeIntervalSince1970 * 1000.0 + 30_000.0)
        var command = AgentBrowserCommand(
            id: id,
            action: action,
            args: args,
            botUserId: botUserId,
            botUsername: object["bot_username"] as? String ?? "",
            botDisplayName: object["bot_display_name"] as? String ?? (object["bot_username"] as? String ?? "Agent"),
            channelId: channelId,
            deadline: Date(timeIntervalSince1970: deadlineMs / 1000.0),
            contractVersion: (object["contract_version"] as? NSNumber)?.intValue ?? 1,
            evalAllowedSites: object["eval_allowed_sites"] as? [String] ?? [],
            features: object["features"] as? [String] ?? [],
            task: object["task"] as? String ?? "",
            taskTitle: object["task_title"] as? String
        )
        command.rootId = object["root_id"] as? String
        command.jsonArgs = jsonArgs
        command.cloudFirst = object["cloud_first"] as? Bool ?? false
        command.cloudFallback = (object["cloud_fallback"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(40)) }
        return command
    }

    /// `custom_org.relaychat.browser_resolved` (the command another device answered, or the bot stopped waiting
    /// for) and `…_cancel`: the command's id.
    public static func decodeResolvedId(data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object["id"] as? String
    }

    public func string(_ key: String) -> String? {
        if case let .string(value)? = self.args[key] {
            return value
        }
        return nil
    }

    public func int(_ key: String) -> Int? {
        switch self.args[key] {
        case let .number(value)?:
            return Int(value)
        case let .string(value)?:
            return Int(value.trimmingCharacters(in: CharacterSet(charactersIn: "[]@e ")))
        default:
            return nil
        }
    }

    public func bool(_ key: String) -> Bool? {
        switch self.args[key] {
        case let .bool(value)?:
            return value
        case let .number(value)?:
            return value != 0
        case let .string(value)?:
            return ["true", "1", "yes"].contains(value.lowercased())
        default:
            return nil
        }
    }

    public func double(_ key: String) -> Double? {
        if case let .number(value)? = self.args[key] {
            return value
        }
        return nil
    }
}

public enum AgentBrowserValue: Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case other

    init(_ value: Any) {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                self = .number(number.doubleValue)
            }
        } else if let string = value as? String {
            self = .string(string)
        } else {
            self = .other
        }
    }
}

/// What the client answers (`POST /v1/commands/{id}/result`). The bot's tool reads it as is.
public struct AgentBrowserResult {
    public var ok: Bool
    public var outcome: String
    public var error: String?
    public var url: String?
    public var title: String?
    /// The page as the agent reads it (`PageSnapshot.modelDescription`).
    public var observation: String?
    public var blockers: [String] = []
    public var imageJPEG: Data?
    /// The picture's type when it is not a JPEG (an offscreen snapshot's PNG).
    public var imageMIME: String?
    public var note: String?
    /// Fields of one action's own (`eval`: value, type, console, origin, approval, …), merged into the JSON.
    public var extra: [String: Any] = [:]

    public init(ok: Bool, outcome: String, error: String? = nil) {
        self.ok = ok
        self.outcome = outcome
        self.error = error
    }

    public static func failure(_ code: String, _ detail: String) -> AgentBrowserResult {
        return AgentBrowserResult(ok: false, outcome: detail, error: code)
    }

    /// Keep potentially mutable, app-specific fields on their owner's
    /// executor. Only immutable metadata and image bytes reach the encoder.
    public func deliveryBody() async -> Data {
        guard let image = self.imageJPEG else { return self.json() }
        var metadata = self
        metadata.imageJPEG = nil
        let header = metadata.json()
        let mime = self.imageMIME ?? "image/jpeg"
        return await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                guard var object = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any],
                      object["error"] as? String != "encode" else { return header }
                object["image_base64"] = image.base64EncodedString()
                object["image_mime"] = mime
                return (try? JSONSerialization.data(withJSONObject: object))
                    ?? Data("{\"ok\":false,\"error\":\"encode\"}".utf8)
            }
        }.value
    }

    public func json() -> Data {
        var object: [String: Any] = ["ok": self.ok, "outcome": self.outcome]
        if let error = self.error { object["error"] = error }
        if let url = self.url { object["url"] = url }
        if let title = self.title { object["title"] = title }
        if let observation = self.observation { object["observation"] = observation }
        if !self.blockers.isEmpty { object["blockers"] = self.blockers }
        if let image = self.imageJPEG {
            object["image_base64"] = image.base64EncodedString()
            object["image_mime"] = self.imageMIME ?? "image/jpeg"
        }
        if let note = self.note { object["note"] = note }
        for (key, value) in self.extra where object[key] == nil {
            object[key] = value
        }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{\"ok\":false,\"error\":\"encode\"}".utf8)
    }
}
