import Foundation
import UIKit
import Display
import AccountContext
import TelegramCore
import MattermostUI
import MessageWidget
import WidgetCoreValues
import RelayTGWidgetKit
import ChatMessageWidgetBubbleContentNode
import RelayApps

// MATTERMOST: debug only. Telegram-format widgets in posts (docs/relay-telegram-widgets.md), through the debug remote
// (`tools/relay-remote.py <udid> tgwidget do=…`):
// - `do=state`: every widget bubble laid out now (post, live, reported height, applied update_at, frame, visible,
//   failed_to_start, the bridge's log), the engine, the kill switch and the sentinel's disabled keys;
// - `do=corpus` (`dir`: a corpus folder under the app's bundle or an absolute path; `width`, default 360; `limit`):
//   boots every `.html` there on this build (iOS, QuickJS) off screen, one at a time, and reports each one's height,
//   whether it started and its stop reason (the in-app corpus boot of §6);
// - `do=sentinel-clear key=post:<id>`: enables a widget the sentinel disabled.
#if DEBUG
extension TelegramRootController {
    func relayDebugInstallTGWidgetCommands() {
        let previous = MattermostDebugChatCommands.handler
        MattermostDebugChatCommands.handler = { [weak self] action, command, completion in
            if action == "tgwidget", let self {
                self.relayDebugRunTGWidgetCommand(command: command, completion: completion)
                return true
            }
            return previous?(action, command, completion) ?? false
        }
    }

    private func relayDebugRunTGWidgetCommand(command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        RelayTGWidgets.bootstrap()
        switch command["do"] as? String ?? "state" {
        case "state":
            let account = self.chatListController.map { "\($0.context.account.id.int64)" } ?? ""
            completion(true, nil, [
                "widgets": ChatMessageWidgetBubbleContentNode.debugState(),
                "engine": "\(MessageWidgetEngine.appEngine)",
                // The server's switch for this account (kept per account and on disk, §3.6).
                "kill_switch": !RelayTGWidgetServerConfig.shared.isEnabled(account: account),
                "widget_bots": RelayTGWidgetServerConfig.shared.settings(account: account).bots ?? NSNull(),
                "sentinel_disabled": RelayTGWidgetSentinel.shared.disabledKeys,
                "sentinel_strikes": RelayTGWidgetSentinel.shared.strikes,
                "notes": RelayTGWidgets.debugNotes,
                // The last widget, card or app link opened and how (docs/relay-inline-widgets.md, "Links").
                "last_link": MainActor.assumeIsolated { RelayLinkOpener.last },
            ])
        case "sentinel-clear":
            if let key = command["key"] as? String {
                RelayTGWidgetSentinel.shared.enable(key: key)
            }
            completion(true, nil, ["sentinel_disabled": RelayTGWidgetSentinel.shared.disabledKeys])
        case "corpus":
            let width = (command["width"] as? String).flatMap(Double.init).map { CGFloat($0) } ?? 360.0
            let limit = (command["limit"] as? String).flatMap(Int.init) ?? 1000
            guard let dir = command["dir"] as? String else {
                completion(false, "dir is required", [:])
                return
            }
            let url = dir.hasPrefix("/") ? URL(fileURLWithPath: dir) : Bundle.main.bundleURL.appendingPathComponent(dir)
            // Every .html under the folder (the corpus groups widgets in subfolders).
            var found: [URL] = []
            if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) {
                for case let file as URL in enumerator where file.pathExtension == "html" {
                    found.append(file)
                }
            }
            let files = found.sorted { $0.path < $1.path }.prefix(limit)
            var rows: [[String: Any]] = []
            var index = 0
            func next() {
                guard index < files.count else {
                    let failed = rows.filter { ($0["ok"] as? Bool) != true }.count
                    completion(true, nil, ["count": rows.count, "failed": failed, "results": rows])
                    return
                }
                let file = files[files.index(files.startIndex, offsetBy: index)]
                index += 1
                guard let source = try? String(contentsOf: file, encoding: .utf8) else {
                    rows.append(["file": file.lastPathComponent, "ok": false, "error": "unreadable"])
                    next()
                    return
                }
                let started = CACurrentMediaTime()
                guard let instance = MessageWidgetInstance(source: source, theme: MessageWidgetTheme.light, stoppedLabel: "stopped", maxMessageLength: 4096) else {
                    rows.append(["file": file.lastPathComponent, "ok": false, "error": "no instance"])
                    next()
                    return
                }
                _ = instance.layoutPainted(width: width, timeout: 1.0)
                // Let its timers and first frames run for a moment, then read it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    var row: [String: Any] = ["file": file.path.replacingOccurrences(of: url.path + "/", with: ""), "ms": Int((CACurrentMediaTime() - started) * 1000.0)]
                    row["height"] = instance.reportedHeight.map { Double($0) } ?? NSNull()
                    row["failed_to_start"] = instance.failedToStart
                    if let reason = instance.deadReason {
                        row["stopped"] = reason
                    }
                    if let error = instance.lastError {
                        row["error"] = error
                    }
                    row["ok"] = !instance.failedToStart && instance.reportedHeight != nil
                    instance.destroy()
                    rows.append(row)
                    next()
                }
            }
            next()
        default:
            completion(false, "do is state, corpus or sentinel-clear", [:])
        }
    }
}
#endif
