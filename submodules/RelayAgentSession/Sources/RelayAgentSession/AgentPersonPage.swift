import Foundation
import UIKit
import RelayAgentBrowser
import RelayBrowserKit

/// A page a bot app's `relay.browse` shows the person (a sign-in it needs): the browser it opened, a bar with the
/// reason, Done and Stop, and a check every half second that the browser is still there.
@MainActor
public final class AgentPersonPage {
    private weak var page: AgentPageHost?
    private weak var screens: AgentSessionScreens?
    private let bar: RelayAgentBrowserBar
    private var continuation: CheckedContinuation<String, Never>?
    private var outcome: String?
    private var timer: Foundation.Timer?

    init(page: AgentPageHost, screens: AgentSessionScreens, appName: String, reason: String) {
        self.page = page
        self.screens = screens
        self.bar = RelayAgentBrowserBar(name: appName, strings: AgentStrings(AgentBrowserSession.chromeLanguage))
        self.bar.showHandOver(reason: reason)
        self.bar.onDone = { [weak self] in
            self?.finish("done")
        }
        self.bar.onStop = { [weak self] _ in
            self?.finish("stopped")
        }
        self.bar.translatesAutoresizingMaskIntoConstraints = false
        self.timer = Foundation.Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
    }

    public var debugText: String {
        return self.bar.debugText
    }

    private func tick() {
        guard let page = self.page, let screens = self.screens, screens.isShown(page) else {
            self.finish("closed")
            return
        }
        if self.bar.superview == nil, let container = screens.loadedContainerView(of: page) {
            container.addSubview(self.bar)
            NSLayoutConstraint.activate([
                self.bar.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 12.0),
                self.bar.trailingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.trailingAnchor, constant: -12.0),
                self.bar.bottomAnchor.constraint(equalTo: container.safeAreaLayoutGuide.bottomAnchor, constant: -64.0)
            ])
        }
    }

    func wait() async -> String {
        if let outcome = self.outcome {
            return outcome
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.tick()
        }
    }

    /// Ends it: Done also closes the browser (the app continues), Stop and a cancel leave it to the person.
    public func finish(_ outcome: String) {
        guard self.outcome == nil else {
            return
        }
        self.outcome = outcome
        self.timer?.invalidate()
        self.timer = nil
        self.bar.removeFromSuperview()
        if outcome == "done", let page = self.page {
            self.screens?.closeShownPage(page)
        }
        if let continuation = self.continuation {
            self.continuation = nil
            continuation.resume(returning: outcome)
        }
    }
}
