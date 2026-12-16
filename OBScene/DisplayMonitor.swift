import Foundation
import CoreGraphics
import AppKit

extension Notification.Name {
    static let displayTriggerFired = Notification.Name("displayTriggerFired")
    static let displayUnplugTriggerFired = Notification.Name("displayUnplugTriggerFired")
    static let externalDisplayCountChanged = Notification.Name("externalDisplayCountChanged")
    static let obsConnectionChanged = Notification.Name("obsConnectionChanged")
}

// File-scoped C-compatible callback function. Storing it in a `let` of the
// concrete `CGDisplayReconfigurationCallBack` type guarantees we get the SAME
// function pointer every time we register and remove it. (Passing two different
// closure literals to register/remove would yield two different thunks and
// silently leak the registration — which is exactly the bug we're fixing.)
private let displayReconfigurationCallback: CGDisplayReconfigurationCallBack = { displayID, flags, userInfo in
    guard let userInfo = userInfo else { return }
    let monitor = Unmanaged<DisplayMonitor>.fromOpaque(userInfo).takeUnretainedValue()
    // Respond to display add/remove events after reconfiguration is complete
    if flags.contains(.addFlag) || flags.contains(.removeFlag) {
        // Only process when the reconfiguration is done (no beginFlag)
        if !flags.contains(.beginConfigurationFlag) {
            DispatchQueue.main.async {
                monitor.handleDisplayChange()
            }
        }
    }
}

class DisplayMonitor {
    static let shared = DisplayMonitor()

    private(set) var externalDisplayCount: Int = 0
    private var activeDisplayCount: Int = 0
    private var builtInDisplayOnline = false
    private var isMonitoring = false
    private var wakeObserver: NSObjectProtocol?
    /// Each event family owns its own settle window. Repeated callbacks replace
    /// only the matching trigger, so a display callback cannot cancel a
    /// pending wake or recording-start recovery (and vice versa).
    private var captureRecoveryWorkItems:
        [MacOSCaptureRecoveryTrigger: DispatchWorkItem] = [:]
    private var captureRecoveryGenerations:
        [MacOSCaptureRecoveryTrigger: Int] = [:]
    private var lastAutomaticDisplayProfileID: UUID?

    /// Per-profile pending trigger work items, keyed by profile ID.
    private var triggerWorkItems: [UUID: DispatchWorkItem] = [:]

    /// Per-profile in-flight inter-action dispatch work items. When a trigger
    /// fires and `delayBetweenActions > 0`, each action (except the first) is
    /// dispatched as a separate DispatchWorkItem with a staggered deadline.
    /// Cancelling the profile's trigger also cancels any still-pending action
    /// work items from a previous firing.
    private var inFlightActionWorkItems: [UUID: [DispatchWorkItem]] = [:]

    private init() {
        updateDisplayCount()
    }

    deinit {
        stopMonitoring()
        cancelAllPendingTriggers()
    }

    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        // Use passUnretained: DisplayMonitor.shared lives for the app lifetime,
        // and we don't want the C registration to keep an extra retain that
        // would only be released by an explicit unregister.
        let context = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, context)

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWake()
        }
    }

    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Pass the SAME function pointer we registered with so the runtime can
        // actually find and remove the registration.
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, context)

        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        cancelAllCaptureRecovery()
    }

    func scheduleLoginTriggers() {
        let profiles = ConfigStore.shared.config.profiles.filter { $0.isEnabled && $0.runAtLogin }
        guard !profiles.isEmpty else { return }

        let displays = updateDisplayCount() ? externalDisplayCount : nil
        let names = USBMonitor.shared.connectedDeviceMatchNames
        let matching = profiles.filter { $0.matchesLogin(externalDisplays: displays, usbNames: names) }
        ActivityLog.shared.log(.info,
            "Login: external displays=\(displays.map(String.init) ?? "unknown"), USB available=\(names != nil), matching profiles=\(matching.count)")
        for profile in matching {
            scheduleTrigger(for: profile, source: .login)
        }
    }

    fileprivate func handleDisplayChange() {
        let previousCount = externalDisplayCount
        updateDisplayCount()

        NotificationCenter.default.post(name: .externalDisplayCountChanged, object: nil)

        if externalDisplayCount > previousCount {
            ActivityLog.shared.log(
                .displayConnected,
                "External display connected (\(externalDisplayCount) total)"
            )
            // A dock can announce several displays in quick succession. Each
            // additional connection restarts the single ten-second settle
            // window, so recovery runs once against the final topology.
            scheduleCaptureRecovery(for: .displayConnected)
        } else if externalDisplayCount < previousCount {
            ActivityLog.shared.log(
                .displayDisconnected,
                "External display disconnected (\(externalDisplayCount) total)"
            )
            // Do not reactivate capture against a topology that is already
            // disappearing.
            cancelCaptureRecovery(for: .displayConnected)
        }

        // Evaluate each enabled display profile independently. A profile
        // only fires on its own configured edge (plug-in OR plug-out, not
        // both) — users combine two profiles to react to both edges.
        let store = ConfigStore.shared
        let displayProfiles = store.enabledProfiles(ofType: .display)

        for profile in displayProfiles {
            let required = profile.requiredExternalDisplays
            let crossedUp = externalDisplayCount >= required && previousCount < required
            let crossedDown = externalDisplayCount < required && previousCount >= required

            switch profile.mode {
            case .plugIn:
                if crossedUp {
                    scheduleTrigger(for: profile)
                }
                if crossedDown {
                    // A plug-in profile that was armed but hasn't fired yet
                    // should be cancelled when the condition goes away. The
                    // plug-out edge itself is someone else's problem (handled
                    // by plug-out profiles further down this loop).
                    if triggerWorkItems[profile.id] != nil {
                        cancelPendingTrigger(for: profile.id)
                        OBSWebSocketManager.shared.cancelInflightEnsureConnected()
                        // Pair with the user-visible "Trigger scheduled" log
                        // so a user staring at the Activity tab sees the
                        // schedule → cancel → (no fire) story instead of a
                        // dangling "scheduled" line.
                        ActivityLog.shared.log(.info,
                            "Pending trigger cancelled (\(profile.name))",
                            userVisible: true)
                    }
                }
            case .plugOut:
                if crossedDown {
                    scheduleTrigger(for: profile)
                }
                if crossedUp {
                    // Plug-out profile armed by an earlier drop but displays
                    // came back before the delay elapsed — cancel.
                    if triggerWorkItems[profile.id] != nil {
                        cancelPendingTrigger(for: profile.id)
                        // Same pairing logic as the plug-in cancel above —
                        // the user saw "scheduled", they should see
                        // "cancelled" too.
                        ActivityLog.shared.log(.info,
                            "Pending plug-out trigger cancelled (\(profile.name))",
                            userVisible: true)
                    }
                }
            }
        }

    }

    @discardableResult
    private func updateDisplayCount() -> Bool {
        guard let counts = Self.readDisplayCounts() else { return false }
        activeDisplayCount = counts.active
        externalDisplayCount = counts.external
        builtInDisplayOnline = counts.active != counts.external
        return true
    }

    private static func readDisplayCounts() -> (active: Int, external: Int)? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success, count > 0 else { return nil }
        let external = displays.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }
        return (Int(count), external.count)
    }

    /// True iff this profile has any OBS-facing work configured — an
    /// action, or a scene collection / profile / scene selection. Script-only
    /// profiles (runScript set, nothing else) return false and therefore
    /// don't cause OBS warm-up, auto-launch, or the full connect pipeline to
    /// run. Kept as a `static` so the scheduling helpers can call it before
    /// an instance is required on the trigger hot path.
    private static func profileHasOBSWork(_ profile: TriggerProfile) -> Bool {
        return !profile.actions.isEmpty
            || !profile.selectedSceneCollection.isEmpty
            || !profile.selectedProfile.isEmpty
            || !profile.selectedScene.isEmpty
    }

    private enum TriggerSource: String {
        case display = "Display"
        case usb = "USB"
        case wake = "Wake / lid-open"
        case login = "Login"
    }

    private func scheduleTrigger(
        for profile: TriggerProfile,
        source: TriggerSource = .display
    ) {
        cancelPendingTrigger(for: profile.id)

        let profileId = profile.id
        let delay = profile.triggerDelay
        let workItem = DispatchWorkItem { [weak self] in
            self?.executeTrigger(for: profileId, atLogin: source == .login)
        }
        triggerWorkItems[profileId] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: workItem)

        print("[OBScene] \(source.rawValue) trigger scheduled in \(delay)s for profile '\(profile.name)'")
        ActivityLog.shared.log(
            .triggerScheduled,
            "\(source.rawValue) trigger scheduled in \(delay)s (\(profile.name))"
        )

        // Login can start partway through dock enumeration. Don't launch OBS
        // with a provisional selection before the profile's delay has elapsed.
        // A configured restart needs the normal connection warm-up if OBS is
        // already open. The app starts that connection on launch.
        guard source != .login else { return }

        // Kick off OBS auto-launch + WebSocket warm-up in parallel with the
        // countdown so that by the time the delay elapses, OBS is hopefully
        // already up and connected. Net plug-in-to-recording time stays close
        // to `delay` seconds even when OBS is cold. Skipped for script-only
        // profiles so the hook doesn't incur an unexpected OBS launch.
        let obs = OBSWebSocketManager.shared
        let config = ConfigStore.shared.config
        if Self.profileHasOBSWork(profile)
            && !obs.isConnected
            && config.hasBeenConfigured
            && !config.obsHost.isEmpty
        {
            _ = obs.ensureConnected(
                host: config.obsHost,
                port: config.obsPort,
                password: config.obsPassword,
                autoLaunch: config.autoLaunchOBS,
                timeoutSeconds: config.obsLaunchTimeoutSeconds,
                selectedProfile: profile.selectedProfile,
                selectedSceneCollection: profile.selectedSceneCollection,
                selectedScene: profile.selectedScene,
                onReady: { _ in }
            )
        }
    }

    private func cancelPendingTrigger(for profileId: UUID) {
        triggerWorkItems[profileId]?.cancel()
        triggerWorkItems.removeValue(forKey: profileId)
        cancelInFlightActions(for: profileId)
    }

    private func cancelAllPendingTriggers() {
        for (_, item) in triggerWorkItems {
            item.cancel()
        }
        triggerWorkItems.removeAll()
        for (_, items) in inFlightActionWorkItems {
            for item in items { item.cancel() }
        }
        inFlightActionWorkItems.removeAll()
    }

    private func handleWake() {
        updateDisplayCount()
        NotificationCenter.default.post(name: .externalDisplayCountChanged, object: nil)
        ActivityLog.shared.log(
            .info,
            "Mac woke with \(externalDisplayCount) external display(s); reconciling OBS state"
        )

        // Wake/lid-open is a first-class configurable trigger. It deliberately
        // uses the normal profile pipeline so the user chooses the exact
        // scene/action/script combination and delay; merely waking the Mac
        // does not imply any capture mutation by itself.
        let wakeProfiles = WakeTriggerPolicy.profilesToFire(
            from: ConfigStore.shared.config.profiles
        )
        for profile in wakeProfiles {
            scheduleTrigger(for: profile, source: .wake)
        }

        // Lid-open and other system wakes can return ScreenCaptureKit with its
        // prior display stream stopped. Give the topology ten seconds to settle
        // before one native Reactivate Capture attempt.
        scheduleCaptureRecovery(for: .wake)
        reconcileLastDisplayProfileAfterWake()
    }

    func scheduleCaptureRecovery(for trigger: MacOSCaptureRecoveryTrigger) {
        precondition(Thread.isMainThread)
        cancelCaptureRecovery(for: trigger)
        guard ConfigStore.shared.config
            .automaticallyRecoverOBSAfterWakeAndDisplayChanges else {
            return
        }
        let generation = captureRecoveryGenerations[trigger, default: 0] + 1
        captureRecoveryGenerations[trigger] = generation
        CaptureRecoveryDiagnostics.shared.record(
            "recovery_scheduled",
            reason: trigger.label,
            details: [
                "attemptDelaysSeconds": trigger.delays
                    .map { String($0) }
                    .joined(separator: ","),
                "activeDisplayCount": String(activeDisplayCount),
                "externalDisplayCount": String(externalDisplayCount),
                "builtInDisplayOnline": String(builtInDisplayOnline)
            ]
        )

        guard let delay = trigger.delays.first else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.captureRecoveryGenerations[trigger] == generation else {
                return
            }
            self.captureRecoveryWorkItems.removeValue(forKey: trigger)
            guard ConfigStore.shared.config
                .automaticallyRecoverOBSAfterWakeAndDisplayChanges else {
                return
            }
            self.requestCaptureRecovery(
                reason: "\(trigger.label), attempt 1"
            )
        }
        captureRecoveryWorkItems[trigger] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelCaptureRecovery(
        for trigger: MacOSCaptureRecoveryTrigger
    ) {
        captureRecoveryGenerations[trigger, default: 0] += 1
        captureRecoveryWorkItems.removeValue(forKey: trigger)?.cancel()
    }

    private func cancelAllCaptureRecovery() {
        for (_, item) in captureRecoveryWorkItems {
            item.cancel()
        }
        captureRecoveryWorkItems.removeAll()
        for trigger in Array(captureRecoveryGenerations.keys) {
            captureRecoveryGenerations[trigger, default: 0] += 1
        }
    }

    private func requestCaptureRecovery(reason: String) {
        CaptureRecoveryDiagnostics.shared.record(
            "attempt_requested",
            reason: reason,
            details: [
                "activeDisplayCount": String(activeDisplayCount),
                "externalDisplayCount": String(externalDisplayCount),
                "builtInDisplayOnline": String(builtInDisplayOnline)
            ]
        )
        let obs = OBSWebSocketManager.shared
        if obs.isConnected {
            obs.reactivateStoppedMacOSScreenCaptures(reason: reason)
            return
        }

        // Display recovery never launches OBS. If OBS is already running but
        // its socket bounced, reconnect to that process and then perform the
        // same native property-button request.
        let config = ConfigStore.shared.config
        guard obs.isOBSRunning(),
              config.hasBeenConfigured,
              !config.obsHost.isEmpty else {
            ActivityLog.shared.log(
                .info,
                "macOS capture recovery skipped: OBS is not running or configured (\(reason))"
            )
            UserNotifier.post(
                title: "OBScene: Capture refresh skipped",
                body: "OBS is not running or its WebSocket connection is not configured."
            )
            return
        }

        _ = obs.ensureConnected(
            host: config.obsHost,
            port: config.obsPort,
            password: config.obsPassword,
            autoLaunch: false,
            timeoutSeconds: 10
        ) { result in
            switch result {
            case .connected:
                obs.reactivateStoppedMacOSScreenCaptures(reason: reason)
            case .cancelled:
                break
            case .obsNotInstalled:
                UserNotifier.post(
                    title: "OBScene: Capture refresh skipped",
                    body: "OBS Studio is not installed."
                )
            case .autoLaunchDisabled:
                UserNotifier.post(
                    title: "OBScene: Capture refresh skipped",
                    body: "OBS is not running; capture refresh never launches it automatically."
                )
            case .websocketUnavailable:
                UserNotifier.post(
                    title: "OBScene: Capture refresh failed",
                    body: "OBS is running, but its WebSocket server did not respond."
                )
            }
        }
    }

    /// Reapply only the OBS selections from the display profile that was
    /// active when this OBScene process went to sleep. Scripts and output
    /// actions are deliberately not replayed. This repairs the specific
    /// interrupted state where OBS acknowledged the profile switch, macOS
    /// slept before the scene-collection verification completed, and wake
    /// otherwise left OBS permanently half-switched.
    private func reconcileLastDisplayProfileAfterWake() {
        guard ConfigStore.shared.config
            .automaticallyRecoverOBSAfterWakeAndDisplayChanges else {
            return
        }
        guard let profileID = lastAutomaticDisplayProfileID else {
            return
        }
        let profiles = ConfigStore.shared.config.profiles
        guard let profile = profiles.first(where: { $0.id == profileID }),
              profile.isEnabled,
              profile.triggerType == TriggerProfile.TriggerType.display else {
            return
        }

        guard profile.matchesConnection(externalDisplayCount >= profile.requiredExternalDisplays) else {
            ActivityLog.shared.log(
                .info,
                "Wake reconciliation skipped: display condition no longer matches '\(profile.name)'"
            )
            return
        }

        let obs = OBSWebSocketManager.shared
        let run = { [weak self] in
            self?.reconcileOBSSelections(for: profile)
        }
        if obs.isConnected {
            run()
            return
        }

        let config = ConfigStore.shared.config
        guard obs.isOBSRunning(),
              config.hasBeenConfigured,
              !config.obsHost.isEmpty else {
            return
        }
        _ = obs.ensureConnected(
            host: config.obsHost,
            port: config.obsPort,
            password: config.obsPassword,
            autoLaunch: false,
            timeoutSeconds: 10
        ) { result in
            if case .connected = result {
                run()
            }
        }
    }

    private func reconcileOBSSelections(for profile: TriggerProfile) {
        let obs = OBSWebSocketManager.shared
        ActivityLog.shared.log(
            .info,
            "Wake reconciliation started for '\(profile.name)'"
        )

        func runProfile(then next: @escaping () -> Void) {
            guard !profile.selectedProfile.isEmpty else {
                next()
                return
            }
            obs.setProfileAndVerify(profile.selectedProfile) { _ in next() }
        }

        func runSceneCollection(then next: @escaping () -> Void) {
            guard !profile.selectedSceneCollection.isEmpty else {
                next()
                return
            }
            obs.setSceneCollectionAndVerify(profile.selectedSceneCollection) { _ in
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + Self.collectionSettleDelay,
                    execute: next
                )
            }
        }

        func runScene(then next: @escaping () -> Void) {
            guard !profile.selectedScene.isEmpty else {
                next()
                return
            }
            obs.setScene(profile.selectedScene)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.sceneToActionsDelay,
                execute: next
            )
        }

        runProfile {
            runSceneCollection {
                runScene {
                    ActivityLog.shared.log(
                        .info,
                        "Wake reconciliation finished for '\(profile.name)'"
                    )
                }
            }
        }
    }

    /// Cancel any still-pending staggered action dispatches for a profile.
    /// Safe to call even when the list is empty. Used both when a profile's
    /// trigger is cancelled mid-flight and at the top of each new firing to
    /// avoid overlapping dispatches from back-to-back triggers.
    private func cancelInFlightActions(for profileId: UUID) {
        if let items = inFlightActionWorkItems[profileId] {
            for item in items { item.cancel() }
        }
        inFlightActionWorkItems.removeValue(forKey: profileId)
    }

    /// Schedule a trigger for a USB profile.
    func scheduleUSBTrigger(for profile: TriggerProfile) {
        scheduleTrigger(for: profile, source: .usb)
    }

    /// Cancel any pending trigger for a USB profile. Used when the matching
    /// USB device disappears before the profile's plug-in delay elapses.
    func cancelUSBPendingTrigger(for profile: TriggerProfile) {
        if triggerWorkItems[profile.id] != nil {
            cancelPendingTrigger(for: profile.id)
            // Pair with the user-visible "USB trigger scheduled" log so the
            // schedule → cancel pair stays consistent in the Activity tab.
            ActivityLog.shared.log(.info,
                "Pending USB trigger cancelled (\(profile.name))",
                userVisible: true)
        }
    }

    /// Run the full trigger path for a specific profile. Used by the Settings
    /// "Simulate Trigger" button so the user can dry-run their configuration
    /// without replugging. Bypasses the `isEnabled` gate (the user explicitly
    /// asked to simulate this profile) and passes `isSimulated: true` down
    /// the pipeline so the OBS-restart-before-run failure paths still run the
    /// activate script — a Simulate click should "do everything", even if a
    /// step like the OBS restart can't complete (OBS not installed, terminate
    /// AE blocked, websocket-ready timeout, etc.).
    func runTestTrigger(for profile: TriggerProfile) {
        cancelPendingTrigger(for: profile.id)
        // Surface the simulate-click in the user-facing Activity tab so a
        // dry-run on a script-only profile (which never reaches the
        // .triggerFired log because `runTriggerActions` is skipped) still
        // shows feedback in the default (non-verbose) view.
        ActivityLog.shared.log(.info,
            "Test trigger requested (\(profile.name))",
            userVisible: true)
        executeTrigger(for: profile.id, isSimulated: true)
    }

    /// Legacy test trigger for backward compat — fires the first enabled profile.
    func runTestTrigger() {
        let profiles = ConfigStore.shared.config.profiles.filter { $0.isEnabled }
        if let first = profiles.first {
            runTestTrigger(for: first)
        } else {
            ActivityLog.shared.log(.info, "No enabled profiles to test")
        }
    }

    func executeTrigger(for profileId: UUID, isSimulated: Bool = false, atLogin: Bool = false) {
        triggerWorkItems.removeValue(forKey: profileId)

        // Look up the profile from the current config (it may have been edited
        // since the trigger was scheduled). For simulated triggers we
        // intentionally skip the `isEnabled` check — Simulate Trigger is a
        // dry-run aid, and silently dropping it because the user toggled the
        // profile off while configuring would defeat the point.
        guard let profile = ConfigStore.shared.config.profiles.first(where: { $0.id == profileId }) else {
            print("[OBScene] Trigger fired but profile not found")
            return
        }
        if !isSimulated && !profile.isEnabled {
            print("[OBScene] Trigger fired but profile is disabled")
            return
        }
        // The dock may finish enumerating or disappear during the configured
        // delay. Recheck without consuming an edge meant for the live monitor.
        if atLogin && !profile.matchesLogin(
            externalDisplays: profile.triggerType == .display ? Self.readDisplayCounts()?.external : nil,
            usbNames: profile.triggerType == .usbDevice ? USBMonitor.shared.currentDeviceMatchNames() : nil
        ) {
            ActivityLog.shared.log(.info, "Login trigger cancelled (\(profile.name))", userVisible: true)
            return
        }
        if !isSimulated && profile.triggerType == .display {
            lastAutomaticDisplayProfileID = profile.id
        }

        // Classify the per-profile shell hook before OBS connection gating so
        // script-only profiles still work when OBS is unavailable. Hooks without
        // a restart remain detached; restart-ordered hooks completion-gate their
        // next phase below. Empty runScript values are no-ops in ScriptRunner. (Codex task: 019ff120-ea11-71a3-8b65-c55b45cac2fe)
        let hasScript = !profile.runScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        // If the profile has both a script AND `restartOBSBeforeRun`, the
        // script must run around the OBS restart (workaround for the Custom
        // Browser Dock refresh limitation — full app restart is the only
        // reliable way to make a dock pick up an updated URL). The default
        // ordering is restart-then-script, but the user can flip it via
        // `runScriptBeforeRestart` so the script fires first while OBS is
        // still alive (e.g. for scripts that talk to OBS over the WebSocket
        // before tearing it down).
        //
        // Timing semantics for both restart/script orderings:
        //   - The script is launched via `ScriptRunner.runAndWait(...)`. In
        //     script-before-restart mode, the restart waits for it. In the
        //     default restart-before-script mode, the later profile,
        //     collection, scene, and output actions wait for it. This avoids
        //     recording or streaming before a preparation script has landed.
        //   - There's a hard 60s safety cap. If the user's script hangs
        //     indefinitely we DON'T want to lock up the whole trigger
        //     pipeline; we log a warning, leave the script running detached
        //     in the background, and proceed with the next phase. The
        //     orphaned process re-parents to launchd, same as the existing
        //     fire-and-forget contract.
        //   - We still route the restart through `OBSAppController.restartOBS`
        //     so the streaming/recording short-circuit, throttle, and
        //     concurrent-restart in-flight check all apply unchanged.
        //   - Simulate Trigger correctness: in the script-before-restart
        //     branch the script is fired BEFORE we call into restartOBS, so
        //     the dry-run side effect lands regardless of how the restart
        //     subsequently behaves (skipped, throttled, terminate timeout,
        //     relaunch error, websocket-ready timeout). That preserves the
        //     guarantee added in commit 338f70d that a Simulate click always
        //     runs the activate script. We pass `isSimulated` through so the
        //     `restartOBS` path keeps using its existing semantics (real
        //     triggers abort the rest of the pipeline on restart failure;
        //     simulated triggers do not need the legacy `beforeRun` re-fire
        //     here because the script already ran).
        //
        // For all other cases (no script, or script but no restart), keep
        // the original synchronous behaviour.
        if hasScript && profile.restartOBSBeforeRun {
            if profile.runScriptBeforeRestart {
                ActivityLog.shared.log(.info,
                    "Run-script-before-restart requested (\(profile.name))",
                    userVisible: true)
                ActivityLog.shared.log(.info,
                    "Running profile script and waiting for exit (\(profile.name))",
                    userVisible: true)
                let scriptStartedAt = Date()
                ScriptRunner.runAndWait(
                    script: profile.runScript,
                    profileName: profile.name,
                    timeout: Self.restartOrderedScriptTimeout
                ) { [weak self] outcome in
                    guard let self = self else { return }
                    let elapsed = Date().timeIntervalSince(scriptStartedAt)
                    // Pair every script-outcome with the user-visible
                    // "Running profile script and waiting…" start line so
                    // the Activity tab shows the script's actual fate
                    // (status / signal / failed-to-launch / timed-out) and
                    // not a half-told story.
                    switch outcome {
                    case .exited(let status):
                        ActivityLog.shared.log(.info,
                            "Script finished in \(String(format: "%.1f", elapsed))s with status \(status) — proceeding with restart (\(profile.name))",
                            userVisible: true)
                    case .signalled(let signal):
                        ActivityLog.shared.log(.info,
                            "Script terminated by signal \(signal) after \(String(format: "%.1f", elapsed))s — proceeding with restart (\(profile.name))",
                            userVisible: true)
                    case .failedToLaunch(let reason):
                        ActivityLog.shared.log(.info,
                            "Script failed to launch (\(reason)) — proceeding with restart (\(profile.name))",
                            userVisible: true)
                    case .timedOut:
                        ActivityLog.shared.log(.info,
                            "Script still running after \(Int(Self.restartOrderedScriptTimeout))s timeout — leaving it detached and proceeding with restart (\(profile.name))",
                            userVisible: true)
                    }

                    // The restart continuation must not re-run the script: it
                    // has already exited or timed out. It resumes the OBS
                    // pipeline only after the required restart succeeds.
                    OBSAppController.restartOBS(
                        profileName: profile.name,
                        selectedProfile: profile.selectedProfile,
                        selectedSceneCollection: profile.selectedSceneCollection,
                        selectedScene: profile.selectedScene,
                        isSimulated: isSimulated
                    ) { [weak self] canRunOBSWork in
                        guard let self = self else { return }
                        guard canRunOBSWork else { // A refused restart must not become the live collection switch that the restart was meant to avoid.
                            ActivityLog.shared.log(.info, "Skipping OBS actions because the required restart did not complete (\(profile.name))", userVisible: true)
                            return
                        }

                        // Same script-only fast-path check as the synchronous branch.
                        if !Self.profileHasOBSWork(profile) { return }

                        // Resume the OBS pipeline after a successful restart or
                        // a cold launch; safe aborts leave the existing OBS state alone.
                        self.continueOBSPipeline(for: profile, isSimulated: isSimulated)
                    }
                }
                return
            }

            ActivityLog.shared.log(.info,
                "Restart-before-run requested (\(profile.name))",
                userVisible: true)
            OBSAppController.restartOBS(
                profileName: profile.name,
                selectedProfile: profile.selectedProfile,
                selectedSceneCollection: profile.selectedSceneCollection,
                selectedScene: profile.selectedScene,
                isSimulated: isSimulated
            ) { [weak self] canRunOBSWork in
                guard let self = self else { return }
                ActivityLog.shared.log(.info,
                    "Running profile script for \"\(profile.name)\" — waiting before OBS actions.",
                    userVisible: true)
                let scriptStartedAt = Date()
                ScriptRunner.runAndWait(
                    script: profile.runScript,
                    profileName: profile.name,
                    timeout: Self.restartOrderedScriptTimeout
                ) { [weak self] outcome in
                    guard let self = self else { return }
                    let elapsed = Date().timeIntervalSince(scriptStartedAt)
                    let nextPhase = canRunOBSWork ? "Proceeding with OBS actions." : "Leaving OBS unchanged because the required restart did not complete."
                    switch outcome {
                    case .exited(let status):
                        ActivityLog.shared.log(.info,
                            "Profile script for \"\(profile.name)\" finished in \(String(format: "%.1f", elapsed))s (status \(status)). \(nextPhase)",
                            userVisible: true)
                    case .signalled(let signal):
                        ActivityLog.shared.log(.info,
                            "Profile script for \"\(profile.name)\" terminated by signal \(signal) after \(String(format: "%.1f", elapsed))s. \(nextPhase)",
                            userVisible: true)
                    case .failedToLaunch(let reason):
                        ActivityLog.shared.log(.info,
                            "Couldn't launch profile script for \"\(profile.name)\": \(reason). \(nextPhase)",
                            userVisible: true)
                    case .timedOut:
                        ActivityLog.shared.log(.info,
                            "Profile script for \"\(profile.name)\" still running after \(Int(Self.restartOrderedScriptTimeout))s; leaving it in the background. \(nextPhase)",
                            userVisible: true)
                    }

                    // Same script-only fast-path check as the synchronous branch.
                    guard canRunOBSWork else { return } // Preserve script execution on safe restart aborts, but never change scenes or start outputs afterward.
                    if !Self.profileHasOBSWork(profile) { return }

                    // Resume the OBS pipeline only after the post-restart script
                    // exits (or reaches its safety timeout), so later profile,
                    // collection, scene, and output actions cannot race it.
                    self.continueOBSPipeline(for: profile, isSimulated: isSimulated)
                }
            }
            return
        }

        if hasScript {
            ActivityLog.shared.log(.info,
                "Running profile script (\(profile.name))",
                userVisible: true)
            ScriptRunner.run(script: profile.runScript, profileName: profile.name)
        }

        // Script-only fast path: if the profile has no OBS work to do
        // (no actions queued, no scene collection / profile / scene selected),
        // we're done after the script. This avoids an otherwise-avoidable
        // OBS connect / auto-launch side effect for users who just want a
        // shell hook on plug in/out without touching OBS at all. The same
        // predicate gates the warm-up in scheduleTrigger/scheduleUSBTrigger
        // so the OBS connection is never even started for script-only
        // profiles.
        if hasScript && !Self.profileHasOBSWork(profile) {
            return
        }

        continueOBSPipeline(for: profile, isSimulated: isSimulated)
    }

    /// Drives the OBS-connection / action-firing tail of the trigger pipeline.
    /// Extracted from `executeTrigger` so the restart-OBS-before-run flow can
    /// also call into it once the restart settles.
    private func continueOBSPipeline(for profile: TriggerProfile, isSimulated: Bool = false) {
        let config = ConfigStore.shared.config
        let obs = OBSWebSocketManager.shared

        // Fast path: already connected, fire immediately.
        if obs.isConnected {
            runTriggerActions(for: profile, isSimulated: isSimulated)
            return
        }

        // Not connected. Try to auto-launch OBS.
        guard config.hasBeenConfigured, !config.obsHost.isEmpty else {
            print("[OBScene] Trigger fired but OBS connection is not configured")
            ActivityLog.shared.log(.info,
                "Trigger fired, but OBS not configured (\(profile.name))",
                userVisible: true)
            return
        }

        let obsAlreadyRunning = obs.isOBSRunning()
        let timeout = obsAlreadyRunning ? 10 : config.obsLaunchTimeoutSeconds

        print("[OBScene] Trigger fired for '\(profile.name)', waiting for OBS WebSocket (timeout: \(timeout)s)")
        ActivityLog.shared.log(.info, "Waiting for OBS WebSocket (\(timeout)s) (\(profile.name))")

        _ = obs.ensureConnected(
            host: config.obsHost,
            port: config.obsPort,
            password: config.obsPassword,
            autoLaunch: config.autoLaunchOBS,
            timeoutSeconds: timeout,
            selectedProfile: profile.selectedProfile,
            selectedSceneCollection: profile.selectedSceneCollection,
            selectedScene: profile.selectedScene,
            onReady: { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .connected:
                    self.runTriggerActions(for: profile, isSimulated: isSimulated)
                case .cancelled:
                    print("[OBScene] Auto-launch cancelled for '\(profile.name)'")
                case .obsNotInstalled:
                    print("[OBScene] OBS is not installed")
                    ActivityLog.shared.log(.info,
                        "OBS is not installed",
                        userVisible: true)
                    UserNotifier.post(
                        title: "OBScene: OBS not installed",
                        body: "OBS Studio isn't installed on this Mac. Download it from obsproject.com/download."
                    )
                case .autoLaunchDisabled:
                    print("[OBScene] Trigger fired but OBS is not running and auto-launch is disabled")
                    ActivityLog.shared.log(.info,
                        "OBS not running and auto-launch disabled",
                        userVisible: true)
                    UserNotifier.post(
                        title: "OBScene: OBS not running",
                        body: "Enable auto-launch in Settings or start OBS manually."
                    )
                case .websocketUnavailable:
                    print("[OBScene] OBS is up but WebSocket didn't become available in time")
                    ActivityLog.shared.log(.info,
                        "OBS WebSocket did not respond in time",
                        userVisible: true)
                    UserNotifier.post(
                        title: "OBScene: couldn't connect to OBS",
                        body: "OBS is running but its WebSocket server didn't respond. Enable it in Tools → WebSocket Server Settings."
                    )
                }
            }
        )
    }

    // MARK: - Trigger step delays
    //
    // Empirically OBS has well-known race conditions when you fire
    // `SetCurrentSceneCollection`, `SetCurrentProfile`, `SetCurrentProgramScene`,
    // and `StartRecord` at once over the WebSocket:
    //
    //   * `SetCurrentSceneCollection` reloads OBS's entire scene list
    //     asynchronously on OBS's side. Immediately issuing a
    //     `SetCurrentProgramScene` for a scene defined in the new collection
    //     can silently fail because the new scenes haven't been indexed yet.
    //   * Profile switches re-read recording/encoder settings. `StartRecord`
    //     fired before the profile has applied can use the old output path /
    //     encoder settings.
    //
    // As of 2026-04-18 we now verify each profile / scene-collection change
    // landed by polling OBS for the current value, with up to 3 retries on
    // failure — see `setProfileAndVerify` / `setSceneCollectionAndVerify`
    // in `OBSWebSocketManager`. That replaces the blind fixed-delay approach
    // for those two steps. We still use a short fixed delay between the
    // verified scene-collection set and the scene/action phase, because the
    // scene list itself is populated by OBS asynchronously after the
    // collection switch (the WebSocket v5 request ACK returns before the
    // new scenes are indexed).
    //
    // Order note (Ethan's diagnosis, 2026-04-18): profile switches lag more
    // than scene-collection switches, so we now switch the PROFILE FIRST
    // and the scene collection SECOND. That makes the overall operation
    // land more deterministically — by the time the scene-collection change
    // completes, the profile has settled too.
    /// Hard cap on how long either restart/script ordering blocks its next
    /// phase waiting for the user's script to exit. If the script hangs longer
    /// than this we log a warning, leave the child process running detached,
    /// and proceed. 60s covers the common 1-5s network/OBS helper while
    /// guaranteeing OBScene never locks up indefinitely on a broken script.
    private static let restartOrderedScriptTimeout: TimeInterval = 60.0

    private static let sceneToActionsDelay:      TimeInterval = 0.25 // 250ms
    /// Brief settle delay after a verified scene-collection change before
    /// we ask OBS for the new scene list. OBS repopulates `GetSceneList`
    /// asynchronously after the collection switch; the verification poll
    /// tells us the collection name flipped but doesn't guarantee the scene
    /// list has been rebuilt yet.
    private static let collectionSettleDelay:    TimeInterval = 0.5  // 500ms

    /// Restore only missing Custom Browser Docks after the verified OBS
    /// profile/collection/scene pipeline has settled. Keeping this separate
    /// from `runScript` makes the automation visible and independently
    /// configurable in Settings instead of hiding it inside profile commands.
    ///
    /// The standalone helper is intentionally one-shot and visibility-only:
    /// it checks "set channels" and "chat" through the closed Docks menu,
    /// presses each hidden item at most once, and skips overlapping runs.
    private func restoreMissingCustomBrowserDocksIfEnabled(
        for profile: TriggerProfile
    ) {
        guard ConfigStore.shared.config
            .restoreMissingCustomBrowserDocksAfterProfileChanges else {
            return
        }
        ActivityLog.shared.log(
            .info,
            "Restoring missing Custom Browser Docks (\(profile.name))"
        )
        ScriptRunner.run(
            script: "restore-obs-browser-docks",
            profileName: "\(profile.name) — Custom Browser Docks"
        )
    }

    private func runTriggerActions(for profile: TriggerProfile, isSimulated: Bool = false) {
        let obs = OBSWebSocketManager.shared

        let simTag = isSimulated ? " (simulated)" : ""
        print("[OBScene] Trigger fired for '\(profile.name)' (\(profile.triggerEventShortLabel))!\(simTag) Executing OBS actions...")
        ActivityLog.shared.log(.triggerFired,
            "Trigger fired — executing actions (\(profile.name))\(simTag)")

        // Both plug-in and plug-out fire the same notification; consumers can
        // inspect `profile.mode` if they care. The userInfo's `isSimulated`
        // flag lets observers (AppDelegate's last-trigger recorder + user
        // notification poster) distinguish auto from manual re-trigger.
        let firedNotification: Notification.Name = profile.usesPlugOutSemantics
            ? .displayUnplugTriggerFired
            : .displayTriggerFired
        NotificationCenter.default.post(
            name: firedNotification,
            object: nil,
            userInfo: [
                "profile": profile,
                "isSimulated": isSimulated
            ]
        )

        // Profile FIRST, scene collection SECOND. See the MARK comment above
        // for rationale. Both are verified + retried on failure; the error
        // case is surfaced via ActivityLog + UserNotifier and does NOT abort
        // the trigger — we still try to advance to the scene / actions so
        // that e.g. a missing profile doesn't suppress "Start Recording"
        // on a reasonable default profile OBS is already on.
        func runProfile(then next: @escaping () -> Void) {
            if profile.selectedProfile.isEmpty {
                next()
                return
            }
            obs.setProfileAndVerify(profile.selectedProfile) { _ in
                next()
            }
        }

        func runSceneCollection(then next: @escaping () -> Void) {
            if profile.selectedSceneCollection.isEmpty {
                next()
                return
            }
            obs.setSceneCollectionAndVerify(profile.selectedSceneCollection) { _ in
                // Even after verification, the new scene list may not be
                // populated in OBS yet; wait briefly before the scene step.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + Self.collectionSettleDelay,
                    execute: next
                )
            }
        }

        func runScene(then next: @escaping () -> Void) {
            if profile.selectedScene.isEmpty {
                next()
                return
            }
            obs.setScene(profile.selectedScene)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.sceneToActionsDelay,
                execute: next
            )
        }

        func runConfiguredActions() {
            // Clear any leftover in-flight dispatches from a prior firing of
            // this profile before scheduling a new batch.
            self.cancelInFlightActions(for: profile.id)

            let betweenDelay = max(0.0, profile.delayBetweenActions)
            let profileId = profile.id

            // Closure that actually fires a single action. Kept inline so it
            // can close over `obs` / `profile` without shared state games.
            func fire(_ action: TriggerActionConfig) {
                switch action.kind {
                case .recording:
                    if action.mode == .start { obs.startRecording() } else { obs.stopRecording() }
                case .streaming:
                    if action.mode == .start { obs.startStreaming() } else { obs.stopStreaming() }
                case .virtualCam:
                    if action.mode == .start { obs.startVirtualCam() } else { obs.stopVirtualCam() }
                case .replayBuffer:
                    if action.mode == .start { obs.startReplayBuffer() } else { obs.stopReplayBuffer() }
                case .refreshBrowsers, .refreshOBSBrowserSources:
                    // Both action kinds now refresh OBS browser sources only.
                    // The legacy `.refreshBrowsers` used to also reload the
                    // system Chrome/Safari/Arc/Firefox windows via AppleScript,
                    // but that was never the intent — the feature is meant to
                    // reload the browser SOURCES inside OBS scenes, not the
                    // user's system browser apps. Kept as an alias so older
                    // saved configs still work. Bug fix 2026-04-21.
                    ActivityLog.shared.log(.info, "Refreshing OBS browser sources")
                    obs.refreshAllBrowserSources()
                case .refreshMacOSCaptureSource:
                    ActivityLog.shared.log(
                        .info,
                        "Refreshing macOS capture source (\(profile.name))",
                        userVisible: true
                    )
                    obs.reactivateStoppedMacOSScreenCaptures(
                        reason: "trigger action: \(profile.name)"
                    )
                }
            }

            // Classify an action into one of three execution buckets. Ordering
            // matters because if a user puts "Start Recording" as action #1
            // and e.g. a refresh / virtual-cam toggle as action #2, the
            // recording would otherwise capture the wrong initial state.
            // We always fire:
            //   1. stops first  (let any pre-existing recording/stream/replay
            //                    buffer wrap up before we change state),
            //   2. non-recording actions in user order,
            //   3. recording-family STARTS last (recording, streaming, replay
            //      buffer — so the scene is fully settled when capture begins).
            // Within each bucket we preserve the user's relative order, and
            // the stagger index for `delayBetweenActions` is the new flat
            // position (not per-bucket), so the counter is not reset.
            let orderedActions = TriggerActionExecutionPlan.ordered(
                profile.actions
            )

            if betweenDelay == 0 {
                // Back-compat path: preserve the historical behaviour where
                // the OBS start/stop actions fire immediately and refresh
                // actions are deferred by a small fixed delay so they land
                // after any scene switch has settled. Reordering only affects
                // the OBS start/stop actions within this synchronous burst —
                // refresh actions still get their own post-trigger delay.
                for action in orderedActions {
                    switch action.kind {
                    case .recording, .streaming, .virtualCam, .replayBuffer:
                        fire(action)
                    case .refreshBrowsers, .refreshOBSBrowserSources:
                        break
                    case .refreshMacOSCaptureSource:
                        fire(action)
                    }
                }

                // `.refreshBrowsers` is now an alias for `.refreshOBSBrowserSources`
                // (see `fire(_:)` above), so we only need a single deferred
                // refresh here even if a profile has both action kinds — they
                // do the same thing and one OBS refresh call covers both.
                let hasAnyBrowserRefresh = profile.actions.contains {
                    $0.kind == .refreshBrowsers || $0.kind == .refreshOBSBrowserSources
                }

                if hasAnyBrowserRefresh {
                    let item = DispatchWorkItem {
                        ActivityLog.shared.log(.info, "Refreshing OBS browser sources")
                        obs.refreshAllBrowserSources()
                    }
                    self.inFlightActionWorkItems[profileId, default: []].append(item)
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + BrowserRefresher.postTriggerDelay,
                        execute: item
                    )
                }
            } else {
                // Staggered path: first action fires immediately, each
                // subsequent action is offset by `index * delayBetweenActions`.
                // `index` is the position in the reordered flat list, so the
                // stops → middles → recordingStarts ordering is honoured and
                // the stagger counter is never reset per bucket.
                for (index, action) in orderedActions.enumerated() {
                    if index == 0 {
                        fire(action)
                    } else {
                        let item = DispatchWorkItem { fire(action) }
                        self.inFlightActionWorkItems[profileId, default: []].append(item)
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + Double(index) * betweenDelay,
                            execute: item
                        )
                    }
                }
            }
        }

        // Order: profile → scene collection → scene → actions.
        // See the MARK comment above — profile goes first on purpose.
        runProfile {
            runSceneCollection {
                runScene {
                    self.restoreMissingCustomBrowserDocksIfEnabled(for: profile)
                    runConfiguredActions()
                }
            }
        }
    }
}
