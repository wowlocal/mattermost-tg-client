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
