import UIKit

/// Relay Lab: the agent features of Relay (RelayAppsCore, RelayAgentBrowser) in a small UIKit app that builds in
/// seconds, for prototyping them without Telegram. See RelayLab/project.yml and tools/relay-lab-run.sh.
@main
final class LabAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        LabConfig.load()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = LabSceneDelegate.self
        return configuration
    }
}

final class LabSceneDelegate: UIResponder, UIWindowSceneDelegate {
    /// The Lab's one scene.
    static weak var current: LabSceneDelegate?
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        LabSceneDelegate.current = self
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UINavigationController(rootViewController: LabAppsViewController())
        window.makeKeyAndVisible()
        self.window = window
        if ProcessInfo.processInfo.environment["RELAYLAB_KEEP_FRAMES"] == "1" {
            LabFrameKeeper.shared.start(in: window)
        }
        if ProcessInfo.processInfo.environment["RELAYLAB_PROBE"] == "offscreen" {
            MainActor.assumeIsolated {
                LabOffscreenProbe.shared.start(in: window)
            }
        }
        if ProcessInfo.processInfo.environment["RELAYLAB_PROBE"] == "tasks" {
            MainActor.assumeIsolated {
                LabTasksProbe.shared.start(in: window)
            }
        }
        if ProcessInfo.processInfo.environment["RELAYLAB_PROBE"] == "driving" {
            MainActor.assumeIsolated {
                LabDrivingProbe.shared.start(in: window)
            }
        }
    }
}

/// Tests only (`RELAYLAB_KEEP_FRAMES=1`): a 1 pt view, almost transparent, whose colour changes on every display frame,
/// so a headless simulator keeps refreshing. Its screenshots and injected touches (AXe) wait for a refresh, and on a
/// screen where nothing moves they waited minutes (Relay's debug remote `agent-browser do=frames` does the same).
final class LabFrameKeeper: NSObject {
    static let shared = LabFrameKeeper()
    private let view = UIView(frame: CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0))
    private var link: CADisplayLink?
    private var flip = false

    func start(in window: UIWindow) {
        guard self.link == nil else { return }
        self.view.isUserInteractionEnabled = false
        self.view.isAccessibilityElement = false
        self.view.alpha = 0.02
        window.addSubview(self.view)
        let link = CADisplayLink(target: self, selector: #selector(self.tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick() {
        self.flip.toggle()
        self.view.backgroundColor = self.flip ? .black : .white
        self.view.superview?.bringSubviewToFront(self.view)
    }
}
