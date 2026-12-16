import Cocoa
import SwiftUI
import Security
import ServiceManagement

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private let displayMonitor = DisplayMonitor.shared
    private let usbMonitor = USBMonitor.shared
    private let obsManager = OBSWebSocketManager.shared
    private let configStore = ConfigStore.shared
    private let fileTransferManager = FileTransferManager.shared

    // Menu items that need to be updated live.
    private var obsStatusMenuItem: NSMenuItem!
    private var sceneMenuItem: NSMenuItem!
    private var displayCountMenuItem: NSMenuItem!
    private var profilesSummaryMenuItem: NSMenuItem!
    private var lastTriggerMenuItem: NSMenuItem!
    private var recordingStatusMenuItem: NSMenuItem!
    private var fileTransferStatusMenuItem: NSMenuItem!
    private var runFileTransfersMenuItem: NSMenuItem!
    private var refreshCaptureSourceMenuItem: NSMenuItem!
    /// "Simulate Last Trigger" — re-runs the most recently auto-fired profile.
    /// Useful when OBS missed the original trigger (Safe Mode dialog, hung
    /// WebSocket, dropped USB event). Disabled until at least one real
    /// trigger has fired this install.
    private var simulateLastTriggerMenuItem: NSMenuItem!
    /// "Simulate Trigger" submenu — one row per configured profile, each
    /// firing that profile's actions on demand (same dry-run code path as
    /// "Simulate Last Trigger"). Sits directly under the last-trigger row.
    /// Added 2026-07-11. Its visibility is gated on
    /// `config.showSimulateAnyTriggerMenu` (default ON); its submenu contents
    /// are rebuilt on every menu open so newly added/renamed/deleted profiles
    /// stay in sync.
    private var simulateAnyTriggerMenuItem: NSMenuItem!

    /// Tokens for the closure-based NotificationCenter observers so we can
    /// remove exactly the registrations we added (and only those).
    private var notificationObservers: [NSObjectProtocol] = []

    /// Per-device record of profile IDs whose triggers we've already
    /// scheduled for the current plug-in cycle. Keyed by the opaque
    /// `deviceKey` the USBMonitor stamps on each connect notification.
    /// Used by the volume-label follow-up handler to avoid re-scheduling
    /// profiles that already matched on hardware name at connect time
    /// (which would otherwise double-fire via substring matching).
    /// Cleared on `.usbDeviceDisconnected`.
    private var usbFiredPlugInProfiles: [String: Set<UUID>] = [:]
    private var usbFiredPlugOutCancellations: [String: Set<UUID>] = [:]

    /// Long-lived App Nap suppression token for this LSUIElement menu-bar app.
    /// The selected activity option keeps this process responsive without
    /// preventing normal idle system sleep.
    private var appNapActivityToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Render before starting any monitors, transfers or OBS connections.
        // The menu uses a SwiftUI facsimile because NSMenu isn't capturable.
        if let request = OffscreenRender.request {
            switch request.view {
            case .settings: renderSettingsToPNG(path: request.path)
            case .menu: renderMenuBarDropdownToPNG(path: request.path)
            case .transfers: renderFileTransfersToPNG(path: request.path)
            }
            exit(0)
        }

        let loginLaunch = Self.loginItemLaunch(NSAppleEventManager.shared().currentAppleEvent)
        beginAppNapSuppression()

        setupMenuBar()
        UserNotifier.requestPermission()
        displayMonitor.startMonitoring()
        usbMonitor.startMonitoring()
        fileTransferManager.startMonitoring()
        connectToOBSIfConfigured()

        // Boot Sparkle auto-updater.
        UpdaterManager.shared.start()

        let center = NotificationCenter.default

        notificationObservers.append(
            center.addObserver(forName: .displayTriggerFired, object: nil, queue: .main) { [weak self] note in
                self?.displayTriggerFired(note)
            }
        )

        notificationObservers.append(
            center.addObserver(forName: .displayUnplugTriggerFired, object: nil, queue: .main) { [weak self] note in
                self?.displayUnplugTriggerFired(note)
            }
        )

        notificationObservers.append(
            center.addObserver(forName: .obsConnectionChanged, object: nil, queue: .main) { [weak self] _ in
                self?.obsConnectionChanged()
            }
        )

        notificationObservers.append(
            center.addObserver(forName: .externalDisplayCountChanged, object: nil, queue: .main) { [weak self] note in
                self?.displayCountChanged(note)
            }
        )

        // USB device connection/disconnection handlers
        notificationObservers.append(
            center.addObserver(forName: .usbDeviceConnected, object: nil, queue: .main) { [weak self] note in
                self?.handleUSBDeviceConnected(note)
            }
        )

        notificationObservers.append(
            center.addObserver(forName: .usbDeviceDisconnected, object: nil, queue: .main) { [weak self] note in
                self?.handleUSBDeviceDisconnected(note)
            }
        )

        // Supplementary notification when DiskArbitration resolves volume
        // labels asynchronously after a USB mass-storage device appeared.
        // Matches ONLY against volume labels to avoid double-firing profiles
        // that already matched on the hardware name at plug-in time.
        notificationObservers.append(
            center.addObserver(forName: .usbDeviceVolumeLabelsResolved, object: nil, queue: .main) { [weak self] note in
                self?.handleUSBVolumeLabelsResolved(note)
            }
        )

        notificationObservers.append(
            center.addObserver(forName: .fileTransferStateChanged, object: nil, queue: .main) { [weak self] _ in
                self?.refreshMenuState()
            }
        )

        if Self.shouldRunLoginProfiles(loginLaunch: loginLaunch) {
            displayMonitor.scheduleLoginTriggers()
        }

        // Refresh menu state once up-front.
        refreshMenuState()

        let shouldShowSettingsOnLaunch =
            !configStore.config.hasBeenConfigured || loginLaunch == false

        if shouldShowSettingsOnLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.openSettings()
            }
        }
    }

    static func loginItemLaunch(_ event: NSAppleEventDescriptor?) -> Bool? {
        guard let event else { return nil }
        guard event.eventClass == kCoreEventClass, event.eventID == kAEOpenApplication else {
            return false
        }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
            || event.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem)?.booleanValue == true
    }

    // AppKit sometimes has no current Apple event. Only fall back to Launch at
    // Login on the first start of the session. An updater relaunch must not
    // restart OBS or run scripts a second time. — GPT-6.3 Astra
    static func shouldRunLoginProfiles(
        loginLaunch: Bool?,
        defaults: UserDefaults = .standard,
        session: String? = loginSessionID(),
        registered: @autoclosure () -> Bool = SMAppService.mainApp.status == .enabled
    ) -> Bool {
        guard let session else { return loginLaunch == true }
        let key = "OBScene.lastLoginSession"
        guard defaults.string(forKey: key) != session else { return false }
        defaults.set(session, forKey: key)
        return loginLaunch ?? registered()
    }

    // Security session IDs survive app restarts but may repeat after a reboot. — GPT-6.3 Astra
    private static func loginSessionID() -> String? {
        var session: SecuritySessionId = 0
        var boot = [CChar](repeating: 0, count: 37)
        var size = boot.count
        guard SessionGetInfo(callerSecuritySession, &session, nil) == errSecSuccess,
              sysctlbyname("kern.bootsessionuuid", &boot, &size, nil, 0) == 0 else { return nil }
        return "\(String(cString: boot)):\(session)"
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openSettings()
        }
        return true
    }

    deinit {
        let center = NotificationCenter.default
        for token in notificationObservers {
            center.removeObserver(token)
        }
        notificationObservers.removeAll()
        endAppNapSuppression()
    }

    func applicationWillTerminate(_ notification: Notification) {
        displayMonitor.stopMonitoring()
        usbMonitor.stopMonitoring()
        fileTransferManager.stopMonitoring()
        obsManager.disconnect()

        let center = NotificationCenter.default
        for token in notificationObservers {
            center.removeObserver(token)
        }
        notificationObservers.removeAll()

        endAppNapSuppression()
    }

    func application(_ application: NSApplication, open urls: [URL]) { // LaunchServices delivers this after a cold launch too, so Aitum++ never races a timed notification against OBScene startup. (Codex task: 01a01b14-9ef1-7082-99e7-1885d5d90235)
        for url in urls where url.scheme == "obscene" && url.host == "restart-obs" {
            let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            let profile = queryItems?.first(where: { $0.name == "profile" })?.value ?? ""
            let sceneCollection = queryItems?.first(where: { $0.name == "sceneCollection" })?.value ?? ""
            let scene = queryItems?.first(where: { $0.name == "scene" })?.value ?? ""
            restartOBSRequested(profile: profile, sceneCollection: sceneCollection, scene: scene)
        }
    }

    private func restartOBSRequested(profile: String, sceneCollection: String, scene: String) {
        guard !profile.isEmpty, !sceneCollection.isEmpty, !scene.isEmpty else {
            ActivityLog.shared.log(
                .info,
                "Rejected Aitum++ Restart OBS request because its OBS selection was incomplete",
                userVisible: true
            )
            UserNotifier.post(
                title: "OBScene: couldn't restart OBS",
                body: "Aitum++ could not read the current OBS profile, scene collection, and scene."
            )
            return
        }

        ActivityLog.shared.log(
            .info,
            "Aitum++ toolbar requested a safe OBS restart",
            userVisible: true
        )
        OBSAppController.restartOBS(
            profileName: "Aitum++ toolbar",
            selectedProfile: profile,
            selectedSceneCollection: sceneCollection,
            selectedScene: scene
        ) { canRunOBSWork in
            ActivityLog.shared.log(
                .info,
                canRunOBSWork ? "Aitum++ toolbar restart request finished" : "Aitum++ toolbar restart request safely skipped",
                userVisible: true
            )
        }
    }

    private func beginAppNapSuppression() {
        guard appNapActivityToken == nil else { return }
        appNapActivityToken = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "OBScene must respond to USB and display events while running as a menu-bar app"
        )
    }

    private func endAppNapSuppression() {
        guard let token = appNapActivityToken else { return }
        ProcessInfo.processInfo.endActivity(token)
        appNapActivityToken = nil
    }

    // MARK: - USB Device Handling

    private func handleUSBDeviceConnected(_ notification: Notification) {
        guard let deviceName = notification.userInfo?["deviceName"] as? String else { return }
        let volumeLabels = (notification.userInfo?["volumeLabels"] as? [String]) ?? []
        let deviceKey = (notification.userInfo?["deviceKey"] as? String) ?? "name:\(deviceName)"

        // Plug-in-mode USB profiles fire their actions when the device appears.
        let plugInProfiles = ConfigStore.shared.usbProfilesMatching(
            deviceName: deviceName, volumeLabels: volumeLabels, mode: .plugIn
        )
        var firedIDs = usbFiredPlugInProfiles[deviceKey] ?? []
        for profile in plugInProfiles {
            print("[OBScene] USB device '\(deviceName)' (labels=\(volumeLabels)) matched plug-in profile '\(profile.name)'")
            ActivityLog.shared.log(.info,
                "USB device '\(deviceName)' matched profile '\(profile.name)'",
                userVisible: true)
            displayMonitor.scheduleUSBTrigger(for: profile)
            firedIDs.insert(profile.id)
        }
        usbFiredPlugInProfiles[deviceKey] = firedIDs

        // Any plug-out-mode profile that's currently armed for this device
        // should be cancelled — the device never actually disappeared for
        // long enough to let the trigger fire.
        let plugOutProfiles = ConfigStore.shared.usbProfilesMatching(
            deviceName: deviceName, volumeLabels: volumeLabels, mode: .plugOut
        )
        var cancelledIDs = usbFiredPlugOutCancellations[deviceKey] ?? []
        for profile in plugOutProfiles {
            displayMonitor.cancelUSBPendingTrigger(for: profile)
            cancelledIDs.insert(profile.id)
        }
        usbFiredPlugOutCancellations[deviceKey] = cancelledIDs
    }

    /// Follow-up handler: volume labels for a previously-connected USB
    /// device have now been resolved by DiskArbitration. Fires trigger
    /// matching ONLY against the labels and explicitly excludes profiles
    /// already scheduled at the initial `.usbDeviceConnected` notification
    /// (by substring match on the hardware name, which can overlap with a
    /// label substring match).
    private func handleUSBVolumeLabelsResolved(_ notification: Notification) {
        guard let deviceName = notification.userInfo?["deviceName"] as? String,
              let volumeLabels = notification.userInfo?["volumeLabels"] as? [String],
              !volumeLabels.isEmpty
        else { return }
        let deviceKey = (notification.userInfo?["deviceKey"] as? String) ?? "name:\(deviceName)"

        let alreadyFired = usbFiredPlugInProfiles[deviceKey] ?? []
        let alreadyCancelled = usbFiredPlugOutCancellations[deviceKey] ?? []

        // Pass an empty deviceName so the matcher's candidate list is the
        // volume labels alone.
        let plugInProfiles = ConfigStore.shared.usbProfilesMatching(
            deviceName: "", volumeLabels: volumeLabels, mode: .plugIn
        ).filter { !alreadyFired.contains($0.id) }

        var firedIDs = alreadyFired
        for profile in plugInProfiles {
            print("[OBScene] USB device '\(deviceName)' (late labels=\(volumeLabels)) matched plug-in profile '\(profile.name)'")
            ActivityLog.shared.log(.info,
                "USB device '\(deviceName)' matched profile '\(profile.name)' (via volume label)",
                userVisible: true)
            displayMonitor.scheduleUSBTrigger(for: profile)
            firedIDs.insert(profile.id)
        }
        usbFiredPlugInProfiles[deviceKey] = firedIDs

        let plugOutProfiles = ConfigStore.shared.usbProfilesMatching(
            deviceName: "", volumeLabels: volumeLabels, mode: .plugOut
        ).filter { !alreadyCancelled.contains($0.id) }

        var cancelledIDs = alreadyCancelled
        for profile in plugOutProfiles {
            displayMonitor.cancelUSBPendingTrigger(for: profile)
            cancelledIDs.insert(profile.id)
        }
        usbFiredPlugOutCancellations[deviceKey] = cancelledIDs
    }

    private func handleUSBDeviceDisconnected(_ notification: Notification) {
        guard let deviceName = notification.userInfo?["deviceName"] as? String else { return }
        let volumeLabels = (notification.userInfo?["volumeLabels"] as? [String]) ?? []
        let deviceKey = (notification.userInfo?["deviceKey"] as? String) ?? "name:\(deviceName)"

        // Plug-out-mode USB profiles fire their actions when the device goes away.
        let plugOutProfiles = ConfigStore.shared.usbProfilesMatching(
            deviceName: deviceName, volumeLabels: volumeLabels, mode: .plugOut
        )
        for profile in plugOutProfiles {
            print("[OBScene] USB device '\(deviceName)' (labels=\(volumeLabels)) gone — plug-out profile '\(profile.name)'")
            ActivityLog.shared.log(.info,
                "USB device '\(deviceName)' disconnected (\(profile.name))",
                userVisible: true)
            displayMonitor.scheduleUSBTrigger(for: profile)
        }

        // Plug-in-mode profiles whose pending trigger is still waiting out
        // its delay should be cancelled — the user yanked the cable before
        // the grace period elapsed.
        let plugInProfiles = ConfigStore.shared.usbProfilesMatching(
            deviceName: deviceName, volumeLabels: volumeLabels, mode: .plugIn
        )
        for profile in plugInProfiles {
            displayMonitor.cancelUSBPendingTrigger(for: profile)
        }

        // Device is gone — its per-device "already fired" bookkeeping is
        // no longer relevant.
        usbFiredPlugInProfiles.removeValue(forKey: deviceKey)
        usbFiredPlugOutCancellations.removeValue(forKey: deviceKey)
    }

    // MARK: - Menu bar

    /// Shares the running bundle's menu-bar app identity with the screenshot renderer. — GPT-6.1 Sol
    static var menuBarTitle: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        return "OBScene \(version)"
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "display.2",
                                accessibilityDescription: "OBScene")
            image?.isTemplate = true
            button.image = image
        }

        let menu = NSMenu()
        menu.autoenablesItems = false

        // Section: status
        // Ethan's first name/version row opens the existing Settings control window. — GPT-6.1 Sol
        let header = NSMenuItem(title: Self.menuBarTitle, action: #selector(openSettings), keyEquivalent: "")
        header.target = self
        header.attributedTitle = NSAttributedString(
            string: Self.menuBarTitle,
            attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .bold)]
        )
        menu.addItem(header)

        obsStatusMenuItem = NSMenuItem(title: "OBS: Disconnected", action: nil, keyEquivalent: "")
        obsStatusMenuItem.isEnabled = false
        menu.addItem(obsStatusMenuItem)

        sceneMenuItem = NSMenuItem(title: "Scene: —", action: nil, keyEquivalent: "")
        sceneMenuItem.isEnabled = false
        menu.addItem(sceneMenuItem)

        displayCountMenuItem = NSMenuItem(title: "Displays: 0 external", action: nil, keyEquivalent: "")
        displayCountMenuItem.isEnabled = false
        menu.addItem(displayCountMenuItem)

        profilesSummaryMenuItem = NSMenuItem(title: "Profiles: none", action: nil, keyEquivalent: "")
        profilesSummaryMenuItem.isEnabled = false
        menu.addItem(profilesSummaryMenuItem)

        recordingStatusMenuItem = NSMenuItem(title: "Recording on connect: Off", action: nil, keyEquivalent: "")
        recordingStatusMenuItem.isEnabled = false
        menu.addItem(recordingStatusMenuItem)

        fileTransferStatusMenuItem = NSMenuItem(title: "Transfers: Not configured", action: nil, keyEquivalent: "")
        fileTransferStatusMenuItem.isEnabled = false
        menu.addItem(fileTransferStatusMenuItem)

        lastTriggerMenuItem = NSMenuItem(title: "Last trigger: Never", action: nil, keyEquivalent: "")
        lastTriggerMenuItem.isEnabled = false
        menu.addItem(lastTriggerMenuItem)

        // "Simulate Last Trigger" — clickable row that re-fires whatever
        // profile fired most recently. Lives directly below the trigger
        // summary block so it's contextually adjacent to "Last trigger: ..."
        // and visually separated from the standard menu commands by the
        // existing separator below.
        simulateLastTriggerMenuItem = NSMenuItem(
            title: "Simulate Last Trigger",
            action: #selector(simulateLastTrigger),
            // ⌘⇧R — distinct from "Reconnect to OBS" which owns ⌘R.
            keyEquivalent: "R"
        )
        simulateLastTriggerMenuItem.target = self
        simulateLastTriggerMenuItem.keyEquivalentModifierMask = [.command, .shift]
        simulateLastTriggerMenuItem.isEnabled = false
        menu.addItem(simulateLastTriggerMenuItem)

        // "Simulate Trigger" submenu — lists every configured profile so the
        // user can fire ANY trigger with one click (not just the last one).
        // Same dry-run path as "Simulate Last Trigger". The submenu contents +
        // this row's visibility are (re)computed in `refreshSimulateAnyTriggerItem()`,
        // which runs on every menu open. We attach an empty NSMenu now so the
        // disclosure arrow renders; it gets populated on first open.
        simulateAnyTriggerMenuItem = NSMenuItem(
            title: "Simulate Trigger",
            action: nil,
            keyEquivalent: ""
        )
        simulateAnyTriggerMenuItem.submenu = NSMenu()
        menu.addItem(simulateAnyTriggerMenuItem)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let reconnectItem = NSMenuItem(title: "Reconnect to OBS", action: #selector(reconnectOBS), keyEquivalent: "r")
        reconnectItem.target = self
        menu.addItem(reconnectItem)

        refreshCaptureSourceMenuItem = NSMenuItem(
            title: "Refresh macOS Capture Source",
            action: #selector(refreshCaptureSource),
            keyEquivalent: ""
        )
        refreshCaptureSourceMenuItem.target = self
        refreshCaptureSourceMenuItem.toolTip =
            "Ask OBS to reactivate stopped macOS Screen Capture sources."
        refreshCaptureSourceMenuItem.isEnabled = false
        menu.addItem(refreshCaptureSourceMenuItem)

        runFileTransfersMenuItem = NSMenuItem(
            title: "Check File Transfers Now",
            action: #selector(runFileTransfersNow),
            keyEquivalent: ""
        )
        runFileTransfersMenuItem.target = self
        menu.addItem(runFileTransfersMenuItem)

        menu.addItem(NSMenuItem.separator())

        let aboutItem = NSMenuItem(title: "About OBScene", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let checkForUpdatesItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(checkForUpdatesFromMenu),
            keyEquivalent: ""
        )
        checkForUpdatesItem.target = self
        menu.addItem(checkForUpdatesItem)

        let githubItem = NSMenuItem(title: "OBScene on GitHub", action: #selector(openGitHub), keyEquivalent: "")
        githubItem.target = self
        menu.addItem(githubItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit OBScene", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem.menu = menu
    }

    /// Recompute all of the live status menu items from current singletons.
    private func refreshMenuState() {
        let config = configStore.config

        // OBS connection + scene — source-of-truth is the structured
        // `connectionState` so the menu mirrors the status pill.
        switch obsManager.connectionState {
        case .connected:
            obsStatusMenuItem.title = "OBS: Connected"
            refreshCaptureSourceMenuItem.isEnabled = true
            if !obsManager.currentScene.isEmpty {
                sceneMenuItem.title = "Scene: \(obsManager.currentScene)"
            } else {
                sceneMenuItem.title = "Scene: —"
            }
        case .retrying(let nextAttemptAt, _):
            refreshCaptureSourceMenuItem.isEnabled = false
            let remaining = max(0, Int(ceil(nextAttemptAt.timeIntervalSinceNow)))
            obsStatusMenuItem.title = "OBS: Retrying in \(remaining)s…"
            sceneMenuItem.title = "Scene: —"
        case .disconnected(let message):
            refreshCaptureSourceMenuItem.isEnabled = false
            if let message = message, !message.isEmpty {
                obsStatusMenuItem.title = "OBS: \(truncate(message, limit: 50))"
            } else {
                obsStatusMenuItem.title = "OBS: Disconnected"
            }
            sceneMenuItem.title = "Scene: —"
        case .idle:
            refreshCaptureSourceMenuItem.isEnabled = false
            obsStatusMenuItem.title = "OBS: Not configured"
            sceneMenuItem.title = "Scene: —"
        }

        // External display count
        let current = displayMonitor.externalDisplayCount
        displayCountMenuItem.title = "Displays: \(current) external"

        // Profiles summary
        let enabledProfiles = config.profiles.filter { $0.isEnabled }
        if enabledProfiles.isEmpty {
            profilesSummaryMenuItem.title = "Profiles: none enabled"
        } else {
            let names = enabledProfiles.map { $0.name }.joined(separator: ", ")
            profilesSummaryMenuItem.title = "Profiles: \(names)"
        }

        // Trigger-actions summary across all enabled profiles.
        var actions = Set<String>()
        for profile in enabledProfiles {
            for action in profile.actions {
                switch action.kind {
                case .recording:    actions.insert(action.mode == .start ? "Record" : "Stop Rec")
                case .streaming:    actions.insert(action.mode == .start ? "Stream" : "Stop Stream")
                case .virtualCam:   actions.insert(action.mode == .start ? "Virtual Cam" : "Stop Virtual Cam")
                case .replayBuffer: actions.insert(action.mode == .start ? "Replay Buffer" : "Stop Replay")
                case .refreshBrowsers, .refreshOBSBrowserSources:
                    break
                case .refreshMacOSCaptureSource:
                    actions.insert("Refresh Capture")
                }
            }
        }
        if actions.isEmpty {
            recordingStatusMenuItem.title = "Trigger actions: scene switch only"
        } else {
            recordingStatusMenuItem.title = "Trigger actions: \(actions.sorted().joined(separator: " + "))"
        }

        fileTransferStatusMenuItem.title = truncate(fileTransferManager.menuSummary, limit: 72)
        runFileTransfersMenuItem.isEnabled = !config.fileTransferRules.isEmpty

        refreshSimulateLastTriggerItem()
        refreshSimulateAnyTriggerItem()
    }

    /// Rebuild the "Simulate Trigger" submenu from the current config and
    /// honour the `showSimulateAnyTriggerMenu` setting (Task 3). Called from
    /// `refreshMenuState()` (fires on every `menuWillOpen`) so the profile
    /// list, and the on/off visibility, stay in sync without a relaunch.
    ///
    /// When the setting is OFF we hide the whole row (`isHidden = true`) rather
    /// than removing it, so the item's position in the menu is stable. When ON
    /// but there are no profiles, we show a single disabled "No profiles"
    /// placeholder so the submenu is never empty/confusing.
    private func refreshSimulateAnyTriggerItem() {
        guard let item = simulateAnyTriggerMenuItem else { return }

        // Setting default is ON; only hide when the user explicitly disabled it.
        let enabledFeature = configStore.config.showSimulateAnyTriggerMenu
        item.isHidden = !enabledFeature
        guard enabledFeature else { return }

        let submenu = item.submenu ?? NSMenu()
        submenu.removeAllItems()

        let profiles = configStore.config.profiles
        if profiles.isEmpty {
            let empty = NSMenuItem(title: "No profiles configured", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            // One clickable row per profile. The profile id is stashed on
            // `representedObject` so the single shared selector can resolve
            // exactly which profile to fire — NSMenuItem actions can't carry a
            // typed payload otherwise. A disabled profile still appears (the
            // simulate path bypasses the isEnabled gate on purpose, matching
            // Settings' "Simulate Trigger" button), but we annotate it so the
            // user knows its live state.
            for profile in profiles {
                let suffix = profile.isEnabled ? "" : " (disabled)"
                let row = NSMenuItem(
                    title: "\(profile.name) — \(profile.mode.shortLabel)\(suffix)",
                    action: #selector(simulateSpecificTrigger(_:)),
                    keyEquivalent: ""
                )
                row.target = self
                row.representedObject = profile.id
                submenu.addItem(row)
            }
        }

        item.submenu = submenu
    }

    /// Recompute the "Simulate Last Trigger" menu row's title, subtitle, and
    /// enabled state based on `LastTriggerStore.shared.record`. Called from
    /// `refreshMenuState()` (which fires on `menuWillOpen` and on every
    /// notification-driven menu refresh) so the "X minutes ago" label stays
    /// fresh whenever the user opens the menu.
    private func refreshSimulateLastTriggerItem() {
        guard let item = simulateLastTriggerMenuItem else { return }

        let store = LastTriggerStore.shared
        guard let record = store.record else {
            // No trigger has ever fired this install (or persistence was
            // wiped). Disable the row and explain why.
            item.title = "Simulate Last Trigger"
            item.toolTip = "No triggers have fired yet."
            item.attributedTitle = Self.simulateMenuAttributed(
                title: "Simulate Last Trigger",
                subtitle: "No triggers yet",
                enabled: false
            )
            item.isEnabled = false
            return
        }

        // The persisted profile id may have been deleted / renamed since the
        // record was taken. Look it up against the live config.
        let liveProfile = store.currentProfile()
        let isAvailable = liveProfile != nil

        let displayName = liveProfile?.name ?? record.profileName
        let ageString = Self.relativeTimeString(since: record.firedAt)

        let subtitle: String
        if isAvailable {
            subtitle = "Re-run \(displayName) (\(record.eventType.label), \(ageString))"
        } else {
            subtitle = "Profile deleted: \(record.profileName)"
        }

        item.title = "Simulate Last Trigger"
        item.toolTip = subtitle
        item.attributedTitle = Self.simulateMenuAttributed(
            title: "Simulate Last Trigger",
            subtitle: subtitle,
            enabled: isAvailable
        )
        item.isEnabled = isAvailable
    }

    /// Build a two-line attributed title for the simulate menu item: the
    /// primary action label on top, a dimmer subtitle underneath.
    private static func simulateMenuAttributed(title: String,
                                                subtitle: String,
                                                enabled: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let primaryColor: NSColor = enabled ? .labelColor : .disabledControlTextColor
        let secondaryColor: NSColor = enabled ? .secondaryLabelColor : .tertiaryLabelColor

        result.append(NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.menuFont(ofSize: 0),
                .foregroundColor: primaryColor
            ]
        ))
        result.append(NSAttributedString(
            string: "\n" + subtitle,
            attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: secondaryColor
            ]
        ))
        return result
    }

    /// "Just now" / "5m ago" / "2h ago" / "3d ago" — human-readable relative
    /// time, kept short so the menu row doesn't wrap awkwardly.
    private static func relativeTimeString(since date: Date) -> String {
        let interval = max(0, Date().timeIntervalSince(date))
        if interval < 60 {
            return "just now"
        }
        let minutes = Int(interval / 60)
        if minutes < 60 {
            return "\(minutes)m ago"
        }
        let hours = Int(interval / 3600)
        if hours < 24 {
            return "\(hours)h ago"
        }
        let days = Int(interval / 86400)
        return "\(days)d ago"
    }

    private func truncate(_ s: String, limit: Int) -> String {
        if s.count <= limit { return s }
        return String(s.prefix(limit - 1)) + "…"
    }

    // MARK: - Menu actions

    @objc private func openSettings() {
        if let window = settingsWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let settingsView = SettingsView()
            .environmentObject(configStore)
            .environmentObject(obsManager)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "OBScene Settings"
        window.contentView = NSHostingView(rootView: settingsView)
        window.minSize = NSSize(width: 640, height: 500)
        window.maxSize = NSSize(width: 1600, height: 1200)
        window.center()
        window.setFrameAutosaveName("OBSceneSettings")
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        window.delegate = self

        NSApp.activate(ignoringOtherApps: true)

        settingsWindow = window
    }

    /// Re-run the most recently auto-fired profile. Same code path as a real
    /// trigger but with `isSimulated: true` so we don't recursively persist
    /// the simulation as a new "last trigger" and the activity log + user
    /// notification get tagged with "(simulated)" so the user can tell auto
    /// from manual re-trigger.
    @objc private func simulateLastTrigger() {
        guard let record = LastTriggerStore.shared.record else {
            ActivityLog.shared.log(.info,
                "Simulate Last Trigger clicked, but no trigger has ever fired",
                userVisible: true)
            return
        }
        guard let profile = LastTriggerStore.shared.currentProfile() else {
            ActivityLog.shared.log(.info,
                "Simulate Last Trigger: profile '\(record.profileName)' was deleted",
                userVisible: true)
            UserNotifier.post(
                title: "OBScene: cannot simulate",
                body: "The profile that fired most recently (\(record.profileName)) no longer exists."
            )
            return
        }
        ActivityLog.shared.log(.info,
            "Simulate Last Trigger requested (\(profile.name), \(record.eventType.label))",
            userVisible: true)
        // Edge case: even if the profile's `mode` is `.plugOut` and the
        // matching device is currently still unplugged, we still re-run it.
        // Point of the feature is to retry when OBS missed the original
        // trigger — gating on hardware state would defeat that.
        displayMonitor.executeTrigger(for: profile.id, isSimulated: true)
    }

    /// Fire a specific profile's actions on demand from the "Simulate Trigger"
    /// submenu (Task 2, 2026-07-11). Reads the profile id from the clicked
    /// item's `representedObject`, then routes through the same dry-run path as
    /// the Settings "Simulate Trigger" button (`runTestTrigger(for:)`): it
    /// bypasses the profile's `isEnabled` gate, logs a user-visible activity
    /// entry, and runs with `isSimulated: true` so this manual re-run does NOT
    /// overwrite the persisted "last trigger" record.
    @objc private func simulateSpecificTrigger(_ sender: NSMenuItem) {
        guard let profileId = sender.representedObject as? UUID else { return }
        guard let profile = configStore.config.profiles.first(where: { $0.id == profileId }) else {
            // Profile was deleted between the menu opening and the click.
            ActivityLog.shared.log(.info,
                "Simulate Trigger: selected profile no longer exists",
                userVisible: true)
            return
        }
        displayMonitor.runTestTrigger(for: profile)
    }

    @objc private func reconnectOBS() {
        // Prefer the fast path: reset backoff + dial immediately using
        // whatever params the manager already has. Falls back to a full
        // `connect()` if the user hasn't set up OBS yet this session.
        if obsManager.connectionState == .idle {
            connectToOBSIfConfigured()
        } else {
            obsManager.reconnectNow()
        }
    }

    /// Manually run the same serialized, native-only capture recovery used by
    /// the optional automatic triggers. This deliberately bypasses the
    /// automatic-recovery preference: the user explicitly requested this one
    /// attempt from the menu. The recovery engine only presses OBS's own
    /// `reactivate_capture` button and never mutates capture-source settings.
    @objc private func refreshCaptureSource() {
        ActivityLog.shared.log(
            .info,
            "Manual macOS capture refresh requested from the menu bar",
            userVisible: true
        )
        obsManager.reactivateStoppedMacOSScreenCaptures(
            reason: "manual menu bar refresh"
        )
    }

    @objc private func runFileTransfersNow() {
        fileTransferManager.runNow()
    }

    /// A status-item menu does not activate an LSUIElement application when
    /// one of its actions is chosen. Sparkle can therefore create its update
    /// alert behind the currently active app, making the click look like it
    /// did nothing. Wait for menu tracking to end, activate OBScene, and then
    /// invoke the same interactive Sparkle flow used elsewhere in the app.
    /// Activating first also re-surfaces an already-open Sparkle alert when an
    /// update check is currently in progress.
    @objc private func checkForUpdatesFromMenu() {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            UpdaterManager.shared.checkForUpdates(nil)
        }
    }

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"

        let credits = NSMutableAttributedString()
        credits.append(NSAttributedString(
            string: "Automates OBS recording & streaming when external displays connect.\n\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11)]
        ))
        let linkAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .link: URL(string: "https://github.com/EthanSK/OBScene")!,
            .foregroundColor: NSColor.linkColor
        ]
        credits.append(NSAttributedString(
            string: "github.com/EthanSK/OBScene",
            attributes: linkAttrs
        ))

        let options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "OBScene",
            .applicationVersion: version,
            .version: "Build \(build)",
            .credits: credits,
            .init(rawValue: "Copyright"): "Copyright © 2024 Ethan SK. MIT License."
        ]

        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    @objc private func openGitHub() {
        if let url = URL(string: "https://github.com/EthanSK/OBScene") {
            NSWorkspace.shared.open(url)
        }
    }

    private func connectToOBSIfConfigured() {
        let config = configStore.config
        guard config.hasBeenConfigured, !config.obsHost.isEmpty else { return }
        obsManager.connect(
            host: config.obsHost,
            port: config.obsPort,
            password: config.obsPassword
        )
    }

    // MARK: - Notification observers

    @objc private func displayTriggerFired(_ notification: Notification) {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        let timeString = formatter.string(from: Date())
        let isSimulated = (notification.userInfo?["isSimulated"] as? Bool) ?? false

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let simTag = isSimulated ? " (simulated)" : ""
            self.lastTriggerMenuItem.title = "Last trigger: \(timeString)\(simTag)"
            self.refreshMenuState()

            // Extract profile from notification if available.
            let profile = notification.userInfo?["profile"] as? TriggerProfile
            let profileName = profile?.name ?? "Unknown"

            // Record auto-fired plug-in triggers so the menu's "Simulate Last
            // Trigger" item can re-run them later. Skip on simulated re-runs
            // — we only persist real hardware-edge events so the simulate
            // button always re-fires the most-recent *automatic* trigger.
            if !isSimulated, let p = profile {
                let eventType: LastTriggerRecord.EventType
                switch p.triggerType {
                case .display:   eventType = .displayPlugIn
                case .usbDevice: eventType = .usbPlugIn
                case .wake:      eventType = .wake
                }
                LastTriggerStore.shared.record(profile: p, eventType: eventType)
            }

            var parts: [String] = ["Profile: \(profileName) (\(profile?.triggerEventShortLabel ?? "trigger"))\(simTag)"]
            if let p = profile {
                if !p.selectedSceneCollection.isEmpty {
                    parts.append("Collection → \(p.selectedSceneCollection)")
                }
                if !p.selectedProfile.isEmpty {
                    parts.append("Profile → \(p.selectedProfile)")
                }
                if !p.selectedScene.isEmpty {
                    parts.append("Scene → \(p.selectedScene)")
                }
                parts.append(contentsOf: Self.actionSummaries(for: p))
            }
            let body = parts.joined(separator: "\n")

            UserNotifier.post(
                title: isSimulated ? "OBScene trigger re-fired (simulated)" : "OBScene trigger fired",
                body: body
            )
        }
    }

    @objc private func displayUnplugTriggerFired(_ notification: Notification) {
        let isSimulated = (notification.userInfo?["isSimulated"] as? Bool) ?? false

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let profile = notification.userInfo?["profile"] as? TriggerProfile
            let profileName = profile?.name ?? "Unknown"
            let simTag = isSimulated ? " (simulated)" : ""

            // Record auto-fired plug-out triggers (mirrors the plug-in path).
            if !isSimulated, let p = profile {
                let eventType: LastTriggerRecord.EventType
                switch p.triggerType {
                case .display:   eventType = .displayPlugOut
                case .usbDevice: eventType = .usbPlugOut
                case .wake:      eventType = .wake
                }
                LastTriggerStore.shared.record(profile: p, eventType: eventType)
            }

            var parts: [String] = ["Profile: \(profileName) (plug out)\(simTag)"]
            if let p = profile {
                parts.append(contentsOf: Self.actionSummaries(for: p))
            }
            let body = parts.joined(separator: "\n")
            UserNotifier.post(
                title: isSimulated
                    ? "OBScene: plug-out trigger re-fired (simulated)"
                    : "OBScene: plug-out trigger fired",
                body: body
            )
            self.refreshMenuState()
        }
    }

    /// Pretty bullet list of the actions a profile ran, suitable for a macOS
    /// user-notification body.
    private static func actionSummaries(for profile: TriggerProfile) -> [String] {
        return profile.actions.map { action in
            switch action.kind {
            case .recording:
                return action.mode == .start ? "Started recording" : "Stopped recording"
            case .streaming:
                return action.mode == .start ? "Started streaming" : "Stopped streaming"
            case .virtualCam:
                return action.mode == .start ? "Started virtual camera" : "Stopped virtual camera"
            case .replayBuffer:
                return action.mode == .start ? "Started replay buffer" : "Stopped replay buffer"
            case .refreshBrowsers:
                return "Refreshed browser tabs"
            case .refreshOBSBrowserSources:
                return "Refreshed OBS browser sources"
            case .refreshMacOSCaptureSource:
                return "Refreshed macOS capture source"
            }
        }
    }

    @objc private func obsConnectionChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.refreshMenuState()
        }
    }

    @objc private func displayCountChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.refreshMenuState()
        }
    }
}

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        settingsWindow = nil
    }
}

extension AppDelegate {
    fileprivate func renderFileTransfersToPNG(path: String) {
        let renderWidth: CGFloat = 980
        let renderHeight: CGFloat = 720
        var previewConfig = configStore.config
        if previewConfig.fileTransferRules.isEmpty {
            var previewRule = FileTransferRule()
            previewRule.name = "OBS Recordings → LaCie Archive"
            previewRule.sourceFolderPath = "/Users/Ethan/Movies/OBS Recordings"
            previewRule.destinationVolumeUUID = "PREVIEW-VOLUME"
            previewRule.destinationVolumeName = "LaCie Archive"
            previewRule.destinationRelativePath = "Backups/OBS Recordings"
            previewConfig.fileTransferRules = [previewRule]
        }
        let previewStore = ConfigStore(previewConfig: previewConfig)
        let view = FileTransferSettingsView()
            .environmentObject(previewStore)
            .frame(width: renderWidth, height: renderHeight)
            .background(Color(NSColor.windowBackgroundColor))
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: renderWidth, height: renderHeight)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        hosting.layoutSubtreeIfNeeded()

        let scale: CGFloat = 2
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(renderWidth * scale),
            pixelsHigh: Int(renderHeight * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 32
        ) else { return }
        bitmap.size = NSSize(width: renderWidth, height: renderHeight)
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

extension AppDelegate {
    /// Offscreen render of the `SettingsView` at its natural content size,
    /// used by the release screenshot tooling (`OBSCENE_RENDER_SETTINGS=path`).
    fileprivate func renderSettingsToPNG(path: String) {
        var previewConfig = configStore.config
        if ProcessInfo.processInfo.environment[
            "OBSCENE_RENDER_WAKE_PROFILE"
        ] == "1" {
            if previewConfig.profiles.isEmpty {
                previewConfig.profiles = [TriggerProfile()]
            }
            let index = min(
                max(previewConfig.selectedProfileIndex, 0),
                previewConfig.profiles.count - 1
            )
            previewConfig.selectedProfileIndex = index
            previewConfig.profiles[index].name = "Repair capture after wake"
            previewConfig.profiles[index].triggerType = .wake
            previewConfig.profiles[index].triggerDelay = 10
            previewConfig.profiles[index].delayBetweenActions = 0
            previewConfig.profiles[index].runScript = ""
            previewConfig.profiles[index].restartOBSBeforeRun = false
            previewConfig.profiles[index].runScriptBeforeRestart = false
            previewConfig.profiles[index].actions = [
                TriggerActionConfig(
                    kind: .refreshMacOSCaptureSource,
                    mode: .start
                )
            ]
        }
        // Render against an isolated store so visual QA can never rewrite the
        // user's persisted profiles, even when the preview needs demo data.
        let previewStore = ConfigStore(previewConfig: previewConfig)

        obsManager.isConnected = true
        obsManager.sceneCollections = ["Untitled"]
        obsManager.profiles = ["Untitled"]
        obsManager.scenes = ["Scene"]

        // Demo data for the offscreen render. Force user-visible so the
        // sample Activity tab in the README screenshot shows the curated
        // streamer-facing surface (not the noisy debug feed).
        ActivityLog.shared.log(.info, "OBScene started", userVisible: true)
        ActivityLog.shared.log(.info, "Connected to OBS WebSocket", userVisible: true)
        ActivityLog.shared.log(.displayConnected, "External display connected (1 of 1)")
        ActivityLog.shared.log(.triggerScheduled, "Trigger scheduled in 5s")
        ActivityLog.shared.log(.triggerFired, "Switched to scene 'Scene'")
        ActivityLog.shared.log(.recordingStarted, "Recording started")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let requestedRenderWidth = ProcessInfo.processInfo.environment[
            "OBSCENE_RENDER_SETTINGS_WIDTH"
        ].flatMap(Double.init)
        let renderWidth = CGFloat(
            min(max(requestedRenderWidth ?? 980, 640), 1_600)
        )
        let requestedRenderHeight = ProcessInfo.processInfo.environment[
            "OBSCENE_RENDER_SETTINGS_HEIGHT"
        ].flatMap(Double.init)
        let renderHeight = CGFloat(
            min(max(requestedRenderHeight ?? 720, 720), 1_600)
        )
        let view = SettingsView()
            .environmentObject(previewStore)
            .environmentObject(obsManager)
            .frame(width: renderWidth, height: renderHeight)
            .background(Color(NSColor.windowBackgroundColor))

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: renderWidth, height: renderHeight)
        hosting.layoutSubtreeIfNeeded()
        let size = NSSize(width: renderWidth, height: renderHeight)

        let scale: CGFloat = 2.0
        let pixelW = Int(size.width * scale)
        let pixelH = Int(size.height * scale)

        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 32
        ) else {
            NSLog("[OBScene] Failed to create bitmap rep")
            return
        }
        bitmap.size = size

        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)

        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            NSLog("[OBScene] Failed to encode PNG")
            return
        }

        do {
            try data.write(to: URL(fileURLWithPath: path))
            NSLog("[OBScene] Rendered SettingsView to \(path) (\(pixelW)x\(pixelH))")
        } catch {
            NSLog("[OBScene] Failed to write \(path): \(error)")
        }
    }
}

extension AppDelegate {
    fileprivate func renderMenuBarDropdownToPNG(path: String) {
        let view = MenuBarDropdownMockupView()
            .fixedSize(horizontal: true, vertical: true)

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 1200)
        hosting.layoutSubtreeIfNeeded()
        let fitting = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: fitting)
        hosting.layoutSubtreeIfNeeded()

        let scale: CGFloat = 2.0
        let pixelW = Int(fitting.width * scale)
        let pixelH = Int(fitting.height * scale)

        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 32
        ) else {
            NSLog("[OBScene] Failed to create menu bitmap rep")
            return
        }
        bitmap.size = fitting

        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)

        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            NSLog("[OBScene] Failed to encode menu PNG")
            return
        }

        do {
            try data.write(to: URL(fileURLWithPath: path))
            NSLog("[OBScene] Rendered menu bar dropdown to \(path) (\(pixelW)x\(pixelH))")
        } catch {
            NSLog("[OBScene] Failed to write menu PNG \(path): \(error)")
        }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuState()
    }
}
