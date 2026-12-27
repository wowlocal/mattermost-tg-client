import Foundation
import UIKit
import BackgroundTasks
import SwiftSignalKit
import TelegramCore
import MattermostSync
import RelayAppsCore

// MATTERMOST: background catch-up (Phase 4B). A `BGAppRefreshTask` with the identifier `<bundle id>.refresh`
// (already in Info.plist's `BGTaskSchedulerPermittedIdentifiers`; `UIBackgroundModes` has `fetch`) catches every
// running account up (`MattermostSync.backgroundRefresh`), so the chat list and badges are current when the user
// opens the app even when no push woke it. Scheduled each time the app enters the background (earliest 15 minutes
// later; iOS decides when it runs), and again from the task itself.
//
// Trigger it on the simulator from lldb attached to the app, after the app was put in the background once (so a
// request is pending):
//   e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"org.relaychat.Relay.refresh"]
enum RelayBackgroundRefresh {
    private static var identifier: String?

    /// What else runs in the task after the accounts' catch-up, in priority order (higher first), each given the time
    /// left of `taskBudget` (docs/relay-hub-live.md §3). Background tabs register none (they schedule nothing; a card run
    /// may read or eval one, docs/relay-background-tabs.md §4).
    struct Participant {
        var name: String
        var priority: Int
        var run: @MainActor (_ budget: TimeInterval) async -> Void
    }

    private static var participants: [Participant] = []
    /// iOS gives a refresh task about 30 s; the task completes before that.
    static let taskBudget: TimeInterval = 28.0

    static func addParticipant(name: String, priority: Int, run: @escaping @MainActor (_ budget: TimeInterval) async -> Void) {
        self.participants.removeAll { $0.name == name }
        self.participants.append(Participant(name: name, priority: priority, run: run))
    }

    /// The participants after the catch-up, while time is left.
    @MainActor
    private static func runParticipants(started: Date) async {
        for participant in self.participants.sorted(by: { $0.priority > $1.priority }) {
            let left = self.taskBudget - Date().timeIntervalSince(started)
            if left < 1.0 || Task.isCancelled {
                self.log("no time left for \(participant.name)")
                break
            }
            let begun = Date()
            await participant.run(left)
            self.log("\(participant.name): \(Int(Date().timeIntervalSince(begun) * 1000)) ms")
        }
    }

    /// Registers the task handler; must run before `application(_:didFinishLaunchingWithOptions:)` returns.
    static func register(baseAppBundleId: String) {
        let identifier = "\(baseAppBundleId).refresh"
        self.identifier = identifier
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil, launchHandler: { task in
            self.run(task: task)
        })
        self.log("registered \(identifier): \(registered)")
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main, using: { _ in
            self.schedule()
        })
        // Live Hub cards: their widgets run offscreen while at least 8 s are left (docs/relay-hub-live.md §3).
        self.addParticipant(name: "hub-live", priority: 10, run: { budget in
            let ran = await RelayHubLiveRunner.runBackground(budget: budget)
            self.log("hub-live: \(ran) card(s) checked")
        })
    }

    static func schedule() {
        guard let identifier = self.identifier else {
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15.0 * 60.0)
        do {
            try BGTaskScheduler.shared.submit(request)
            self.log("scheduled \(identifier)")
        } catch {
            // The simulator refuses requests unless background refresh is available; the task still runs from lldb.
            self.log("could not schedule \(identifier): \(error)")
        }
    }

    private static func run(task: BGTask) {
        self.log("running \(task.identifier)")
        self.schedule()
        let completed = Atomic<Bool>(value: false)
        let complete: (Bool) -> Void = { success in
            if !completed.swap(true) {
                task.setTaskCompleted(success: success)
                self.log("\(task.identifier) completed (success: \(success))")
            }
        }
        let started = Date()
        let work = Task { @MainActor in
            let ok = await MattermostSync.backgroundRefresh(timeout: 25.0)
            // The task completes only after the participants (it would suspend the app in the middle of their work).
            await self.runParticipants(started: started)
            complete(ok)
        }
        task.expirationHandler = {
            work.cancel()
            complete(false)
        }
    }

    #if DEBUG
    /// Debug remote `background-refresh`: what the task runs, without the task (the simulator refuses
    /// `BGTaskScheduler.submit`, so `_simulateLaunchForTaskWithIdentifier:` has no pending request to launch).
    static func debugRun(completion: @escaping ([String: Any]) -> Void) {
        let started = CFAbsoluteTimeGetCurrent()
        let status = UIApplication.shared.backgroundRefreshStatus.rawValue
        let state = UIApplication.shared.applicationState.rawValue
        Task { @MainActor in
            let ok = await MattermostSync.backgroundRefresh(timeout: 25.0)
            await self.runParticipants(started: Date(timeIntervalSinceReferenceDate: started))
            DispatchQueue.main.async {
                completion(["caughtUp": ok, "ms": Int((CFAbsoluteTimeGetCurrent() - started) * 1000.0), "backgroundRefreshStatus": status, "applicationState": state])
            }
        }
    }
    #endif

    private static func log(_ text: String) {
        Logger.shared.log("Relay", "background refresh: \(text)")
        #if DEBUG
        NSLog("[Relay] background refresh: %@", text)
        #endif
    }
}
