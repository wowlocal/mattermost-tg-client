import Foundation
import UIKit
import SwiftSignalKit
import MessageWidget
import RelayAgentBrowser
import RelayAgentSession
import MattermostSync
import MattermostSyncCore
import WidgetCoreValues
import RelayTGWidgetKit
import ChatMessageWidgetBubbleContentNode
import RelayAppsCore

/// `widget_report {post_id, wait_ms?}` (docs/relay-telegram-widgets.md, §3.7): how a Telegram-format widget the bot
/// posted runs on the person's phone, so the bot fixes what does not render. The widget is booted off screen from the
/// post as the server has it now (its HTML and state), at a phone bubble's width; a bubble showing it now adds its own
/// state (live, height, the bridge's log).
extension RelayAgentBrowserCoordinator {
    public func widgetReport(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        guard let postId = command.string("post_id"), !postId.isEmpty else {
            return .failure("bad_args", "widget_report needs post_id")
        }
        guard let context = self.context else {
            return .failure("unavailable", "no account")
        }
        guard let post = await MattermostSync.relayWidgetPost(accountId: context.account.id, postId: postId) else {
            return .failure("not_widget", "this account cannot read post \(postId), or it carries no relay_widget")
        }
        guard post.authorIsBot else {
            return .failure("not_widget", "only a bot's post is drawn as a widget")
        }
        // Only the bot that posted the widget gets its report: another bot in the channel may neither boot a post's
        // HTML in Relay nor read how it runs.
        guard post.authorId == command.botUserId else {
            return .failure("not_author", "only the bot that posted the widget gets its report")
        }
        let account = "\(context.account.id.int64)"
        guard RelayTGWidgetServerConfig.shared.renders(account: account, bot: post.authorId) else {
            return .failure("widgets_disabled", "the server turned widgets off, or this bot is not one of its widget bots")
        }
        let wait = min(max(command.double("wait_ms") ?? 600.0, 100.0), 5000.0) / 1000.0
        let state = MessageWidgetState(chatData: post.props.chatData.map { Data($0.utf8) }, publicData: post.props.publicData.map { Data($0.utf8) })
        // A phone bubble's width: the screen less the bubble's margins.
        let width = min(max(200.0, (UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.bounds.width }.first ?? 402.0) - 55.0), 600.0)
        var report = await RelayTGWidgetProbe.run(source: post.props.html, state: state, width: width, settle: wait, sentinelKey: "post:" + postId)
        if var shown = ChatMessageWidgetBubbleContentNode.debugState().first(where: { ($0["post_id"] as? String) == postId }) {
            #if !DEBUG
            // The bridge's log (requests and answers) is the DEBUG remote's, never the bot's.
            shown["bridge"] = nil
            #endif
            report["on_screen"] = shown
        }
        let running = report["running"] as? Bool ?? false
        let height = (report["height"] as? Double).map { "\(Int($0)) pt high" } ?? "no height yet"
        var outcome = running ? "the widget runs on the person's phone: \(height) at \(Int(width)) pt wide" : "the widget does not run on the person's phone"
        if let stopped = report["stopped"] as? String {
            outcome += "; stopped: \(stopped)"
        }
        if let error = report["error"] as? String {
            outcome += "; error: \(error)"
        }
        if let diagnostics = report["diagnostics"] as? [String], !diagnostics.isEmpty {
            outcome += "; \(diagnostics.count) diagnostic\(diagnostics.count == 1 ? "" : "s") (refused CSS or calls: see widget.diagnostics)"
        }
        var result = AgentBrowserResult(ok: running, outcome: outcome, error: running ? nil : "widget_failed")
        result.extra = ["widget": report]
        return result
    }
}

/// `chat_widget_snapshot {post_id, theme?, width?}` (docs/relay-widget-snapshot.md): the post's widget booted off screen
/// with its current state, at a bubble's width, in light and/or dark, and drawn straight from Telegram's runtime
/// (`documentImage`: no view, no window), each on a bubble of its theme. Only the post's author; nothing is shown.
extension RelayAgentBrowserCoordinator {
    public var runsChatWidgetSnapshots: Bool {
        return true
    }

    /// An incoming bubble's palette in a stock light or dark theme (the snapshot does not follow the person's theme
    /// colours, only light or dark).
    static func snapshotPalette(dark: Bool) -> RelayTGWidgetPalette {
        if dark {
            let accent = UIColor(red: 0.243, green: 0.533, blue: 0.969, alpha: 1.0)
            return RelayTGWidgetPalette(dark: true, background: UIColor(red: 0.149, green: 0.149, blue: 0.157, alpha: 1.0), text: .white, secondaryText: UIColor(red: 0.553, green: 0.557, blue: 0.576, alpha: 1.0), link: accent, accent: accent, button: accent, buttonText: .white, destructive: UIColor(red: 1.0, green: 0.271, blue: 0.227, alpha: 1.0))
        }
        let accent = UIColor(red: 0.0, green: 0.478, blue: 1.0, alpha: 1.0)
        return RelayTGWidgetPalette(dark: false, background: .white, text: .black, secondaryText: UIColor(red: 0.557, green: 0.557, blue: 0.576, alpha: 1.0), link: accent, accent: accent, button: accent, buttonText: .white, destructive: UIColor(red: 1.0, green: 0.231, blue: 0.188, alpha: 1.0))
    }

    public func chatWidgetSnapshot(_ command: AgentBrowserCommand) async -> AgentBrowserResult {
        guard let postId = command.string("post_id"), !postId.isEmpty else {
            return .failure("bad_args", "chat_widget_snapshot needs post_id")
        }
        guard let context = self.context else {
            return .failure("unavailable", "no account")
        }
        guard let post = await MattermostSync.relayWidgetPost(accountId: context.account.id, postId: postId) else {
            return .failure("not_widget", "this account cannot read post \(postId), or it carries no relay_widget")
        }
        guard post.authorIsBot, post.authorId == command.botUserId else {
            return .failure("not_author", "only the bot that posted the widget gets its snapshot")
        }
        let account = "\(context.account.id.int64)"
        guard RelayTGWidgetServerConfig.shared.renders(account: account, bot: post.authorId) else {
            return .failure("widgets_disabled", "the server turned widgets off, or this bot is not one of its widget bots")
        }
        let darks: [Bool]
        switch (command.string("theme") ?? "both").lowercased() {
        case "light":
            darks = [false]
        case "dark":
            darks = [true]
        case "both", "":
            darks = [false, true]
        default:
            return .failure("bad_args", "theme is light, dark or both")
        }
        let screenWidth = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.bounds.width }.first ?? 402.0
        let width = CGFloat(min(max(command.double("width") ?? Double(screenWidth - 55.0), 200.0), 600.0))
        let state = MessageWidgetState(chatData: post.props.chatData.map { Data($0.utf8) }, publicData: post.props.publicData.map { Data($0.utf8) })
        let sentinelKey = "post:" + postId
        if RelayTGWidgetSentinel.shared.isDisabled(key: sentinelKey) {
            return .failure("widget_failed", "this widget was turned off on the device after it crashed Relay")
        }
        RelayTGWidgets.bootstrap()
        var columns: [RelaySnapshotSheet.Column] = []
        var reports: [[String: Any]] = []
        for dark in darks {
            let palette = RelayAgentBrowserCoordinator.snapshotPalette(dark: dark)
            let started = CACurrentMediaTime()
            var report: [String: Any] = ["theme": dark ? "dark" : "light", "width": Double(width), "rendered_by": "telegram"]
            RelayTGWidgetSentinel.shared.willBoot(key: sentinelKey)
            guard let instance = MessageWidgetInstance(source: post.props.html, theme: palette.theme, stoppedLabel: RelayTGWidgets.stoppedLabel, maxMessageLength: RelayTGWidgets.maxMessageLength, locale: RelayTGWidgets.locale, context: MessageWidgetContext(), state: state) else {
                RelayTGWidgetSentinel.shared.didReport(key: sentinelKey)
                report["running"] = false
                report["error"] = "the runtime made no widget"
                reports.append(report)
                columns.append(RelaySnapshotSheet.Column(dark: dark, cells: [RelaySnapshotSheet.Cell(image: nil, size: CGSize(width: width, height: 80.0), label: "chat widget", card: .bubble(palette.background))]))
                continue
            }
            _ = instance.layoutPainted(width: width, timeout: 1.0)
            RelayTGWidgetSentinel.shared.didReport(key: sentinelKey)
            try? await Task.sleep(nanoseconds: 400_000_000)
            // As the probe: the second pass waits only for the size (layoutPainted may hold main for its timeout).
            _ = instance.layout(width: width)
            let reported = instance.reportedHeight
            let anchor = CGFloat(post.props.height)
            let height = min(max(reported ?? (anchor > 0 ? anchor : MessageWidgetInstance.placeholderHeight), 50.0), 600.0)
            let image = instance.documentImage(rect: CGRect(x: 0.0, y: 0.0, width: width, height: height), scale: 2.0).map { UIImage(cgImage: $0, scale: 2.0, orientation: .up) }
            report["boot_ms"] = Int((CACurrentMediaTime() - started) * 1000.0)
            report["running"] = !instance.failedToStart && instance.deadReason == nil
            report["height"] = reported.map { Double($0) } ?? NSNull()
            report["clipped"] = (reported ?? 0.0) > 600.0
            if let reason = instance.deadReason {
                report["stopped"] = reason
            }
            if let error = instance.lastError {
                report["error"] = error
            }
            let diagnostics = instance.diagnostics.suffix(30).map { "\($0.kind): \($0.detail)" }
            if !diagnostics.isEmpty {
                report["diagnostics"] = diagnostics
            }
            if image == nil || RelaySnapshotSheet.looksBlank(image) {
                report["blank"] = true
            }
            instance.destroy()
            reports.append(report)
            columns.append(RelaySnapshotSheet.Column(dark: dark, cells: [RelaySnapshotSheet.Cell(image: image, size: CGSize(width: width, height: height), label: "chat widget · \(Int(width))×\(Int(height))", card: .bubble(palette.background))]))
        }
        guard let sheet = RelaySnapshotSheet.compose(columns, maxPixels: 1800.0, maxScale: 2.0) else {
            return .failure("render_failed", "the snapshot could not be drawn")
        }
        var widget = reports.first ?? [:]
        if reports.count > 1 {
            widget["theme"] = "both"
            widget["running"] = reports.allSatisfy { ($0["running"] as? Bool) ?? false }
            let diagnostics = Array(Set(reports.flatMap { $0["diagnostics"] as? [String] ?? [] })).sorted()
            if !diagnostics.isEmpty {
                widget["diagnostics"] = diagnostics
            }
        }
        let running = (widget["running"] as? Bool) ?? false
        let height = (widget["height"] as? Double).map { "\(Int($0)) pt high" } ?? "no height yet"
        var result = AgentBrowserResult(ok: running, outcome: running ? "rendered the chat widget offscreen (nothing shown on the person's screen): \(height) at \(Int(width)) pt wide" : "the chat widget does not run: \(widget["stopped"] ?? widget["error"] ?? "unknown")", error: running ? nil : "widget_failed")
        result.imageJPEG = sheet.png
        result.imageMIME = "image/png"
        result.extra = ["widget": widget, "post_id": postId, "image_size": [Int(sheet.pixels.width), Int(sheet.pixels.height)]]
        return result
    }
}

extension RelayAgentBrowserCoordinator {
    /// The server's widget settings (`/v2/config` `widgets_enabled`, the kill switch, and `widget_bots`, the allowlist;
    /// docs/relay-telegram-widgets.md §3.6): read at launch, on every WebSocket hello and on every return to the
    /// foreground, kept per account. Off shows every widget's caption only. A plugin without the fields leaves widgets
    /// on, for every bot.
    func installWidgetConfig() {
        let accountId = self.accountId
        let refresh: () -> Void = {
            _ = Task { @MainActor in
                guard let response = await MattermostSync.agentBrowserRequest(accountId: accountId, method: "GET", path: "v2/config", body: nil, timeout: 10.0), response.status == 200, let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] else {
                    RelayTGWidgets.note("config: no answer")
                    return
                }
                // Per account and kept on disk (RelayTGWidgetServerConfig): a launch starts from the last answer,
                // and another account's server never switches this one's widgets.
                let settings = RelayWidgetServerSettings(config: object)
                RelayTGWidgetServerConfig.shared.update(account: "\(accountId.int64)", settings: settings)
                RelayTGWidgets.note("config: widgets_enabled \(settings.enabled), widget_bots \(settings.bots.map { "\($0.count)" } ?? "all")")
            }
        }
        RelayTGWidgets.note("config: installed")
        refresh()
        // And whenever Relay comes to the foreground (a resumed WebSocket sends no hello).
        self.widgetConfigObserver = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main, using: { _ in
            refresh()
        })
        self.widgetConfigDisposable = (MattermostSync.agentBrowserEvents(accountId: accountId)
        |> deliverOnMainQueue).start(next: { event in
            if event.name == "hello" {
                RelayTGWidgets.note("hello")
                refresh()
            }
        })
    }
}
