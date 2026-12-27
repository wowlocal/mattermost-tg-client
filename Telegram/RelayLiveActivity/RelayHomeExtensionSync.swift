import Foundation
import WidgetKit
import MattermostKit
import MattermostPush
import AppLockState
import MonotonicTime
import RelayHomeWidgetKit

/// The extension's own network and files (docs/relay-home-widgets.md, review decisions 2, 3, 11, 16): it fetches an
/// account's home cards itself (the session token from the shared Keychain, the managed certificate pins as the
/// notification extension applies them, one request per account at a time, `if_rev` so an unchanged list is a 304),
/// and sends the scoreboard's taps. It writes only its own files: `server-<account>.json` and `overlay.json`.
actor RelayHomeExtensionSync {
    static let shared = RelayHomeExtensionSync()

    /// A fetched copy younger than this is used as it is.
    static let freshFor: TimeInterval = 10 * 60
    /// `debug-offline` in the store's directory (DEBUG remote `home op=offline`): the client behaves as offline.
    static let offlineFlag = "debug-offline"

    #if DEBUG
    /// QA only, not in release builds: `debug-timeline` in the store's directory (DEBUG remote `home op=timeline s=60`)
    /// holds the seconds until the next timeline instead of 30 min. The extension reads it, so it also works while Relay
    /// is suspended or terminated, when no reload from the app can reach the widget.
    static func debugTimelineSeconds() -> TimeInterval? {
        guard let store = RelayHomeStore.shared(), let text = try? String(contentsOf: store.directory.appendingPathComponent("debug-timeline"), encoding: .utf8), let seconds = TimeInterval(text), seconds > 0 else {
            return nil
        }
        return seconds
    }
    #endif

    /// How long a fetched copy is used as it is; with QA's short timelines less than one of them, or the next timeline
    /// would draw the old copy.
    private static func currentFreshFor() -> TimeInterval {
        #if DEBUG
        if let seconds = self.debugTimelineSeconds() {
            return min(self.freshFor, seconds / 2.0)
        }
        #endif
        return self.freshFor
    }

    private var inFlight: [String: Task<Void, Never>] = [:]
    /// Cards whose score ops are being sent now: a list fetched meanwhile does not replace them (HOME-014).
    private var posting: Set<String> = []
    private var pinsApplied = false

    private func store() -> RelayHomeStore? {
        return RelayHomeStore.shared()
    }

    private func groupRoot() -> String? {
        guard let group = MattermostSessionKeychain.sharedAccessGroup, let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            return nil
        }
        return url.path + "/telegram-data"
    }

    private func applyPins() {
        guard !self.pinsApplied, let root = self.groupRoot() else {
            return
        }
        self.pinsApplied = true
        let managed = MattermostManagedConfiguration.readShared(directory: URL(fileURLWithPath: root)) ?? .none
        if MattermostServerTrust.shared.pins != managed.certificatePins {
            MattermostServerTrust.shared.setPins(managed.certificatePins)
            MattermostURLSession.renew()
        }
    }

    private func offline(_ store: RelayHomeStore) -> Bool {
        return FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(Self.offlineFlag).path)
    }

    private func token(_ account: RelayHomeAccount) -> String? {
        guard let record = Int64(account.recordId) else {
            return nil
        }
        return MattermostSessionKeychain.token(accountId: record)
    }

    /// Refreshes the fetched copy of `account` when it is older than `freshFor` (or `force`); one at a time per account.
    func refresh(account: RelayHomeAccount, force: Bool) async {
        if let running = self.inFlight[account.id] {
            await running.value
            return
        }
        guard let store = self.store() else {
            return
        }
        let previous = store.readFetched(account: account.id)
        // A catalog written after the copy (the app saw a change, a removal) makes the copy old at once: the `if_rev`
        // request makes asking cheap (review fix 1).
        let catalogNewer = (store.readCatalog()?.writtenAt ?? 0) > (previous?.fetchedAt ?? 0)
        if !force, !catalogNewer, let previous, Date().timeIntervalSince1970 * 1000.0 - Double(previous.fetchedAt) < Self.currentFreshFor() * 1000.0 {
            return
        }
        let task = Task<Void, Never> {
            await self.fetch(account: account, previous: previous, store: store)
        }
        self.inFlight[account.id] = task
        await task.value
        self.inFlight[account.id] = nil
    }

    private func fetch(account: RelayHomeAccount, previous: RelayHomeFetched?, store: RelayHomeStore) async {
        guard !self.offline(store), let token = self.token(account) else {
            return
        }
        self.applyPins()
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        let result = await RelayHomeServer.fetchList(session: MattermostURLSession.current, server: account.server, token: token, account: account.id, ifRev: previous.flatMap { $0.unauthorized ? nil : $0.rev })
        // Written over the copy as it is now, not as it was when the request left (HOME-014): a score answer that
        // landed meanwhile holds a later score than this list (taken before the op) or than `previous` (a 304), and the
        // card whose ops are on their way keeps its copy until their answer.
        let keep = self.posting
        switch result {
        case let .list(list):
            store.mutateFetched(account: account.id) { copy in
                copy = (copy ?? RelayHomeFetched(account: account.id, rev: 0, fetchedAt: 0, items: [])).merging(list: list.items, rev: list.rev, fetchedAt: now, keep: keep)
            }
        case .unchanged:
            store.mutateFetched(account: account.id) { copy in
                copy?.fetchedAt = now
            }
        case .unauthorized:
            store.mutateFetched(account: account.id) { copy in
                copy = RelayHomeFetched(account: account.id, rev: 0, fetchedAt: now, items: [], unauthorized: true)
            }
        case .failed:
            break
        }
    }

    // MARK: Scoreboard taps

    /// A tap: the op goes into the overlay at once (the widget redraws with it), then the queue is sent for at most
    /// 1.5 s (review decision 2).
    func score(key: String, side: Int, delta: Int) async {
        guard let store = self.store() else {
            return
        }
        let op = RelayHomeOverlay.Op(opId: UUID().uuidString.lowercased(), key: key, side: side, delta: delta, at: Int64(Date().timeIntervalSince1970 * 1000.0))
        store.mutateOverlay { $0.ops.append(op) }
        await self.drain()
    }

    // MARK: Row actions (docs/relay-location-widgets.md)

    /// A row action's tap: as a score tap (into the overlay, then the queue is sent), and its undo is noted (the value
    /// before, for 10 minutes); an undo tap clears it.
    func rowOp(key: String, op: RelayHomeRowOp, undo: Bool) async {
        guard let store = self.store() else {
            return
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        var before: RelayHomeRowValue?
        if !undo, let catalog = store.readCatalog() {
            let account = RelayHomeKey.account(of: key)
            let overlay = store.readOverlay()
            let fetched = account.flatMap { store.readFetched(account: $0) }
            if case let .item(item) = RelayHomeResolve.resolve(key: key, catalog: catalog, fetched: fetched, overlay: overlay) {
                let rows = RelayHomeRows.parse(item.fields)
                let value = rows?.value(row: op.row, key: op.stateKey)
                // A toggle's undo is always a bool (the server refuses a number for a toggle, review fix).
                before = op.add != nil ? .int(value?.number ?? 0) : .bool(value?.isOn ?? false)
            }
        }
        let entry = RelayHomeOverlay.Op(opId: UUID().uuidString.lowercased(), key: key, row: op.row, stateKey: op.stateKey, set: op.set, add: op.add, at: now)
        store.mutateOverlay { $0.ops.append(entry) }
        var undoState = store.readRowUndo()
        if undo {
            undoState.cards[key] = nil
        } else if let before {
            undoState.cards[key] = RelayHomeRowUndo.Entry(row: op.row, key: op.stateKey, before: before, at: now)
        }
        undoState.cards = undoState.cards.filter { now - $0.value.at <= RelayHomeRowUndo.keepMs }
        store.writeRowUndo(undoState)
        await self.drain()
    }

    private var draining: Task<Void, Never>?
    private var drainAgain = false

    /// Sends every queued op, one drain at a time (a tap during a drain asks for another pass after it), so two
    /// requests never race their answers into the copy (review fix 3).
    func drain() async {
        if let running = self.draining {
            self.drainAgain = true
            await running.value
            return
        }
        let task = Task<Void, Never> {
            repeat {
                self.drainAgain = false
                await self.drainOnce()
            } while self.drainAgain
        }
        self.draining = task
        await task.value
        self.draining = nil
    }

    /// One pass: card by card, at most 50 ops a request (the server's cap); acknowledged ops leave the overlay and the
    /// answer's fields go into the fetched copy, so the score never jumps back.
    private func drainOnce() async {
        guard let store = self.store(), let catalog = store.readCatalog(), !self.offline(store) else {
            return
        }
        var overlay = store.readOverlay()
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        let expired = Set(overlay.ops.filter { now - $0.at > RelayHomeOverlay.maxAgeMs }.map(\.opId))
        if !expired.isEmpty {
            overlay = store.mutateOverlay { $0.ops.removeAll(where: { expired.contains($0.opId) }) }
        }
        let keys = Array(Set(overlay.ops.map(\.key)))
        guard !keys.isEmpty else {
            return
        }
        self.applyPins()
        for key in keys {
            guard let card = RelayHomeLink.card(of: key), let account = catalog.account(card.account), let token = self.token(account) else {
                continue
            }
            let ops = Array(overlay.ops(for: key).prefix(RelayHomeServer.maxOpsPerCall))
            self.posting.insert(key)
            let result = await RelayHomeServer.postOps(session: MattermostURLSession.current, server: account.server, token: token, bot: card.bot, slug: card.slug, ops: ops)
            defer {
                self.posting.remove(key)
            }
            var current = store.readOverlay()
            switch result {
            case let .done(answer):
                // The answer first, then the ops leave the queue (HOME-014): a widget drawn between the two reads the
                // queue first and then the copy, so it never sees the ops gone and the copy still without them.
                self.storeAnswer(key: key, account: account, answer: answer, catalog: catalog, store: store)
                current = store.mutateOverlay { $0.ops.removeAll(where: { answer.done.contains($0.opId) }) }
                if !current.ops(for: key).isEmpty {
                    self.drainAgain = true
                }
            case .rejected:
                let sentIds = Set(ops.map(\.opId))
                current = store.mutateOverlay { $0.ops.removeAll(where: { sentIds.contains($0.opId) }) }
            case .retry:
                break
            }
            overlay = current
        }
    }

    private func storeAnswer(key: String, account: RelayHomeAccount, answer: RelayHomeServer.ActionAnswer, catalog: RelayHomeCatalog, store: RelayHomeStore) {
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        // Under the copy's lock (HOME-014): a list fetch of this account may be writing it from another task.
        store.mutateFetched(account: account.id) { copy in
            var fetched = copy ?? RelayHomeFetched(account: account.id, rev: 0, fetchedAt: 0, items: catalog.items.filter { $0.account == account.id })
            if fetched.unauthorized {
                return
            }
            if let dataRev = answer.dataRev {
                fetched.noteAcked(Array(answer.done), dataRev: dataRev)
            }
            if let fields = answer.fields {
                var answered: RelayHomeItem?
                if let index = fetched.items.firstIndex(where: { $0.key == key }) {
                    answered = fetched.items[index]
                } else {
                    answered = catalog.item(key)
                }
                if var item = answered {
                    let before = item
                    item.fields = fields
                    item.updatedAt = answer.updatedAt ?? item.updatedAt
                    item.dataRev = answer.dataRev ?? item.dataRev
                    // Only a later state replaces the copy's (an answer to an older request never goes back).
                    if !RelayHomeFetched.isNewer(before, than: item) {
                        if let index = fetched.items.firstIndex(where: { $0.key == key }) {
                            fetched.items[index] = item
                        } else {
                            fetched.items.append(item)
                        }
                    }
                }
            }
            // Keep the copy's age (its rev is unchanged, so the next `if_rev` still asks for the whole list).
            if fetched.fetchedAt == 0 {
                fetched.fetchedAt = now
            }
            copy = fetched
        }
    }

    // MARK: Before a timeline (one at a time: the files are read-modify-write)

    func notePlacement(key: String?, family: String, width: Double, height: Double) {
        guard let store = self.store() else {
            return
        }
        store.recordSize(family: family, width: width, height: height)
        if let key {
            store.notePlaced(key: key, family: family)
        }
    }

    /// A signed-out account's cached cards and pending taps leave the device (D10): the app cannot delete the
    /// extension's files, so the extension does, against the accounts of the app's catalog.
    func forgetSignedOut() {
        guard let store = self.store(), let catalog = store.readCatalog() else {
            return
        }
        let accounts = Set(catalog.accounts.map(\.id))
        if let names = try? FileManager.default.contentsOfDirectory(atPath: store.directory.path) {
            for name in names where name.hasPrefix("server-") && name.hasSuffix(".json") {
                if let fetched = store.readFetched(file: name), !accounts.contains(fetched.account) {
                    store.remove(name)
                }
            }
        }
        let overlay = store.readOverlay()
        if overlay.ops.contains(where: { RelayHomeKey.account(of: $0.key).map { !accounts.contains($0) } ?? true }) {
            store.mutateOverlay { $0.ops.removeAll(where: { RelayHomeKey.account(of: $0.key).map { !accounts.contains($0) } ?? true }) }
        }
    }

    // MARK: Relay's passcode (review decision 11)

    /// Relay is locked now (manually, or its auto-lock passed), and when an unlocked Relay locks by itself.
    /// Locked at `moment`: locked now, or the auto-lock comes by then (an entry drawn for later, review fix 5).
    nonisolated static func isLocked(at moment: Date) -> Bool {
        let state = self.lockState()
        if state.locked {
            return true
        }
        if let autolockAt = state.autolockAt, autolockAt <= moment {
            return true
        }
        return false
    }

    nonisolated static func lockState() -> (locked: Bool, autolockAt: Date?) {
        guard let group = MattermostSessionKeychain.sharedAccessGroup, let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            return (false, nil)
        }
        let path = appLockStatePath(rootPath: url.path + "/telegram-data")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let state = try? JSONDecoder().decode(LockState.self, from: data) else {
            return (false, nil)
        }
        if isAppLocked(state: state) {
            return (true, nil)
        }
        guard let timeout = state.autolockTimeout, let activity = state.applicationActivityTimestamp else {
            return (false, nil)
        }
        var bootTimestamp: Int32 = 0
        let uptime = getDeviceUptimeSeconds(&bootTimestamp)
        let remaining = Double(activity.uptime) + Double(timeout) - Double(uptime)
        return (false, remaining > 0 ? Date().addingTimeInterval(remaining) : nil)
    }
}
