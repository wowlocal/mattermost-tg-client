import Foundation
import UIKit
import AVFoundation
import SwiftSignalKit
import AsyncDisplayKit
import Display
import TelegramCore
import AccountContext
import TelegramAudio
import MattermostSync
import MattermostUI
import RelayAppsCore
import RelayAgentSession

// Background tabs on Relay (docs/relay-background-tabs.md): the account's indicator over the window's root, the
// keep-alive while an audio tab plays (a mixable `ManagedAudioSession` holder and a silent player, so a gap between
// tracks does not let iOS suspend Relay; it never interrupts the page's own audio, which WebKit plays on a session of
// its own), the call and recording guard, and the account's end (sign-out, another account on screen).

/// One per account coordinator.
@MainActor
final class RelayBackgroundTabsHost: RelayBackgroundAudioHosting {
    /// DEBUG switch (`bgtabs do=keepalive on=0`): the device check of the keep-alive.
    static var keepAliveEnabled = true

    weak var coordinator: RelayAgentBrowserCoordinator?
    let background: RelayAppBackgroundTabs
    let overlay: RelayBackgroundIndicatorOverlay
    private var controller: RelayBackgroundIndicatorController?
    private weak var audioSession: ManagedAudioSession?
    private var callDisposable: Disposable?
    private var loggedOutDisposable: Disposable?
    private var playbackDisposable: Disposable?
    private var inCall = false
    /// Relay's own audio session plays (a voice message, music, a video) while our holder is not in the stack.
    private var relayPlaybackActive = false
    private var holder: Disposable?
    private var player: AVAudioPlayer?
    private var keepAliveWanted = false
    /// Keep-alive events (DEBUG state).
    private(set) var log: [String] = []

    init(coordinator: RelayAgentBrowserCoordinator, background: RelayAppBackgroundTabs) {
        self.coordinator = coordinator
        self.background = background
        self.overlay = RelayBackgroundIndicatorOverlay(background: background)
        self.overlay.onVisibilityChanged = { [weak self] visible in
            self?.setIndicatorShown(visible)
        }
        self.overlay.onShowPage = { [weak self] url in
            _ = self?.coordinator?.openBrowser(url: url)
        }
        self.overlay.onOpenApp = { [weak self] appId in
            _ = self?.coordinator?.openApp(appId)
        }
        background.audioHost = self
        // The island (docs/relay-browser-v2.md, 3.2) shows the tabs instead of the capsule; the tab overview lists them.
        self.observer = background.addObserver { [weak self] in
            guard let self, let coordinator = self.coordinator else { return }
            coordinator.session.refreshIsland()
            coordinator.refreshOverview()
            if self.capsuleReplaced {
                self.setIndicatorShown(false)
            }
        }
    }

    private var observer: Int?

    /// The island replaces the capsule (its ▶N, its long-press menu, the tab overview).
    /// The island shows the background tabs (▶N) only while the tab overview is on (where they are reached); with it
    /// off the capsule stays.
    var capsuleReplaced: Bool {
        return (self.coordinator?.session.islandActive ?? false) && RelayTabOverviewController.enabled
    }

    /// The account's context, again after it changed (a relaunch of the authorized context).
    func attach(context: AccountContext) {
        self.audioSession = context.sharedContext.mediaManager.audioSession
        self.callDisposable?.dispose()
        self.callDisposable = (context.sharedContext.hasOngoingCall.get()
        |> deliverOnMainQueue).start(next: { [weak self] value in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.inCall = value
                self.background.tick()
            }
        })
        self.playbackDisposable?.dispose()
        self.playbackDisposable = (context.sharedContext.mediaManager.audioSession.isPlaybackActive()
        |> deliverOnMainQueue).start(next: { [weak self] value in
            MainActor.assumeIsolated {
                self?.relayPlaybackActive = value
            }
        })
        self.loggedOutDisposable?.dispose()
        self.loggedOutDisposable = (context.account.loggedOut
        |> deliverOnMainQueue).start(next: { [weak self] loggedOut in
            MainActor.assumeIsolated {
                if loggedOut {
                    self?.background.closeApp(nil, reason: "account")
                }
            }
        })
        if self.overlay.hasTabs {
            self.setIndicatorShown(true)
        }
        self.setKeepAlive(self.keepAliveWanted)
    }

    /// Another account took the screen: this one's tabs end (they would play and show under the wrong account).
    func accountLeft() {
        self.background.closeApp(nil, reason: "account")
        self.setIndicatorShown(false)
    }

    // MARK: RelayBackgroundAudioHosting

    var relayAudioBusy: Bool {
        return self.inCall || (self.audioSession?.getIsRecordingActive() ?? false)
    }

    /// Asked on every tick of the pool (idempotent). The holder is pushed only while nothing of Relay's own audio is
    /// active: pushing it over a recording would stop the recorder, over a voice message would pause it. A newer
    /// holder displaces it for good (`once`): when that audio ends, `ManagedAudioSession` deactivates the session with
    /// `notifyOthersOnDeactivation`, which is what lets WebKit resume the page; the next tick pushes ours again.
    func setKeepAlive(_ on: Bool) {
        self.keepAliveWanted = on
        let effective = on && RelayBackgroundTabsHost.keepAliveEnabled
        let relayBusy = self.relayAudioBusy || self.relayPlaybackActive
        if effective, self.holder == nil, !relayBusy, let audioSession = self.audioSession {
            self.note("keep-alive: holder pushed")
            // Mixable: never interrupts WebKit's session of the page.
            self.holder = audioSession.push(audioSessionType: .play(mixWithOthers: true), once: true, activate: { [weak self] _ in
                Queue.mainQueue().async {
                    MainActor.assumeIsolated {
                        self?.startPlayer()
                    }
                }
            }, deactivate: { [weak self] _ in
                return Signal { subscriber in
                    Queue.mainQueue().async {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.stopPlayer(reason: "deactivated")
                            // Displaced (`once`: the stack drops it): pushed again when Relay's own audio is over.
                            self.holder = nil
                            self.note("keep-alive: holder displaced")
                        }
                        subscriber.putCompletion()
                    }
                    return EmptyDisposable
                }
            })
        } else if !effective, let holder = self.holder {
            self.note("keep-alive: holder released")
            self.holder = nil
            self.stopPlayer(reason: "released")
            holder.dispose()
        }
    }

    private func startPlayer() {
        guard self.holder != nil, self.player == nil else {
            return
        }
        guard let player = try? AVAudioPlayer(data: RelayBackgroundTabsHost.silence) else {
            self.note("keep-alive: no player")
            return
        }
        player.numberOfLoops = -1
        player.volume = 0.0
        player.prepareToPlay()
        let started = player.play()
        self.player = player
        self.note("keep-alive: silent player \(started ? "playing" : "did not start")")
    }

    private func stopPlayer(reason: String) {
        guard let player = self.player else {
            return
        }
        player.stop()
        self.player = nil
        self.note("keep-alive: silent player stopped (\(reason))")
    }

    /// One second of silence (16-bit mono PCM, 8 kHz) as a WAV file.
    static let silence: Data = {
        let rate: UInt32 = 8000
        let samples = Int(rate)
        let dataSize = UInt32(samples * 2)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(rate)
        append(rate * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }()

    private func note(_ text: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime])
        self.log.append("\(stamp) \(text)")
        if self.log.count > 40 {
            self.log.removeFirst(self.log.count - 40)
        }
    }

    // MARK: The indicator

    private func setIndicatorShown(_ shown: Bool) {
        if shown, !self.capsuleReplaced {
            if let controller = self.controller, controller.isPresented {
                return
            }
            guard let window = self.coordinator?.mainWindow else {
                return
            }
            let controller = RelayBackgroundIndicatorController(overlay: self.overlay)
            self.controller = controller
            window.present(controller, on: .root)
        } else if let controller = self.controller {
            self.controller = nil
            controller.dismiss()
        }
    }

    /// The island was switched on or off: the capsule follows.
    func refreshIndicator() {
        self.setIndicatorShown(self.overlay.hasTabs)
    }

    func debugState() -> [String: Any] {
        return [
            "indicator": self.controller != nil,
            "capsule": self.overlay.debugText,
            "capsuleReplaced": self.capsuleReplaced,
            "inCall": self.inCall,
            "relayPlaybackActive": self.relayPlaybackActive,
            "keepAliveWanted": self.keepAliveWanted,
            "keepAliveEnabled": RelayBackgroundTabsHost.keepAliveEnabled,
            "holder": self.holder != nil,
            "player": self.player?.isPlaying ?? false,
            "log": self.log
        ]
    }

    // MARK: DEBUG remote

    /// `tools/relay-remote.py <udid> bgtabs do=state|media|stop|stop-all|keepalive|idle-limit|tick [app=] [name=] [op=] [on=]`
    /// (`op`, not `action`: the remote's own key).
    func runDebugCommand(_ command: [String: Any], completion: @escaping (Bool, String?, [String: Any]) -> Void) {
        let what = command["do"] as? String ?? "state"
        let app = (command["app"] as? String)?.lowercased() ?? ""
        let name = command["name"] as? String ?? ""
        let tab = self.background.tabs.first { (app.isEmpty || $0.appId == app) && (name.isEmpty || $0.name == name) }
        Task { @MainActor in
            var error: String?
            var extra: [String: Any] = [:]
            switch what {
            case "state":
                break
            case "media":
                if let tab {
                    extra["via"] = await self.background.perform(command["op"] as? String ?? "toggle", value: (command["value"] as? String).flatMap(Double.init), on: tab) ?? NSNull()
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    self.background.pollMedia(tab)
                    try? await Task.sleep(nanoseconds: 200_000_000)
                } else {
                    error = "no background tab"
                }
            case "stop":
                if let tab {
                    self.background.stop(tab)
                } else {
                    error = "no background tab"
                }
            case "stop-all":
                self.background.stopAll()
            case "keepalive":
                RelayBackgroundTabsHost.keepAliveEnabled = "\(command["on"] ?? "1")" != "0"
                self.setKeepAlive(self.keepAliveWanted)
            case "idle-limit":
                RelayAppBackgroundTabs.idleLimit = Double("\(command["s"] ?? "1800")") ?? 1800.0
            case "tick":
                self.background.tick()
            #if DEBUG
            // `open app= name= url= [label=]`: a background tab as the app's page opens one (the overview's checks).
            case "open":
                if let url = command["url"] as? String, !app.isEmpty, !name.isEmpty {
                    error = await self.background.debugOpen(appId: app, name: name, url: url, label: command["label"] as? String ?? "")
                } else {
                    error = "open needs app= name= url="
                }
            #endif
            default:
                error = "unknown do=\(what)"
            }
            extra["host"] = self.debugState()
            if let apps = self.coordinator?.apps {
                extra["background"] = apps.native.backgroundTabs.debugState()
            }
            completion(error == nil, error, extra)
        }
    }
}

/// The indicator's shell: a Telegram `ViewController` on the window's root whose node lets every touch outside the
/// capsule and the list through (as the agent's presence controller).
final class RelayBackgroundIndicatorController: ViewController {
    let overlay: RelayBackgroundIndicatorOverlay
    private(set) var isPresented = false

    private final class PassthroughNode: ASDisplayNode {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            return hit === self.view ? nil : hit
        }
    }

    init(overlay: RelayBackgroundIndicatorOverlay) {
        self.overlay = overlay
        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = .Ignore
    }

    required init(coder aDecoder: NSCoder) {
        preconditionFailure()
    }

    override func loadDisplayNode() {
        self.displayNode = PassthroughNode()
        self.displayNode.backgroundColor = .clear
        self.displayNodeDidLoad()
        self.overlay.removeFromSuperview()
        self.displayNode.view.addSubview(self.overlay)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.isPresented = true
    }

    override func dismiss(completion: (() -> Void)? = nil) {
        self.isPresented = false
        super.dismiss(completion: completion)
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.isPresented = true
        self.overlay.frame = CGRect(origin: .zero, size: layout.size)
        // Clear of the keyboard, else of the tab bar or a chat's composer (about 56 pt over the safe area).
        let bottom = max(layout.inputHeight ?? 0.0, layout.safeInsets.bottom + 56.0)
        self.overlay.updateGeometry(safeInsets: layout.safeInsets, bottomTaken: bottom)
    }
}

extension RelayAgentBrowserCoordinator {
    /// The account's background tabs: the indicator, the audio host, the account's end (docs/relay-background-tabs.md).
    func installBackgroundTabs() {
        let host: RelayBackgroundTabsHost
        if let existing = self.backgroundTabsHost {
            host = existing
        } else {
            host = RelayBackgroundTabsHost(coordinator: self, background: self.apps.native.backgroundTabs)
            self.backgroundTabsHost = host
            #if DEBUG
            let previous = MattermostDebugChatCommands.handler
            MattermostDebugChatCommands.handler = { [weak self] action, command, completion in
                guard action == "bgtabs", let host = self?.backgroundTabsHost else {
                    return previous?(action, command, completion) ?? false
                }
                MainActor.assumeIsolated {
                    host.runDebugCommand(command, completion: completion)
                }
                return true
            }
            #endif
        }
        if let context = self.context {
            host.attach(context: context)
        }
    }
}
