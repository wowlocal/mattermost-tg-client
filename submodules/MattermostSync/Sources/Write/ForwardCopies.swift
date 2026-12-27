import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import MattermostKit
import MattermostSyncCore

/// A forward the server copied (docs/relay-forward-copy.md): the copies' file ids by media index, and the props the post
/// carries (`relay_forward`, Relay's media markers remapped to the copies), kept from the copy until the post is created.
struct ForwardCopyResult {
    var files: [Int: String]
    var props: [String: JSONValue]
}

enum ForwardCopyLimits {
    /// Tries of one copy (no answer, 5xx, 429) before the message fails: a server error that lasts (a broken file row)
    /// must not hold the message, or the channel's send queue behind it, forever.
    static let attempts = 6
}

/// What the account's server says about `forward_copy` (`GET /v2/config`), and the copies made for messages not yet
/// posted. Per account; read on the Postbox queue too, so only locks.
private final class ForwardCopyState {
    var available: Bool?
    var checkedAt: Double = 0
    var refreshing = false
    var results: [MessageId: ForwardCopyResult] = [:]
}

private let forwardCopyStates = MMLocked<[AccountRecordId: ForwardCopyState]>([:])

extension MattermostAccountSync {
    private func withForwardCopyState<T>(_ body: (ForwardCopyState) -> T) -> T {
        return forwardCopyStates.with { states in
            let state = states[self.account.id] ?? ForwardCopyState()
            states[self.account.id] = state
            return body(state)
        }
    }

    /// Whether the server copies forwards (`forward_copy`); false until it said so. An answer older than 10 minutes is
    /// asked again in the background (a plugin installed or turned off meanwhile).
    func forwardCopyAvailable() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        let (available, stale) = self.withForwardCopyState { state -> (Bool, Bool) in
            let stale = !state.refreshing && now - state.checkedAt > 600
            return (state.available ?? false, stale)
        }
        if stale {
            self.addTask(Task { [weak self] in
                await self?.refreshForwardCopyFeature()
            })
        }
        return available
    }

    /// `GET /v2/config`: whether the plugin offers `forward_copy`. No answer keeps the last one.
    func refreshForwardCopyFeature() async {
        let start = self.withForwardCopyState { state -> Bool in
            if state.refreshing {
                return false
            }
            state.refreshing = true
            return true
        }
        guard start else {
            return
        }
        let response = await MattermostSync.agentBrowserRequest(accountId: self.account.id, method: "GET", path: "v2/config", body: nil, timeout: 10.0)
        var available: Bool?
        if let response {
            if response.status == 200, let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] {
                available = RelayForwardCopy.isAvailable(configResponse: object)
            } else if RelayForwardCopy.isUnsupported(status: response.status, body: response.body) {
                available = false
            }
        }
        self.withForwardCopyState { state in
            state.refreshing = false
            if let available {
                if state.available != available {
                    MMLog.log("forward: forward_copy \(available ? "offered" : "not offered") by the server")
                }
                state.available = available
                state.checkedAt = CFAbsoluteTimeGetCurrent()
            }
        }
    }

    /// Waits for the server's first answer about `forward_copy` (a send right after launch or login must not take the
    /// re-upload path only because the app hasn't asked yet).
    func ensureForwardCopyKnown() async {
        guard self.withForwardCopyState({ $0.available }) == nil else {
            return
        }
        await self.refreshForwardCopyFeature()
        // Another caller's request may be the one in flight: wait for it (its own timeout is 10 s).
        var waited = 0
        while self.withForwardCopyState({ $0.available == nil && $0.refreshing }), waited < 60, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 1
        }
    }

    private func setForwardCopyUnavailable() {
        self.withForwardCopyState { state in
            state.available = false
            state.checkedAt = CFAbsoluteTimeGetCurrent()
        }
    }

    /// The server's copy made for a message, if any.
    func forwardCopyResult(_ messageId: MessageId) -> ForwardCopyResult? {
        return self.withForwardCopyState { $0.results[messageId] }
    }

    /// The props a post of these messages carries from the server's copies: the first message's `relay_forward`, and
    /// the media markers of them all (`relay_videos` merged); nil when none was copied by the server.
    func forwardCopyProps(messageIds: [MessageId]) -> [String: JSONValue]? {
        let results = self.withForwardCopyState { state in messageIds.compactMap { state.results[$0] } }
        guard !results.isEmpty else {
            return nil
        }
        var props: [String: JSONValue] = [:]
        var videos: [String: JSONValue] = [:]
        for result in results {
            for (key, value) in result.props {
                if key == "relay_videos", case let .object(entries) = value {
                    videos.merge(entries, uniquingKeysWith: { first, _ in first })
                } else if props[key] == nil {
                    props[key] = value
                }
            }
        }
        if !videos.isEmpty {
            props["relay_videos"] = .object(videos)
        }
        return props
    }

    func dropForwardCopyResults(_ messageIds: [MessageId]) {
        self.withForwardCopyState { state in
            for id in messageIds {
                state.results.removeValue(forKey: id)
            }
        }
    }

    /// The Mattermost files of a forwarded message by media index (its photos' and files' `MattermostFileResource`s);
    /// nil when one of its photos or files isn't a Mattermost file (it is uploaded instead).
    func forwardedFileIds(of messageId: MessageId) async -> [Int: String]? {
        return await self.postbox.mmTransaction { transaction -> [Int: String]? in
            guard let message = transaction.getMessage(messageId) else {
                return nil
            }
            var result: [Int: String] = [:]
            for (index, media) in message.media.enumerated() {
                guard let source = UploadSource(media: media, messageId: messageId, index: index) else {
                    continue
                }
                guard let resource = source.resource as? MattermostFileResource, resource.variant == .file else {
                    return nil
                }
                result[index] = resource.fileId
            }
            return OutgoingRichText.pageMedia(of: message).isEmpty ? result : nil
        }
    }

    enum ForwardCopyOutcome {
        case copied(ForwardCopyResult)
        /// The server has no such route (an older plugin, the route off): send the message another way.
        case unsupported
    }

    /// `POST /v2/forward`: the server copies the files of `postId` that the message shows (`files`, by media index) for
    /// `channelId` and names the original. Retries what may pass later (no answer, 5xx, 429) while the message is
    /// wanted; a refusal fails the message.
    func copyForward(messageId: MessageId, postId: String, channelId: String, files: [Int: String]) async throws -> ForwardCopyOutcome {
        let ordered = files.sorted(by: { $0.key < $1.key })
        let body = try JSONSerialization.data(withJSONObject: RelayForwardCopy.requestBody(postId: postId, targetChannelId: channelId, fileIds: ordered.map { $0.value }))
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let response = await MattermostSync.agentBrowserRequest(accountId: self.account.id, method: "POST", path: RelayForwardCopy.path, body: body, timeout: 30.0)
            if let response, response.status == 200 {
                guard let object = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any], let copy = RelayForwardCopy.Copy(json: object) else {
                    MMLog.log("forward: copy of \(postId) for \(messageId): an answer without a copy")
                    throw SendFailure.notSent
                }
                var result = ForwardCopyResult(files: [:], props: [:])
                for (index, source) in ordered {
                    guard let copied = copy.fileIdMap[source] else {
                        MMLog.log("forward: copy of \(postId) for \(messageId) lacks file \(source)")
                        throw SendFailure.notSent
                    }
                    result.files[index] = copied
                }
                var props = copy.props
                props[RelayForwardMarker.propsKey] = copy.marker
                for (key, value) in props {
                    if let json = JSONValue(foundationObject: value) {
                        result.props[key] = json
                    }
                }
                self.withForwardCopyState { $0.results[messageId] = result }
                MMLog.log("forward: server copied \(result.files.count) file(s) of \(copy.sourcePostId) for \(messageId): \(result.files.values.sorted())")
                return .copied(result)
            }
            if let response, RelayForwardCopy.isUnsupported(status: response.status, body: response.body) {
                MMLog.log("forward: the server has no forward copy (\(response.status)); \(messageId) goes as a copy uploaded again")
                self.setForwardCopyUnavailable()
                return .unsupported
            }
            if let response, response.status != 429, response.status < 500 {
                let detail = ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any])?["detail"] as? String ?? "HTTP \(response.status)"
                MMLog.log("forward: copy of \(postId) for \(messageId) refused: \(response.status) \(detail)")
                self.notice(.sendFailed(detail: "The server refused the forward: \(detail)"))
                throw SendFailure.notSent
            }
            attempt += 1
            let isWanted = await self.messageExists(messageId)
            if Task.isCancelled || !isWanted || self.isStopped {
                throw SendFailure.notSent
            }
            if attempt >= ForwardCopyLimits.attempts {
                MMLog.log("forward: copy of \(postId) for \(messageId) gave up after \(attempt) attempts")
                self.notice(.sendFailed(detail: "The server could not copy the forwarded files (\(response.map { "HTTP \($0.status)" } ?? "no answer")). Try again later."))
                throw SendFailure.notSent
            }
            var delay = min(5.0, 0.5 * pow(2.0, Double(min(attempt, 4))))
            if let response, response.status == 429, let retry = ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any])?["retry_after"] as? Double {
                delay = min(60.0, max(delay, retry))
            }
            MMLog.log("forward: copy of \(postId) for \(messageId) attempt \(attempt) failed (\(response.map { String($0.status) } ?? "no answer")); retry in \(delay) s")
            await self.waitForReconnect(maxDelay: delay)
        }
    }
}
