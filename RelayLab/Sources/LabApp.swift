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
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UINavigationController(rootViewController: LabAppsViewController())
        window.makeKeyAndVisible()
        self.window = window
    }
}
