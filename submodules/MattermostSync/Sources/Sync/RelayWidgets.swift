import Foundation
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// Telegram-format widgets in posts (docs/relay-telegram-widgets.md, §3): what the chat's widget bubble needs from the
/// account's Mattermost session. The widget's own bridge (RelayTGWidgetKit) stays free of Mattermost.
public enum RelayWidgetQueryOutcome: Equatable {
    case answered(String?)
    case timeout
    case rateLimited
    case failed(String)
}

extension MattermostSync {
    /// The account's own Mattermost user: the widget's `viewer` (`id` from `RelayWidgetProps.viewerId`).
    public static func relayWidgetViewer(accountId: AccountRecordId) -> (userId: String, username: String)? {
        guard let sync = self.sync(accountId: accountId) else {
            return nil
        }
        let userId = sync.ownUserId
        if userId.isEmpty {
            return nil
        }
        return (userId, sync.ownUsername)
    }

    /// A post's widget as the server has it now (`widget_report`): its props, author and channel; nil when the post
    /// is unknown to this account or carries no widget.
    public static func relayWidgetPost(accountId: AccountRecordId, postId: String) async -> (props: RelayWidgetProps, authorId: String, authorIsBot: Bool, channelId: String, caption: String)? {
        guard let sync = self.sync(accountId: accountId), let post = try? await sync.client.post(id: postId), let props = RelayWidgetProps(propsValue: post.props[RelayWidgetProps.propsKey]?.foundationObject) else {
            return nil
        }
        let isBot = sync.state.with { $0.users[post.userId]?.isBot ?? false }
        return (props, post.userId, isBot, post.channelId, post.message)
    }

    /// One `TelegramWidget.request` of a post's widget (§3.5): `POST /v2/widget-queries?wait=15`, then
    /// `GET /v2/widget-queries/{id}?wait=15` until it ends; a network failure repeats the same request until the
    /// query's 15 s plus a grace. `completion` once, on any thread; the returned closure cancels (nothing is completed).
    public static func relayWidgetQuery(accountId: AccountRecordId, postId: String, data: String, completion: @escaping (RelayWidgetQueryOutcome) -> Void) -> () -> Void {
        let id = UUID().uuidString.lowercased()
        let task = Task {
            let deadline = Date().addingTimeInterval(25.0)
            let body = try? JSONSerialization.data(withJSONObject: ["id": id, "post_id": postId, "data": data])
            // The same id again is the query's state (the plugin never runs it twice): a POST lost to the network is
            // sent again, then the query is read with GET.
            var created = false
            var answer = await self.agentBrowserRequest(accountId: accountId, method: "POST", path: "v2/widget-queries?wait=15", body: body, timeout: 20.0)
            while !Task.isCancelled {
                if let (status, responseBody) = answer {
                    // Created only when the plugin answered for the query (200, 202): after a 5xx (a 503 while the
                    // plugin restarts) the same POST is sent again, never a GET of a query that may not exist.
                    if status == 200 || status == 202 {
                        created = true
                    }
                    let object = (try? JSONSerialization.jsonObject(with: responseBody)) as? [String: Any] ?? [:]
                    switch status {
                    case 200:
                        let state = object["state"] as? String
                        // A bot's failed answer is `done` with `ok: false` (`agent_error`, `invalid_answer`).
                        if state == "done", (object["ok"] as? Bool) != false {
                            let result = (object["result"] as? [String: Any])?["result"] as? String
                            completion(.answered(result))
                        } else if (object["error"] as? String) == "timeout" {
                            completion(.timeout)
                        } else {
                            completion(.failed((object["error"] as? String) ?? state ?? "failed"))
                        }
                        return
                    case 202:
                        break
                    case 429:
                        completion(.rateLimited)
                        return
                    case 400 ..< 500:
                        completion(.failed((object["error"] as? String) ?? "http \(status)"))
                        return
                    default:
                        if Date() > deadline {
                            completion(.failed("http \(status)"))
                            return
                        }
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                } else {
                    if Date() > deadline {
                        completion(.failed("network"))
                        return
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                if Task.isCancelled {
                    return
                }
                if created {
                    answer = await self.agentBrowserRequest(accountId: accountId, method: "GET", path: "v2/widget-queries/\(id)?wait=15", body: nil, timeout: 20.0)
                } else {
                    answer = await self.agentBrowserRequest(accountId: accountId, method: "POST", path: "v2/widget-queries?wait=15", body: body, timeout: 20.0)
                }
            }
        }
        return {
            task.cancel()
        }
    }
}
