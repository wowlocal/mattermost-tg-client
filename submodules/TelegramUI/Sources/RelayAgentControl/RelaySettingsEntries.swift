import Foundation
import CoreLocation
import SwiftSignalKit
import Postbox
import TelegramCore
import AccountContext
import TelegramPresentationData
import TelegramUIPreferences
import WallpaperResources
import DeviceLocationManager
import Geocoding
import OpenInExternalAppUI
import MattermostSync
import MattermostSyncCore
import RelayBrowserKit
import RelayCloudHandoff
import RelayAgentSessionRelay
import RelayApps
import RelayAppsCore

// Agent control's settings entries (docs/relay-agent-control.md, "(a) Settings control", decision 5): every catalog
// id except the per-chat ones and the agent page's (`relay.agent.bot`, `relay.agent.anywhere`). Each `read` reads the
// storage its Settings screen observes; each `apply` calls what the row calls, in the same order, so a change is live
// and persisted as a tap would make it. The comment on each entry names the screen and line it mirrors.
//
// Destructive actions (decision 7) never run from here: their `apply` answers `.needsPerson`, the executor opens the
// screen on the row, and the person's own tap brings Telegram's confirm.
//
// `blocked_by:` comments mark rows Telegram greys out or hides under a condition (the lead turns them into the
// entry's `enabled` / `blocked_by`); where such a row cannot be changed by a tap, `apply` refuses with `row_disabled`.

@MainActor
enum RelaySettingsEntries {
    static func all() -> [RelaySettingsEntry] {
        let entries: [RelaySettingsEntry?] = [
            // MARK: Appearance
            self.theme(),
            self.nightMode(),
            self.autoNight(),
            self.textSize(),
            self.messageCorners(),
            self.nextMediaOnTap(),
            // MARK: Notifications
            self.notificationsPush(),
            self.notificationsPushWhen(),
            self.notificationsThreadReplies(),
            self.notificationsMentionFirstName(),
            self.notificationsMentionChannel(),
            self.notificationsKeywords(),
            self.inAppNotification("notifications.in_app_sounds", \.playSounds),
            self.inAppNotification("notifications.in_app_vibrate", \.vibrate),
            self.inAppNotification("notifications.in_app_preview", \.displayPreviews),
            self.badgeMessages(),
            // NotificationsAndSoundsController 787–808: an action sheet, then resetAllPeerNotificationSettings +
            // updateGlobalNotificationSettingsInteractively + resetPeerNotificationSettings. Row: Notifications ›
            // Reset All Notifications.
            self.needsPerson("notifications.reset"),
            // MARK: Data and Storage
            self.autoDownload("data.autodownload_cellular", cellular: true),
            self.autoDownload("data.autodownload_wifi", cellular: false),
            // DataAndStorageSettingsController 847–866: an action sheet, then cellular/wifi back to the defaults.
            // Row: Data and Storage › Reset Auto-Download Settings.
            self.needsPerson("data.autodownload_reset"),
            self.saveEditedPhotos(),
            self.pauseMusicOnRecording(),
            self.raiseToListen(),
            self.keepMedia(),
            self.maxCache(),
            // StorageUsageScreen `requestClear` 2890 → `commitClear` → engine.resources.clearStorage. Row: Data and
            // Storage › Storage Usage › Clear.
            self.needsPerson("storage.clear_cache"),
            // MARK: Power saving
            self.powerMode(),
            self.powerItem("power.autoplay_video", \.autoplayVideo),
            self.powerItem("power.autoplay_gif", \.autoplayGif),
            self.powerItem("power.animated_stickers", \.loopStickers),
            self.powerItem("power.animated_emoji", \.loopEmoji),
            self.powerItem("power.interface_effects", \.fullTranslucency),
            self.powerItem("power.background_updates", \.extendBackgroundWork),
            // MARK: Language
            self.language(),
            // MARK: Privacy and Security
            self.openLinksIn(),
            // WebBrowserSettingsController 446–508: its alert, then WKWebsiteDataStore's cookies go. Row: Privacy and
            // Security › Open Links in › Clear Cookies.
            self.needsPerson("privacy.clear_cookies"),
            // Passcode Lock is a page: setting it needs the person's code.
            self.needsPerson("privacy.passcode"),
            // MARK: Account
            self.accountStatus(),
            self.accountDoNotDisturb(),
            self.accountCustomStatus(),
            // LogoutOptionsController 272: its final confirm, then logoutFromAccount. Row: Edit Profile › Log Out.
            self.needsPerson("account.logout"),
            // MattermostDevicesController 205/215–246: its action sheet, then MattermostSync.revokeOtherDeviceSessions.
            // Row: Devices › Terminate All Other Sessions.
            self.needsPerson("devices.terminate_others"),
            self.accountServer(),
            // MARK: Relay
            self.cloudBrowser(),
            self.cloudBrowserEngine(),
            self.agentProgressSummary(),
            self.agentProgressCadence(),
            self.agentProgressReasoning(),
            self.agentProgressAfterAnswer(),
            self.agentProgressDetails(),
            self.statusStrip(),
            self.otter(),
            self.liveActivity(),
            self.liveActivityLockDetails(),
            self.hubSuggestionsOnTop(),
            // The model is picked on its page (the agent's Hermes answers it, docs/relay-agent-models.md).
            self.needsPerson("relay.agent.model"),
        ]
        return entries.compactMap { $0 }
    }

    // MARK: - Building entries

    /// An entry for a catalog id (nil if the catalog lacks it). Per-chat ids are not built here, so `chat` is unused.
    private static func make(
        _ id: String,
        read: @escaping @MainActor (AccountContext) async -> Any?,
        apply: @escaping @MainActor (AccountContext, RelaySettingInput) async -> RelaySettingApplyResult,
        options: (@MainActor (AccountContext) async -> [RelaySettingOption])? = nil,
        available: (@MainActor (AccountContext) async -> Bool)? = nil
    ) -> RelaySettingsEntry? {
        guard let descriptor = RelaySettingsCatalog.descriptor(id) else {
            return nil
        }
        var entry = RelaySettingsEntry(descriptor: descriptor, read: { context, _ in
            return await read(context)
        }, apply: { context, input, _ in
            return await apply(context, input)
        })
        if let options {
            entry.options = options
        }
        if let available {
            entry.available = available
        }
        return entry
    }

    /// A row the agent may not act on itself (destructive actions, the passcode): the executor opens it for the person.
    private static func needsPerson(_ id: String) -> RelaySettingsEntry? {
        return self.make(id, read: { _ in
            return nil
        }, apply: { _, _ in
            return .needsPerson
        })
    }

    private static func boolValue(_ input: RelaySettingInput) -> Bool? {
        if case let .bool(value) = input {
            return value
        }
        return nil
    }

    private static func optionValue(_ input: RelaySettingInput) -> String? {
        if case let .option(value) = input {
            return value
        }
        return nil
    }

    private static func sharedTheme(_ context: AccountContext) async -> PresentationThemeSettings {
        return await relayShared(context, ApplicationSpecificSharedDataKeys.presentationThemeSettings, PresentationThemeSettings.self) ?? PresentationThemeSettings.defaultSettings
    }

    private static func sharedAutoDownload(_ context: AccountContext) async -> MediaAutoDownloadSettings {
        return await relayShared(context, ApplicationSpecificSharedDataKeys.automaticMediaDownloadSettings, MediaAutoDownloadSettings.self) ?? MediaAutoDownloadSettings.defaultSettings
    }

    private static func sharedInApp(_ context: AccountContext) async -> InAppNotificationSettings {
        return await relayShared(context, ApplicationSpecificSharedDataKeys.inAppNotificationSettings, InAppNotificationSettings.self) ?? InAppNotificationSettings.defaultSettings
    }

    private static func sharedMediaInput(_ context: AccountContext) async -> MediaInputSettings {
        return await relayShared(context, ApplicationSpecificSharedDataKeys.mediaInputSettings, MediaInputSettings.self) ?? MediaInputSettings.defaultSettings
    }

    private static func sharedCache(_ context: AccountContext) async -> CacheStorageSettings {
        return await relayShared(context, SharedDataKeys.cacheStorageSettings, CacheStorageSettings.self) ?? CacheStorageSettings.defaultSettings
    }

    private static func accountPreference<T: Decodable>(_ context: AccountContext, _ key: EngineDataBuffer, _ type: T.Type) async -> T? {
        let entry = await relayAwait(context.engine.data.get(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: key)))
        return (entry ?? nil)?.get(T.self)
    }

    // MARK: - Appearance

    private static let builtinThemes: [(String, PresentationBuiltinThemeReference)] = [
        ("day_classic", .dayClassic), ("day", .day), ("night", .night), ("night_tinted", .nightAccent),
    ]

    /// ThemeSettingsController `selectThemeImpl` 1253–1328 for a built-in theme: applyTheme (no cloud theme), then
    /// updatePresentationThemeSettingsInteractively with the auto-night theme rule. The crossfade is the screen's own.
    // blocked_by: appearance.night_mode / appearance.auto_night when presentationData.autoNightModeTriggered — the
    // theme list then offers only [.builtin(.nightAccent), .builtin(.night)] (ThemeSettingsController ~1136).
    private static func theme() -> RelaySettingsEntry? {
        return self.make("appearance.theme", read: { context in
            // The selected theme as the screen shows it (ThemeSettingsController ~1124–1132).
            let settings = await self.sharedTheme(context)
            let reference: PresentationThemeReference
            if context.sharedContext.currentPresentationData.with({ $0 }).autoNightModeTriggered, settings.theme.emoticon == nil {
                reference = settings.automaticThemeSwitchSetting.theme
            } else {
                reference = settings.theme
            }
            if case let .builtin(builtin) = reference, let item = self.builtinThemes.first(where: { $0.1 == builtin }) {
                return item.0
            }
            return "custom"
        }, apply: { context, input in
            guard let value = self.optionValue(input), let builtin = self.builtinThemes.first(where: { $0.0 == value })?.1 else {
                return .failed("bad_value")
            }
            let theme: PresentationThemeReference = .builtin(builtin)
            if context.sharedContext.currentPresentationData.with({ $0 }).autoNightModeTriggered, [.day, .dayClassic].contains(builtin) {
                return .failed("row_disabled:appearance.night_mode: only night themes are offered while the night theme is on")
            }
            guard let presentationTheme = makePresentationTheme(mediaBox: context.sharedContext.accountManager.mediaBox, themeReference: theme) else {
                return .failed("theme_unavailable")
            }
            // The screen resolves the theme's default wallpaper first (it fills the wallpaper cache); a built-in
            // theme does not use the result, so it is awaited with a limit rather than forever.
            if case let .file(file) = presentationTheme.chat.defaultWallpaper, file.id == 0 {
                let _ = await relayAwait(cachedWallpaper(engine: context.engine, network: context.account.network, slug: file.slug, settings: file.settings)
                |> timeout(5.0, queue: Queue.mainQueue(), alternate: .single(nil)))
            }
            let _ = applyTheme(accountManager: context.sharedContext.accountManager, account: context.account, theme: nil).start()
            await relayRun(updatePresentationThemeSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                var updatedAutomaticThemeSwitchSetting = current.automaticThemeSwitchSetting
                if [.day, .dayClassic].contains(builtin) {
                    if updatedAutomaticThemeSwitchSetting.theme.emoticon != nil || [.builtin(.dayClassic), .builtin(.day)].contains(updatedAutomaticThemeSwitchSetting.theme.generalThemeReference) {
                        updatedAutomaticThemeSwitchSetting.theme = .builtin(.night)
                    }
                } else {
                    updatedAutomaticThemeSwitchSetting.theme = theme
                }
                return current.withUpdatedTheme(theme).withUpdatedAutomaticThemeSwitchSetting(updatedAutomaticThemeSwitchSetting)
            }))
            return .applied
        })
    }

    /// ThemeSettingsController `toggleNightTheme` 590–596: automaticThemeSwitchSetting.force.
    // blocked_by: appearance.auto_night when presentationData.autoNightModeTriggered &&
    // !presentationThemeSettings.automaticThemeSwitchSetting.force (the row's `enabled`, ThemeSettingsController 456:
    // `!presentationData.autoNightModeTriggered || presentationThemeSettings.automaticThemeSwitchSetting.force`).
    private static func nightMode() -> RelaySettingsEntry? {
        var entry = self.make("appearance.night_mode", read: { context in
            return await self.sharedTheme(context).automaticThemeSwitchSetting.force
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            let settings = await self.sharedTheme(context)
            if context.sharedContext.currentPresentationData.with({ $0 }).autoNightModeTriggered && !settings.automaticThemeSwitchSetting.force {
                return .failed("row_disabled:appearance.auto_night: the automatic night theme is on now")
            }
            await relayRun(updatePresentationThemeSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                var current = current
                current.automaticThemeSwitchSetting.force = value
                return current
            }))
            return .applied
        })
        // Refused either way while the automatic night theme holds the row (the row is disabled): «off» while the
        // system made the app dark must not read as done (rc-2 QA AGEN-010), and a read says enabled: false.
        entry?.blockedBy = { context in
            let settings = await self.sharedTheme(context)
            if context.sharedContext.currentPresentationData.with({ $0 }).autoNightModeTriggered && !settings.automaticThemeSwitchSetting.force {
                return "appearance.auto_night"
            }
            return nil
        }
        return entry
    }

    /// ThemeAutoNightSettingsController `updateMode` 417–448 through `updateSettings` 370 (persisted only when
    /// `areSettingsValid`); Scheduled starts at the location's sunset/sunrise and waits for `forceUpdateLocation` 384.
    private static func autoNight() -> RelaySettingsEntry? {
        return self.make("appearance.auto_night", read: { context in
            switch await self.sharedTheme(context).automaticThemeSwitchSetting.trigger {
            case .system:
                return "system"
            case .explicitNone:
                return "off"
            case .timeBased:
                return "scheduled"
            case .brightness:
                return "brightness"
            }
        }, apply: { context, input in
            guard let value = self.optionValue(input) else {
                return .failed("bad_value")
            }
            let current = await self.sharedTheme(context).automaticThemeSwitchSetting
            let trigger: AutomaticThemeSwitchTrigger
            switch value {
            case "system":
                trigger = .system
            case "off":
                trigger = .explicitNone
            case "brightness":
                if case .brightness = current.trigger {
                    return .applied
                }
                trigger = .brightness(threshold: 0.2)
            case "scheduled":
                if case .timeBased = current.trigger {
                    return .applied
                }
                // `.automatic(0, 0, "")` is not valid until the location comes: the screen keeps it staged and saves
                // the located one (forceUpdateLocation 384–415).
                guard let location = await self.currentLocation(context) else {
                    return .failed("location_unavailable")
                }
                trigger = .timeBased(setting: .automatic(latitude: location.latitude, longitude: location.longitude, localizedName: location.name))
            default:
                return .failed("bad_value")
            }
            await relayRun(updatePresentationThemeSettingsInteractively(accountManager: context.sharedContext.accountManager, { settings in
                var settings = settings
                settings.automaticThemeSwitchSetting.trigger = trigger
                return settings
            }))
            return .applied
        })
    }

    /// ThemeAutoNightSettingsController `forceUpdateLocation` 384–415: one precise foreground fix, reverse geocoded.
    private static func currentLocation(_ context: AccountContext) async -> (latitude: Double, longitude: Double, name: String)? {
        guard let locationManager = context.sharedContext.locationManager else {
            return nil
        }
        let coordinates = Signal<(Double, Double), NoError> { subscriber in
            return locationManager.push(mode: DeviceLocationMode.preciseForeground, updated: { location, _ in
                subscriber.putNext((location.coordinate.latitude, location.coordinate.longitude))
                subscriber.putCompletion()
            })
        }
        let geocoded = coordinates
        |> mapToSignal { coordinates -> Signal<(latitude: Double, longitude: Double, name: String)?, NoError> in
            return reverseGeocodeLocation(latitude: coordinates.0, longitude: coordinates.1)
            |> map { locality -> (latitude: Double, longitude: Double, name: String)? in
                return (latitude: coordinates.0, longitude: coordinates.1, name: locality?.city ?? "")
            }
        }
        let result = await relayAwait(geocoded |> take(1) |> timeout(20.0, queue: Queue.mainQueue(), alternate: .single(nil)))
        return result ?? nil
    }

    private static let fontSizes: [(String, PresentationFontSize)] = [
        ("xsmall", .extraSmall), ("small", .small), ("medium", .medium), ("regular", .regular), ("large", .large),
        ("xlarge", .extraLarge), ("xxlarge", .extraLargeX2),
    ]

    /// TextSizeSelectionController `apply` 704–715 (useSystemFont, fontSize, listsFontSize). "System" is the screen's
    /// Use System Size switch on (the sizes kept); a size turns it off and sets both sizes, as the slider does in its
    /// chat and list modes.
    private static func textSize() -> RelaySettingsEntry? {
        return self.make("appearance.text_size", read: { context in
            let settings = await self.sharedTheme(context)
            if settings.useSystemFont {
                return "system"
            }
            return self.fontSizes.first(where: { $0.1 == settings.fontSize })?.0
        }, apply: { context, input in
            guard let value = self.optionValue(input) else {
                return .failed("bad_value")
            }
            let size: PresentationFontSize?
            if value == "system" {
                size = nil
            } else if let item = self.fontSizes.first(where: { $0.0 == value }) {
                size = item.1
            } else {
                return .failed("bad_value")
            }
            await relayRun(updatePresentationThemeSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                var current = current
                if let size {
                    current.useSystemFont = false
                    current.fontSize = size
                    current.listsFontSize = size
                } else {
                    current.useSystemFont = true
                }
                return current
            }))
            return .applied
        })
    }

    /// BubbleSettingsController: the radius slider (8…16, step 2) sets mainRadius and auxiliaryRadius = value / 2
    /// (~122), `apply` 382 saves chatBubbleSettings.
    private static func messageCorners() -> RelaySettingsEntry? {
        return self.make("appearance.message_corners", read: { context in
            return Int(await self.sharedTheme(context).chatBubbleSettings.mainRadius)
        }, apply: { context, input in
            guard case let .int(value) = input, value >= 8, value <= 16, value % 2 == 0 else {
                return .failed("bad_value: 8, 10, 12, 14 or 16")
            }
            await relayRun(updatePresentationThemeSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                var current = current
                current.chatBubbleSettings.mainRadius = Int32(value)
                current.chatBubbleSettings.auxiliaryRadius = Int32(value / 2)
                return current
            }))
            return .applied
        })
    }

    /// ThemeSettingsController `toggleShowNextMediaOnTap` 624–627.
    private static func nextMediaOnTap() -> RelaySettingsEntry? {
        return self.make("appearance.next_media_on_tap", read: { context in
            return (await relayShared(context, ApplicationSpecificSharedDataKeys.mediaDisplaySettings, MediaDisplaySettings.self) ?? MediaDisplaySettings.defaultSettings).showNextMediaOnTap
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            await relayRun(updateMediaDisplaySettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                return current.withUpdatedShowNextMediaOnTap(value)
            }))
            return .applied
        })
    }

    // MARK: - Notifications (Mattermost notify_props)

    /// The preferences the Push and Mentions screen shows (MattermostProfile.notificationPreferences, filled by the
    /// sync from the own user).
    private static func notificationPreferences(_ context: AccountContext) async -> UserNotificationPreferences? {
        return await relayAwaitValue(MattermostProfile.notificationPreferences(accountId: context.account.id))
    }

    /// mattermostNotificationPreferencesController's `save` (MattermostProfileControllers ~466): the current
    /// preferences changed, then MattermostProfile.setNotificationPreferences.
    private static func saveNotificationPreferences(_ context: AccountContext, _ change: (inout UserNotificationPreferences) -> Void) async -> RelaySettingApplyResult {
        guard var preferences = await self.notificationPreferences(context) else {
            return .failed("unavailable: the server's notification settings are not loaded")
        }
        change(&preferences)
        if let error = await relayFinish(MattermostProfile.setNotificationPreferences(accountId: context.account.id, preferences)) {
            return .failed(error)
        }
        return .applied
    }

    /// `setPush` (MattermostProfileControllers ~495).
    private static func notificationsPush() -> RelaySettingsEntry? {
        return self.make("notifications.push", read: { context in
            return await self.notificationPreferences(context)?.push.rawValue
        }, apply: { context, input in
            guard let value = self.optionValue(input).flatMap(PushLevel.init(rawValue:)) else {
                return .failed("bad_value")
            }
            return await self.saveNotificationPreferences(context) { $0.push = value }
        })
    }

    /// `setPushStatus` (~497).
    // blocked_by: notifications.push when preferences.push == .none (the section is hidden, MattermostProfileControllers ~532).
    private static func notificationsPushWhen() -> RelaySettingsEntry? {
        return self.make("notifications.push_when", read: { context in
            return await self.notificationPreferences(context)?.pushStatus.rawValue
        }, apply: { context, input in
            guard let value = self.optionValue(input).flatMap(UserNotificationPreferences.PushStatus.init(rawValue:)) else {
                return .failed("bad_value")
            }
            return await self.saveNotificationPreferences(context) { $0.pushStatus = value }
        })
    }

    /// `setThreads` (~499): all ↔ mention.
    // blocked_by: notifications.push when preferences.push != .mention (the row shows only when
    // `MattermostProfile.usesCollapsedThreads(accountId:) && preferences.push == .mention`, ~539).
    private static func notificationsThreadReplies() -> RelaySettingsEntry? {
        return self.make("notifications.thread_replies", read: { context in
            return await self.notificationPreferences(context).map { $0.pushThreads == .all }
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            return await self.saveNotificationPreferences(context) { $0.pushThreads = value ? .all : .mention }
        }, available: { context in
            return MattermostProfile.usesCollapsedThreads(accountId: context.account.id)
        })
    }

    /// `setFirstName` (~501). The row exists only when the user has a first name (~545).
    private static func notificationsMentionFirstName() -> RelaySettingsEntry? {
        return self.make("notifications.mention_first_name", read: { context in
            return await self.notificationPreferences(context)?.firstNameMentions
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            return await self.saveNotificationPreferences(context) { $0.firstNameMentions = value }
        }, available: { context in
            if let firstName = MattermostProfile.currentOwnProfileFields(accountId: context.account.id)?.firstName, !firstName.isEmpty {
                return true
            }
            return false
        })
    }

    /// `setChannelWide` (~503).
    private static func notificationsMentionChannel() -> RelaySettingsEntry? {
        return self.make("notifications.mention_channel", read: { context in
            return await self.notificationPreferences(context)?.channelMentions
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            return await self.saveNotificationPreferences(context) { $0.channelMentions = value }
        })
    }

    /// `commitKeywords` (~511): the field's text parsed by UserNotificationPreferences.parseMentionKeys, saved only
    /// when the keys differ.
    private static func notificationsKeywords() -> RelaySettingsEntry? {
        return self.make("notifications.keywords", read: { context in
            return await self.notificationPreferences(context)?.mentionKeys.joined(separator: ", ")
        }, apply: { context, input in
            guard case let .string(text) = input else {
                return .failed("bad_value")
            }
            let keys = UserNotificationPreferences.parseMentionKeys(text)
            if keys == (await self.notificationPreferences(context))?.mentionKeys {
                return .applied
            }
            return await self.saveNotificationPreferences(context) { $0.mentionKeys = keys }
        })
    }

    /// NotificationsAndSoundsController `updateInAppSounds` / `updateInAppVibration` / `updateInAppPreviews` 744–761.
    private static func inAppNotification(_ id: String, _ keyPath: WritableKeyPath<InAppNotificationSettings, Bool>) -> RelaySettingsEntry? {
        return self.make(id, read: { context in
            return await self.sharedInApp(context)[keyPath: keyPath]
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            await relayRun(updateInAppNotificationSettingsInteractively(accountManager: context.sharedContext.accountManager, { settings in
                var settings = settings
                settings[keyPath: keyPath] = value
                return settings
            }))
            return .applied
        })
    }

    /// NotificationsAndSoundsController `updateTotalUnreadCountCategory` 781–786: messages ↔ chats.
    private static func badgeMessages() -> RelaySettingsEntry? {
        return self.make("notifications.badge_messages", read: { context in
            return await self.sharedInApp(context).totalUnreadCountDisplayCategory == .messages
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            await relayRun(updateInAppNotificationSettingsInteractively(accountManager: context.sharedContext.accountManager, { settings in
                var settings = settings
                settings.totalUnreadCountDisplayCategory = value ? .messages : .chats
                return settings
            }))
            return .applied
        })
    }

    // MARK: - Data and Storage

    /// The Auto-Download Media switch of the cellular / Wi-Fi page (AutodownloadConnectionTypeController
    /// `toggleMaster` 323–334), the page the Data and Storage row opens.
    private static func autoDownload(_ id: String, cellular: Bool) -> RelaySettingsEntry? {
        return self.make(id, read: { context in
            let settings = await self.sharedAutoDownload(context)
            return cellular ? settings.cellular.enabled : settings.wifi.enabled
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            await relayRun(updateMediaDownloadSettingsInteractively(accountManager: context.sharedContext.accountManager, { settings in
                var settings = settings
                if cellular {
                    settings.cellular.enabled = value
                } else {
                    settings.wifi.enabled = value
                }
                return settings
            }))
            return .applied
        })
    }

    /// DataAndStorageSettingsController `toggleSaveEditedPhotos` 876–879.
    private static func saveEditedPhotos() -> RelaySettingsEntry? {
        return self.make("data.save_edited_photos", read: { context in
            return (await relayShared(context, ApplicationSpecificSharedDataKeys.generatedMediaStoreSettings, GeneratedMediaStoreSettings.self) ?? GeneratedMediaStoreSettings.defaultSettings).storeEditedPhotos
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            await relayRun(updateGeneratedMediaStoreSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                return current.withUpdatedStoreEditedPhotos(value)
            }))
            return .applied
        })
    }

    /// DataAndStorageSettingsController `togglePauseMusicOnRecording` 880–883.
    private static func pauseMusicOnRecording() -> RelaySettingsEntry? {
        return self.make("data.pause_music_on_recording", read: { context in
            return await self.sharedMediaInput(context).pauseMusicOnRecording
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            await relayRun(updateMediaInputSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                return current.withUpdatedPauseMusicOnRecording(value)
            }))
            return .applied
        })
    }

    /// DataAndStorageSettingsController `toggleRaiseToListen` 884–887.
    private static func raiseToListen() -> RelaySettingsEntry? {
        return self.make("data.raise_to_listen", read: { context in
            return await self.sharedMediaInput(context).enableRaiseToSpeak
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            await relayRun(updateMediaInputSettingsInteractively(accountManager: context.sharedContext.accountManager, {
                $0.withUpdatedEnableRaiseToSpeak(value)
            }))
            return .applied
        })
    }

    private static let keepMediaValues: [(String, Int32)] = [
        ("forever", Int32.max), ("1m", 31 * 24 * 60 * 60), ("1w", 7 * 24 * 60 * 60), ("1d", 1 * 24 * 60 * 60),
    ]
    /// The Keep Media rows whose menus offer the catalog's presets (StorageUsageScreen 3227–3232); Stories' menu has
    /// other presets (7/2/1 days) and is left alone.
    private static let keepMediaCategories: [CacheStorageSettings.PeerStorageCategory] = [.privateChats, .groups, .channels]

    /// StorageUsageScreen `openKeepMediaCategory` `applyValue` 3207–3213, for each chat category (the screen has one
    /// row per category, no general row): categoryStorageTimeout[category] = value.
    private static func keepMedia() -> RelaySettingsEntry? {
        return self.make("storage.keep_media", read: { context in
            let settings = await self.sharedCache(context)
            let values = self.keepMediaCategories.map { settings.categoryStorageTimeout[$0] ?? Int32.max }
            guard let first = values.first, values.allSatisfy({ $0 == first }) else {
                return "mixed"
            }
            return self.keepMediaValues.first(where: { $0.1 == first })?.0 ?? "custom"
        }, apply: { context, input in
            guard let value = self.optionValue(input), let timeout = self.keepMediaValues.first(where: { $0.0 == value })?.1 else {
                return .failed("bad_value")
            }
            let categories = self.keepMediaCategories
            await relayRun(updateCacheStorageSettingsInteractively(accountManager: context.sharedContext.accountManager, { cacheSettings in
                var cacheSettings = cacheSettings
                for category in categories {
                    cacheSettings.categoryStorageTimeout[category] = timeout
                }
                return cacheSettings
            }))
            return .applied
        })
    }

    /// StorageKeepSizeComponent's `maximumCacheSizeValues` (private there): the slider's four stops by disk size.
    private static func maximumCacheSizeValues() -> [Int32] {
        var diskSpace: Int64 = 0
        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory() as String) {
            diskSpace = (attributes[FileAttributeKey.systemSize] as? NSNumber)?.int64Value ?? 0
        }
        if diskSpace > 100 * 1024 * 1024 * 1024 {
            return [5, 20, 50, Int32.max]
        } else if diskSpace > 50 * 1024 * 1024 * 1024 {
            return [5, 16, 32, Int32.max]
        } else if diskSpace > 24 * 1024 * 1024 * 1024 {
            return [2, 8, 16, Int32.max]
        } else {
            return [1, 4, 8, Int32.max]
        }
    }

    private static func maxCacheValueId(_ value: Int32) -> String {
        // StorageKeepSizeComponent `stringForCacheSize`: above 100 GB reads "No Limit".
        return value > 100 ? "unlimited" : "\(value)gb"
    }

    /// StorageUsageScreen's Maximum Cache Size slider `updateValue` 1984–1993: defaultCacheStorageLimitGigabytes =
    /// max(5, value). The stops depend on the disk (5/20/50 GB on most phones), so the options are this device's.
    private static func maxCache() -> RelaySettingsEntry? {
        return self.make("storage.max_cache", read: { context in
            return self.maxCacheValueId(await self.sharedCache(context).defaultCacheStorageLimitGigabytes)
        }, apply: { context, input in
            let stops = self.maximumCacheSizeValues()
            guard let value = self.optionValue(input), let size = stops.first(where: { self.maxCacheValueId($0) == value }) else {
                return .failed("bad_value: " + stops.map { self.maxCacheValueId($0) }.joined(separator: ", "))
            }
            let limit = max(5, size)
            await relayRun(updateCacheStorageSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                var current = current
                current.defaultCacheStorageLimitGigabytes = limit
                return current
            }))
            return .applied
        }, options: { _ in
            return self.maximumCacheSizeValues().map { size -> RelaySettingOption in
                if size == Int32.max {
                    return RelaySettingOption("unlimited", "Без ограничений", "No Limit")
                }
                return RelaySettingOption("\(size)gb", "\(size) ГБ", "\(size) GB")
            }
        })
    }

    // MARK: - Power saving

    /// EnergySavingSettingsScreen `updateThreshold` 270–276: activationThreshold = max(4, min(96, value)); 4 or less
    /// reads "never", 96 or more "always" (entries 226–243). "When Low" keeps a threshold already between them, else
    /// takes EnergyUsageSettings.default's (15%).
    private static func powerMode() -> RelaySettingsEntry? {
        return self.make("power.mode", read: { context in
            let threshold = await self.sharedAutoDownload(context).energyUsageSettings.activationThreshold
            if threshold <= 4 {
                return "off"
            } else if threshold >= 96 {
                return "always"
            }
            return "auto"
        }, apply: { context, input in
            guard let value = self.optionValue(input) else {
                return .failed("bad_value")
            }
            let current = await self.sharedAutoDownload(context).energyUsageSettings.activationThreshold
            let threshold: Int32
            switch value {
            case "off":
                threshold = 4
            case "always":
                threshold = 96
            case "auto":
                if current > 4 && current < 96 {
                    return .applied
                }
                threshold = EnergyUsageSettings.default.activationThreshold
            default:
                return .failed("bad_value")
            }
            await relayRun(updateMediaDownloadSettingsInteractively(accountManager: context.sharedContext.accountManager, { settings in
                var settings = settings
                settings.energyUsageSettings.activationThreshold = max(4, min(96, threshold))
                return settings
            }))
            return .applied
        })
    }

    /// EnergySavingSettingsScreen entries 245–258: the option rows are enabled (and show their value) only when power
    /// saving is off now.
    private static func powerItemsEnabled(_ settings: MediaAutoDownloadSettings) -> Bool {
        let threshold = settings.energyUsageSettings.activationThreshold
        if threshold <= 4 {
            return true
        } else if threshold >= 96 {
            return false
        }
        return !automaticEnergyUsageShouldBeOnNow(settings: settings)
    }

    /// EnergySavingSettingsScreen `toggleItem` 277–283 (the row's key path), setting the value instead of flipping it.
    // blocked_by: power.mode when !itemsEnabled, i.e. activationThreshold >= 96 || (activationThreshold > 4 &&
    // automaticEnergyUsageShouldBeOnNow(settings: settings)) (EnergySavingSettingsScreen 245–253).
    private static func powerItem(_ id: String, _ keyPath: WritableKeyPath<EnergyUsageSettings, Bool>) -> RelaySettingsEntry? {
        return self.make(id, read: { context in
            let settings = await self.sharedAutoDownload(context)
            return settings.energyUsageSettings[keyPath: keyPath] && self.powerItemsEnabled(settings)
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            let settings = await self.sharedAutoDownload(context)
            if !self.powerItemsEnabled(settings) {
                return .failed("row_disabled:power.mode: power saving is on")
            }
            await relayRun(updateMediaDownloadSettingsInteractively(accountManager: context.sharedContext.accountManager, { settings in
                var settings = settings
                settings.energyUsageSettings[keyPath: keyPath] = value
                return settings
            }))
            return .applied
        })
    }

    // MARK: - Language

    /// LocalizationListControllerNode `selectLocalization` 766–777 for an official (bundled) pack:
    /// downloadAndApplyLocalization (Relay applies the bundled pack, Localizations.swift ~112), then
    /// refreshAttachMenuBots.
    private static func language() -> RelaySettingsEntry? {
        return self.make("language.app", read: { context in
            // The list's active language (LocalizationListControllerNode ~484–489): the chosen pack, else the
            // bundled one the system chose (Relay is always the Mattermost backend).
            if let settings = await relayShared(context, SharedDataKeys.localizationSettings, LocalizationSettings.self) {
                return settings.primaryComponent.languageCode
            }
            return context.sharedContext.currentPresentationData.with({ $0 }).strings.primaryComponent.languageCode
        }, apply: { context, input in
            guard let value = self.optionValue(input) else {
                return .failed("bad_value")
            }
            if let error = await relayFinish(context.engine.localization.downloadAndApplyLocalization(accountManager: context.sharedContext.accountManager, languageCode: value)) {
                return .failed(error)
            }
            context.engine.messages.refreshAttachMenuBots()
            return .applied
        })
    }

    // MARK: - Privacy and Security

    /// WebBrowserSettingsController `updateDefaultBrowser` 387–397: a browser writes the local default
    /// (updateWebBrowserSettingsInteractively) then the account's openExternalBrowser (updateRemoteWebBrowserSettings);
    /// the in-app browser only the latter.
    // TODO(agent-control): openExternalBrowser (what the screen checks, entries 328–336, and what OpenUrl.swift ~286
    // follows) is written only from that Telegram API call's answer, which Relay's server never gives ("the remote
    // half is dead"), so after a set the read-back stays where it was, exactly as a tap leaves the screen.
    private static func openLinksIn() -> RelaySettingsEntry? {
        return self.make("privacy.open_links_in", read: { context in
            let local = await relayShared(context, ApplicationSpecificSharedDataKeys.webBrowserSettings, WebBrowserSettings.self) ?? WebBrowserSettings.defaultSettings
            let account = await self.accountPreference(context, PreferencesKeys.webBrowserSettings, AccountWebBrowserSettings.self) ?? AccountWebBrowserSettings.defaultSettings
            if !account.openExternalBrowser {
                return "in_app"
            }
            // OpenUrl.swift 297–300: no default browser means Safari.
            return local.defaultWebBrowser ?? "safari"
        }, apply: { context, input in
            guard let value = self.optionValue(input) else {
                return .failed("bad_value")
            }
            if value == "in_app" {
                let _ = updateRemoteWebBrowserSettings(postbox: context.account.postbox, network: context.account.network, openExternalBrowser: false).start()
                return .applied
            }
            let options = availableOpenInOptions(context: context, item: .url(url: "https://telegram.org"))
            guard options.contains(where: { $0.identifier == value }) else {
                return .failed("bad_value: " + (["in_app"] + options.map(\.identifier)).joined(separator: ", "))
            }
            await relayRun(updateWebBrowserSettingsInteractively(accountManager: context.sharedContext.accountManager, {
                $0.withUpdatedDefaultWebBrowser(value)
            }))
            let _ = updateRemoteWebBrowserSettings(postbox: context.account.postbox, network: context.account.network, openExternalBrowser: true).start()
            return .applied
        }, options: { context in
            // The screen's list (entries 328–337): the in-app browser, then the browsers installed.
            var result: [RelaySettingOption] = []
            if let inApp = RelaySettingsCatalog.descriptor("privacy.open_links_in")?.option("in_app") {
                result.append(inApp)
            }
            for option in availableOpenInOptions(context: context, item: .url(url: "https://telegram.org")) {
                result.append(RelaySettingOption(option.identifier, option.title, option.title))
            }
            return result
        })
    }

    // MARK: - Account

    private static func ownStatus(_ context: AccountContext) async -> MattermostOwnStatus? {
        if let status = MattermostProfile.currentOwnStatus(accountId: context.account.id) {
            return status
        }
        return await relayAwaitValue(MattermostProfile.ownStatus(accountId: context.account.id))
    }

    /// mattermostStatusController `apply` (MattermostStatusControllers 336–360): MattermostProfile.setStatus.
    private static func setStatus(_ context: AccountContext, _ status: MattermostOwnStatus.Status, _ duration: DoNotDisturbDuration) async -> RelaySettingApplyResult {
        if let error = await relayFinish(MattermostProfile.setStatus(accountId: context.account.id, status, doNotDisturb: duration)) {
            return .failed(error)
        }
        return .applied
    }

    /// `select` (~362): online and away with no end; Do Not Disturb opens the durations there, the first of which
    /// is "Don't clear" (DoNotDisturbDuration.presets), which is what a bare "dnd" sets.
    private static func accountStatus() -> RelaySettingsEntry? {
        return self.make("account.status", read: { context in
            return await self.ownStatus(context)?.status.rawValue
        }, apply: { context, input in
            guard let value = self.optionValue(input), let status = MattermostOwnStatus.Status(rawValue: value) else {
                return .failed("bad_value")
            }
            return await self.setStatus(context, status, .indefinitely)
        })
    }

    /// `selectDoNotDisturb` (~372): setStatus(.dnd, duration). Off is what the screen does to end it: Online.
    private static func accountDoNotDisturb() -> RelaySettingsEntry? {
        return self.make("account.dnd", read: { context in
            guard let status = await self.ownStatus(context), status.status == .dnd else {
                return "off"
            }
            // A running DND reads as its end (the preset it was set with is not kept).
            if let end = status.dndEnd {
                return relayUntilValue(end)
            }
            return "on"
        }, apply: { context, input in
            guard let value = self.optionValue(input) else {
                return .failed("bad_value")
            }
            let duration: DoNotDisturbDuration
            switch value {
            case "off":
                guard let status = await self.ownStatus(context), status.status == .dnd else {
                    return .applied
                }
                return await self.setStatus(context, .online, .indefinitely)
            case "30m":
                duration = .thirtyMinutes
            case "1h":
                duration = .oneHour
            case "2h":
                duration = .twoHours
            case "tomorrow":
                duration = .tomorrow
            case "on":
                duration = .indefinitely
            default:
                // A read-back (`until <ISO>`): the same end again (Undo, and the skill's «set previous»).
                guard let until = relayUntilDate(value), until > Date() else {
                    return .failed("bad_value")
                }
                duration = .until(until)
            }
            return await self.setStatus(context, .dnd, duration)
        })
    }

    /// "<emoji> <text>": the first token is the emoji when it is one (Unicode or `:name:`), the rest the text.
    private static func parseCustomStatus(_ value: String) -> (emojiName: String, text: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(":") {
            let token = trimmed.prefix(while: { !$0.isWhitespace })
            if token.count > 2, token.hasSuffix(":"), let name = MattermostCustomStatus.emojiName(forDisplayEmoji: String(token)) {
                return (name, String(trimmed.dropFirst(token.count)).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        if let first = trimmed.first, let name = MattermostCustomStatus.emojiName(forDisplayEmoji: String(first)) {
            return (name, String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return ("", trimmed)
    }

    /// mattermostCustomStatusController `submit` (MattermostStatusControllers 729–741): nothing → clearCustomStatus;
    /// else setCustomStatus with the screen's duration (the current status's, else Today: ~677–688). The text field
    /// holds CustomStatusRules.textMaxLength characters.
    private static func accountCustomStatus() -> RelaySettingsEntry? {
        return self.make("account.custom_status", read: { context in
            guard let custom = await self.ownStatus(context)?.customStatus else {
                return ""
            }
            if custom.emojiName.isEmpty {
                return custom.text
            }
            return (custom.emoji + " " + custom.text).trimmingCharacters(in: .whitespaces)
        }, apply: { context, input in
            guard case let .string(value) = input else {
                return .failed("bad_value")
            }
            let accountId = context.account.id
            let parsed = self.parseCustomStatus(value)
            let text = String(parsed.text.prefix(CustomStatusRules.textMaxLength))
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && parsed.emojiName.isEmpty {
                if let error = await relayFinish(MattermostProfile.clearCustomStatus(accountId: accountId)) {
                    return .failed(error)
                }
                return .applied
            }
            var duration: CustomStatusDuration = .today
            if let current = MattermostProfile.currentOwnStatus(accountId: accountId)?.customStatus {
                if current.duration == "date_and_time", let expiresAt = current.expiresAt {
                    duration = .dateAndTime(expiresAt)
                } else {
                    duration = CustomStatusDuration(apiValue: current.duration) ?? .dontClear
                }
            }
            if let error = await relayFinish(MattermostProfile.setCustomStatus(accountId: accountId, emojiName: parsed.emojiName, text: text, duration: duration)) {
                return .failed(error)
            }
            return .applied
        }, available: { context in
            // The row's condition (MattermostProfileSettings 42): the server allows custom statuses.
            return MattermostProfile.currentOwnProfileFields(accountId: context.account.id)?.customStatusesEnabled ?? true
        })
    }

    /// Read-only: the account's server as Settings and the account switcher name it (MattermostUIHooks
    /// .accountServerLabel → MattermostSync.serverLabel: "Site · host", or the host).
    private static func accountServer() -> RelaySettingsEntry? {
        return self.make("account.server", read: { context in
            return MattermostUIHooks.accountServerLabel?(context.account.peerId) ?? ""
        }, apply: { _, _ in
            return .failed("not_settable")
        })
    }

    // MARK: - Relay: cloud browser

    /// RelayCloudBrowserController's `relayCloudSettingsKey` (private there; RelayAgentCloud.swift reads the same key).
    private static let cloudSettingsKey: EngineDataBuffer = applicationSpecificPreferencesKey(1002)

    /// The request the screen is given (PeerInfoScreenSettingsActions ~221).
    private static func cloudRequest(_ context: AccountContext, _ method: String, _ path: String, _ body: Data?) async -> (status: Int, body: Data)? {
        return await MattermostSync.agentBrowserRequest(accountId: context.account.id, method: method, path: path, body: body, timeout: 10.0)
    }

    /// The screen's `saveCache`: the server's answer where the agent session reads it.
    private static func cloudSave(_ context: AccountContext, _ cache: CloudSettingsCache) async {
        let _ = await relayAwait(context.engine.preferences.update(id: self.cloudSettingsKey, { _ in
            return EnginePreferencesEntry(cache)
        }))
    }

    /// RelayCloudBrowserController `fetch` (~264–292): the cache, then GET config and (when usable) GET settings,
    /// saved. The cache alone when the server cannot be reached.
    private static func cloudFetch(_ context: AccountContext) async -> CloudSettingsCache {
        var cache = await self.accountPreference(context, self.cloudSettingsKey, CloudSettingsCache.self) ?? CloudSettingsCache()
        // One fetch serves a whole command (list asks `available` and `read` of two rows; each fetch is up to two
        // requests of 10 s, past Hermes's 15 s list timeout on a slow server).
        if cache.config != nil, cache.savedAt > 0, Int64(Date().timeIntervalSince1970 * 1000.0) - cache.savedAt < 20_000 {
            return cache
        }
        guard let configResponse = await self.cloudRequest(context, "GET", CloudPaths.config, nil), configResponse.status == 200 else {
            return cache
        }
        cache.config = CloudConfig.decode(configBody: configResponse.body) ?? CloudConfig()
        if cache.config?.available == true, cache.config?.allowed == true, let response = await self.cloudRequest(context, "GET", CloudPaths.settings, nil), response.status == 200, let settings = try? JSONDecoder().decode(CloudSettings.self, from: response.body) {
            cache.settings = settings
        }
        cache.savedAt = Int64(Date().timeIntervalSince1970 * 1000.0)
        await self.cloudSave(context, cache)
        return cache
    }

    /// The screen's `usable` (entries ~203–208): the server offers it and lets this account use it.
    private static func cloudUsable(_ cache: CloudSettingsCache) -> Bool {
        return (cache.config?.available ?? false) && (cache.config?.allowed ?? false)
    }

    /// RelayCloudBrowserController `put` (~294–326): PUT /v2/cloud/settings; on success the server's settings (else
    /// the change) saved to the cache; refused: 403 not enabled, else not saved.
    private static func cloudPut(_ context: AccountContext, _ cache: CloudSettingsCache, _ update: CloudSettingsUpdate, _ change: (inout CloudSettings) -> Void) async -> RelaySettingApplyResult {
        var cache = cache
        change(&cache.settings)
        let response = await self.cloudRequest(context, "PUT", CloudPaths.settings, JSONEncoder.cloud(update))
        guard let response, response.status < 300 else {
            return .failed(response?.status == 403 ? "not_enabled" : "not_saved")
        }
        if let settings = try? JSONDecoder().decode(CloudSettings.self, from: response.body) {
            cache.settings = settings
        }
        cache.savedAt = Int64(Date().timeIntervalSince1970 * 1000.0)
        await self.cloudSave(context, cache)
        return .applied
    }

    /// The screen's `toggle` (~328): enabled, set by the person. Shown on when usable && enabled.
    private static func cloudBrowser() -> RelaySettingsEntry? {
        return self.make("relay.cloud_browser", read: { context in
            let cache = await self.cloudFetch(context)
            return self.cloudUsable(cache) && cache.settings.enabled
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            let cache = await self.cloudFetch(context)
            guard self.cloudUsable(cache) else {
                return .failed("row_disabled: not available on this server")
            }
            return await self.cloudPut(context, cache, CloudSettingsUpdate(enabled: value)) { settings in
                settings.enabled = value
                settings.setByPerson = true
            }
        }, available: { context in
            let cache = await self.cloudFetch(context)
            return self.cloudUsable(cache)
        })
    }

    /// The screen's `selectTier` (~333).
    // blocked_by: relay.cloud_browser when !(usable && settings.enabled) (the tier rows' `enabled`, entries ~226).
    private static func cloudBrowserEngine() -> RelaySettingsEntry? {
        return self.make("relay.cloud_browser.engine", read: { context in
            return await self.cloudFetch(context).settings.tier.rawValue
        }, apply: { context, input in
            guard let value = self.optionValue(input), let tier = CloudTier(rawValue: value) else {
                return .failed("bad_value")
            }
            let cache = await self.cloudFetch(context)
            guard self.cloudUsable(cache) && cache.settings.enabled else {
                return .failed("row_disabled:relay.cloud_browser: the cloud browser is off")
            }
            return await self.cloudPut(context, cache, CloudSettingsUpdate(tier: tier)) { settings in
                settings.tier = tier
            }
        }, available: { context in
            let cache = await self.cloudFetch(context)
            return self.cloudUsable(cache)
        })
    }

    // MARK: - Relay: agent progress

    private static func agentProgress(_ context: AccountContext) async -> RelayAgentProgressPreferences {
        return await self.accountPreference(context, RelayAgentProgressPreferences.key, RelayAgentProgressPreferences.self) ?? RelayAgentProgressPreferences()
    }

    /// relayAgentProgressController's `update` closure (RelayAgentProgressController 169–179): engine.preferences.update
    /// with the change and changedAt stamped.
    private static func updateAgentProgress(_ context: AccountContext, _ f: @escaping (inout RelayAgentProgressPreferences) -> Void) async {
        let _ = await relayAwait(context.engine.preferences.update(id: RelayAgentProgressPreferences.key, { entry in
            var preferences = entry?.get(RelayAgentProgressPreferences.self) ?? RelayAgentProgressPreferences()
            f(&preferences)
            // The plugin keeps the newest change per person (another device's older choice never undoes it).
            preferences.changedAt = Int64(Date().timeIntervalSince1970 * 1000)
            return EnginePreferencesEntry(preferences)
        }))
    }

    /// The "summary" choice (~145): liveSummary.
    private static func agentProgressSummary() -> RelaySettingsEntry? {
        return self.make("relay.agent_progress.summary", read: { context in
            return await self.agentProgress(context).effectiveLiveSummary
        }, apply: { context, input in
            guard let value = self.optionValue(input), ["off", "rules", "llm"].contains(value) else {
                return .failed("bad_value")
            }
            await self.updateAgentProgress(context) { $0.liveSummary = value }
            return .applied
        })
    }

    /// The "cadence" choice (~147): summaryCadence.
    // blocked_by: relay.agent_progress.summary when preferences.effectiveLiveSummary == "off" (the section is hidden,
    // RelayAgentProgressController ~198).
    private static func agentProgressCadence() -> RelaySettingsEntry? {
        return self.make("relay.agent_progress.cadence", read: { context in
            return String(await self.agentProgress(context).effectiveCadence)
        }, apply: { context, input in
            guard let value = self.optionValue(input), ["5", "10"].contains(value), let cadence = Int32(value) else {
                return .failed("bad_value")
            }
            await self.updateAgentProgress(context) { $0.summaryCadence = cadence }
            return .applied
        })
    }

    /// The "reasoning" choice (~149): reasoningMode, and showReasoning unless hidden.
    private static func agentProgressReasoning() -> RelaySettingsEntry? {
        return self.make("relay.agent_progress.reasoning", read: { context in
            return await self.agentProgress(context).effectiveReasoningMode
        }, apply: { context, input in
            guard let value = self.optionValue(input), ["hidden", "short", "full"].contains(value) else {
                return .failed("bad_value")
            }
            await self.updateAgentProgress(context) { preferences in
                preferences.reasoningMode = value
                preferences.showReasoning = value != "hidden"
            }
            return .applied
        })
    }

    /// The "after" choice (~152): keepAfterAnswer = collapse.
    private static func agentProgressAfterAnswer() -> RelaySettingsEntry? {
        return self.make("relay.agent_progress.after_answer", read: { context in
            return (await self.agentProgress(context).keepAfterAnswer ?? true) ? "collapse" : "remove"
        }, apply: { context, input in
            guard let value = self.optionValue(input), ["collapse", "remove"].contains(value) else {
                return .failed("bad_value")
            }
            await self.updateAgentProgress(context) { $0.keepAfterAnswer = value == "collapse" }
            return .applied
        })
    }

    /// The details switch (~162): showDetails.
    private static func agentProgressDetails() -> RelaySettingsEntry? {
        return self.make("relay.agent_progress.details", read: { context in
            return await self.agentProgress(context).showDetails ?? true
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            await self.updateAgentProgress(context) { $0.showDetails = value }
            return .applied
        })
    }

    // MARK: - Relay: agent page (new rows)

    /// The agent status strip (RelayAgentStatusBar.enabled, UserDefaults `relay.agent.islandStatusBar`, on by default):
    /// the coordinator's setter writes the key and refreshes the island at once, as the debug remote's island-strip does.
    private static func statusStrip() -> RelaySettingsEntry? {
        return self.make("relay.status_strip", read: { _ in
            return RelayAgentBrowserCoordinator.agentStatusStripEnabled
        }, apply: { _, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            // The same key the debug remote's island-strip writes, and the island refreshed at once.
            RelayAgentBrowserCoordinator.agentStatusStripEnabled = value
            return .applied
        })
    }

    /// The floating otter (docs/relay-otter.md, decision 10; UserDefaults `relay.otter.enabled`, on by default): the
    /// same writer as the Settings switch, the otter's menu and its toast, so the window comes or goes at once.
    private static func otter() -> RelaySettingsEntry? {
        return self.make("relay.otter", read: { _ in
            return RelayOtter.enabled
        }, apply: { _, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            RelayOtter.shared.setEnabled(value)
            return .applied
        })
    }

    /// RelayLiveActivityController.enabled (RelayLiveActivityController 50–56): saved, and the activity refreshed.
    private static func liveActivity() -> RelaySettingsEntry? {
        return self.make("relay.live_activity", read: { _ in
            return RelayLiveActivityController.shared.enabled
        }, apply: { _, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            RelayLiveActivityController.shared.enabled = value
            return .applied
        })
    }

    /// RelayLiveActivityController.lockDetails (RelayLiveActivityController 41–47): saved, and the activity refreshed.
    private static func liveActivityLockDetails() -> RelaySettingsEntry? {
        return self.make("relay.live_activity.lock_details", read: { _ in
            return RelayLiveActivityController.shared.lockDetails
        }, apply: { _, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            RelayLiveActivityController.shared.lockDetails = value
            return .applied
        })
    }

    /// RelayAppsRelevance.suggestionsOnTop (RelayAppsRelevance 133–141): the per-account key, and `personActed` so the
    /// Hub recomposes. Before the account's relevance exists, its key alone (the engine reads it when made).
    private static func hubSuggestionsOnTop() -> RelaySettingsEntry? {
        return self.make("relay.hub.suggestions_on_top", read: { context in
            let account = RelayAppsAccountKey(accountId: context.account.id)
            if let relevance = RelayAppsRelevance.existing(account: account) {
                return relevance.suggestionsOnTop
            }
            return UserDefaults.standard.object(forKey: "relayRelevance.suggestionsOnTop.\(account.rawValue)") as? Bool ?? true
        }, apply: { context, input in
            guard let value = self.boolValue(input) else {
                return .failed("bad_value")
            }
            let account = RelayAppsAccountKey(accountId: context.account.id)
            if let relevance = RelayAppsRelevance.existing(account: account) {
                relevance.suggestionsOnTop = value
            } else {
                UserDefaults.standard.set(value, forKey: "relayRelevance.suggestionsOnTop.\(account.rawValue)")
            }
            return .applied
        })
    }
}

// MARK: - Helpers

/// A value of the accountManager's shared data, as the Settings screens read it (`sharedData(keys:)`).
private func relayShared<T: Decodable>(_ context: AccountContext, _ key: EngineDataBuffer, _ type: T.Type) async -> T? {
    guard let view = await relayAwait(context.sharedContext.accountManager.sharedData(keys: Set([key]))) else {
        return nil
    }
    return view.entries[key]?.get(T.self)
}

/// The first non-nil value of a live optional (the Mattermost profile's promises), or nil after `seconds`.
private func relayAwaitValue<T>(_ signal: Signal<T?, NoError>, seconds: Double = 5.0) async -> T? {
    let value = await relayAwait(signal
    |> filter { $0 != nil }
    |> take(1)
    |> timeout(seconds, queue: Queue.mainQueue(), alternate: .single(nil)))
    return value ?? nil
}

/// Runs a signal to its end: nil when it completed, the error's description when it failed.
private func relayFinish<T, E>(_ signal: Signal<T, E>) async -> String? {
    return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
        let resumed = Atomic<Bool>(value: false)
        let _ = signal.start(error: { error in
            if !resumed.swap(true) {
                continuation.resume(returning: "\(error)")
            }
        }, completed: {
            if !resumed.swap(true) {
                continuation.resume(returning: nil)
            }
        })
    }
}
