import Foundation
import UIKit
import WebKit
import SwiftSignalKit
import TelegramCore
import AccountContext
import BrowserUI
import RelayAgentSession
import RelayCloudHandoff

// Relay's side of the cloud browser hand-off (docs/relay-cloud-handoff.md; the session's half is RelayAgentSession's
// AgentBrowserSessionCloud.swift): the setting's cache in the account's preferences (key 1002; Settings › Cloud
// browser writes it too, SettingsUI's RelayCloudBrowserController), and the lease in the person's own browser
// (BrowserUI's RelayBrowserCloud: the strip "<bot> is using <site> in the cloud · Use here").
extension CloudSettingsCache {
    /// The preferences key: Relay's own number, beside RelayAgentBrowserPermissions' 1001.
    static let key: EngineDataBuffer = applicationSpecificPreferencesKey(1002)
}

extension RelayAgentBrowserCoordinator {
    func installCloud() {
        guard let context = self.context else {
            return
        }
        let cloud = self.session.setCloudSettings(nil, refresh: false)
        cloud.onSettingsFetched = { [weak self] cache in
            guard let context = self?.context else { return }
            let _ = context.engine.preferences.update(id: CloudSettingsCache.key, { _ in
                return EnginePreferencesEntry(cache)
            }).start()
        }
        // The cache at launch, then every change (the Settings screen writes it); the server is asked once now.
        self.cloudSettingsDisposable?.dispose()
        self.cloudSettingsDisposable = (context.engine.data.subscribe(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: CloudSettingsCache.key))
        |> deliverOnMainQueue).start(next: { [weak self] entry in
            MainActor.assumeIsolated {
                guard let self else { return }
                let cache = entry?.get(CloudSettingsCache.self) ?? CloudSettingsCache()
                self.session.setCloudSettings(cache, refresh: false)
            }
        })
        Task { @MainActor in
            await cloud.refreshSettings()
        }
        RelayBrowserCloud.lease = { webView, url in
            return MainActor.assumeIsolated {
                guard let coordinator = RelayAgentBrowserCoordinator.activeCoordinator, let lease = coordinator.session.cloudLease(for: url, webView: webView) else {
                    return nil
                }
                return RelayBrowserCloudLease(holder: lease.holder, site: lease.site)
            }
        }
        RelayBrowserCloud.useHere = { site, completion in
            Task { @MainActor in
                guard let coordinator = RelayAgentBrowserCoordinator.activeCoordinator else {
                    completion(true)
                    return
                }
                completion(await coordinator.session.cloudUseHere(site: site))
            }
        }
    }

    /// The account on screen (the others' sessions are suspended).
    static var activeCoordinator: RelayAgentBrowserCoordinator? {
        return self.coordinators.values.first { !$0.session.isSuspended }
    }
}
