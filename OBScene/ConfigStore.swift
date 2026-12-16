import Foundation
import Combine
import UserNotifications

struct ActivityEvent: Identifiable, Equatable {
    enum Kind {
        case displayConnected
        case displayDisconnected
        case usbDeviceConnected
        case usbDeviceDisconnected
        case triggerScheduled
        case triggerFired
        case recordingStarted
        case streamingStarted
        case virtualCamStarted
        case replayBufferStarted
        case fileTransferStarted
        case fileTransferCompleted
        case fileTransferFailed
        case fileDeleted
        case info

        var symbol: String {
            switch self {
            case .displayConnected: return "display.2"
            case .displayDisconnected: return "display.trianglebadge.exclamationmark"
            case .usbDeviceConnected: return "cable.connector"
            case .usbDeviceDisconnected: return "cable.connector.slash"
            case .triggerScheduled: return "clock"
            case .triggerFired: return "bolt.fill"
            case .recordingStarted: return "record.circle"
            case .streamingStarted: return "dot.radiowaves.left.and.right"
            case .virtualCamStarted: return "web.camera"
            case .replayBufferStarted: return "memorychip"
            case .fileTransferStarted: return "arrow.right.doc.on.clipboard"
            case .fileTransferCompleted: return "checkmark.shield.fill"
            case .fileTransferFailed: return "externaldrive.badge.exclamationmark"
            case .fileDeleted: return "trash.slash"
            case .info: return "info.circle"
            }
        }

        /// Default user-visibility for each kind. Hardware-edge events,
        /// trigger lifecycle, and OBS output start events are all "things a
        /// streamer cares about" by default; `.info` is verbose / debug
        /// telemetry that lives in the file log unless the caller explicitly
        /// asks for `userVisible: true`.
        var defaultUserVisible: Bool {
            switch self {
            case .displayConnected, .displayDisconnected,
                 .usbDeviceConnected, .usbDeviceDisconnected,
                 .triggerScheduled, .triggerFired,
                 .recordingStarted, .streamingStarted,
                 .virtualCamStarted, .replayBufferStarted,
                 .fileTransferStarted, .fileTransferCompleted,
                 .fileTransferFailed, .fileDeleted:
                return true
            case .info:
                return false
            }
        }
    }

    let id = UUID()
    let kind: Kind
    let message: String
    let timestamp: Date
    /// Whether this event surfaces in the Settings → Activity tab. The file
    /// log + verbose toggle still see it regardless. False for the noisy
    /// debug checkpoints (terminate-poll, sentinel sweep details, etc.).
    let isUserVisible: Bool

    static func == (lhs: ActivityEvent, rhs: ActivityEvent) -> Bool {
        lhs.id == rhs.id
    }
}

/// In-process activity log used by both the Settings → Activity tab
/// (filtered to user-visible events) and the on-disk debug log
/// (`~/Library/Logs/OBScene/activity.log`, every event).
///
/// The "Activity" tab is a streamer-facing surface — it must stay short and
/// scannable, so most callsites should stick to the default user-visibility
/// of their `Kind`. Use `userVisible: true` to elevate a specific `.info`
/// log to the tab when it conveys a high-level state change a user cares
/// about (e.g. "OBS restart succeeded", "USB device matched profile X").
class ActivityLog: ObservableObject {
    static let shared = ActivityLog()

    /// Every event, including verbose `.info` debug checkpoints. Bounded at
    /// `maxEvents` for memory safety; the file log is unbounded (rotated by
    /// macOS log rotation, same as `script-runs.log`).
    @Published private(set) var events: [ActivityEvent] = []
    /// Subset of `events` where `isUserVisible == true`. Cached so the
    /// SwiftUI list doesn't re-filter on every render.
    @Published private(set) var userVisibleEvents: [ActivityEvent] = []

    private let maxEvents = 200
    private let maxUserVisibleEvents = 20

    /// Path to the verbose activity log file. Lives next to
    /// `script-runs.log` so the existing "Open Logs" button can reach it
    /// (and so users have one consistent location for OBScene's debug
    /// telemetry). Created lazily on first write.
    static var logFileURL: URL {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("OBScene", isDirectory: true)
        return logs.appendingPathComponent("activity.log", isDirectory: false)
    }

    /// Serial queue for log-file appends. Multiple log() callers may fire
    /// from different threads; funnelling writes here keeps the file
    /// readable.
    private let logFileQueue = DispatchQueue(
        label: "com.ethansk.OBScene.ActivityLog.file"
    )

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private init() {}

    /// Append an event to the activity log. `userVisible` defaults to the
    /// kind's `defaultUserVisible`; pass `true` to elevate a `.info`
    /// message to the user-facing Activity tab, or `false` to demote a
    /// hardware-edge event to file-only (rarely needed).
    func log(_ kind: ActivityEvent.Kind,
             _ message: String,
             userVisible: Bool? = nil) {
        let resolvedUserVisible = userVisible ?? kind.defaultUserVisible
        let event = ActivityEvent(
            kind: kind,
            message: message,
            timestamp: Date(),
            isUserVisible: resolvedUserVisible
        )
        appendToFile(event)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.events.insert(event, at: 0)
            if self.events.count > self.maxEvents {
                self.events.removeLast(self.events.count - self.maxEvents)
            }
            if event.isUserVisible {
                self.userVisibleEvents.insert(event, at: 0)
                if self.userVisibleEvents.count > self.maxUserVisibleEvents {
                    self.userVisibleEvents.removeLast(
                        self.userVisibleEvents.count - self.maxUserVisibleEvents
                    )
                }
            }
        }
    }

    /// Best-effort append to the on-disk activity log. Errors are swallowed
    /// — this is debug telemetry, not a correctness path; failing to write
    /// must never block the UI thread or the trigger pipeline. Hops to a
    /// serial background queue so the main thread isn't stalled by disk
    /// I/O on burst events.
    private func appendToFile(_ event: ActivityEvent) {
        let ts = Self.isoFormatter.string(from: event.timestamp)
        let visibility = event.isUserVisible ? "user" : "debug"
        let line = "[\(ts)] [\(visibility)] [\(event.kind)] \(event.message)\n"
        let url = Self.logFileURL
        logFileQueue.async {
            // Make sure the directory and file exist before opening for
            // append. Mirrors ScriptRunner.ensureLogFileExists() but kept
            // private here so ActivityLog has no dependency on
            // ScriptRunner's internals.
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                _ = try? data.write(to: url, options: .atomic)
            }
        }
    }
}

// MARK: - Last triggered profile (for "Simulate Last Trigger")

/// Snapshot of the most-recently-fired trigger, persisted in UserDefaults so
/// the menu-bar "Simulate Last Trigger" button survives app restarts.
///
/// Stores the *profile id* + a few presentation hints (the profile name as it
/// was at trigger time, the trigger event type, and timestamp). The simulated
/// re-run looks the profile up by id at click time, so an edit/delete after
/// the auto-trigger fires is handled gracefully (button disables itself when
/// the profile no longer exists).
struct LastTriggerRecord: Codable, Equatable {
    /// The kind of hardware edge that originally fired the trigger. Surfaced
    /// to the user as a one-line subtext on the menu row.
    enum EventType: String, Codable {
        case displayPlugIn = "display_plug_in"
        case displayPlugOut = "display_plug_out"
        case usbPlugIn = "usb_plug_in"
        case usbPlugOut = "usb_plug_out"
        case wake = "wake"

        var label: String {
            switch self {
            case .displayPlugIn: return "display plug-in"
            case .displayPlugOut: return "display plug-out"
            case .usbPlugIn: return "USB plug-in"
            case .usbPlugOut: return "USB plug-out"
            case .wake: return "wake / lid open"
            }
        }
    }

    let profileId: UUID
    let profileName: String
    let firedAt: Date
    let eventType: EventType
}

/// Singleton that records and persists the most-recently-fired trigger so the
/// menu-bar "Simulate Last Trigger" item can re-run it. Backed by
/// `UserDefaults.standard` so the value survives an app restart.
class LastTriggerStore: ObservableObject {
    static let shared = LastTriggerStore()

    private static let userDefaultsKey = "OBScene.lastTriggerRecord.v1"

    @Published private(set) var record: LastTriggerRecord?

    private init() {
        record = Self.loadFromDefaults()
    }

    /// Update the persisted record. Called from the trigger pipeline whenever
    /// a real (non-simulated) trigger fires.
    func record(profile: TriggerProfile, eventType: LastTriggerRecord.EventType) {
        let r = LastTriggerRecord(
            profileId: profile.id,
            profileName: profile.name,
            firedAt: Date(),
            eventType: eventType
        )
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.record = r
            Self.saveToDefaults(r)
        }
    }

    /// Resolve the persisted record's profile id to a live profile in the
    /// current config. Returns nil if the user deleted or renamed the
    /// profile; the menu row should show "Simulate Last Trigger (unavailable)"
    /// in that case.
    func currentProfile() -> TriggerProfile? {
        guard let r = record else { return nil }
        return ConfigStore.shared.config.profiles.first(where: { $0.id == r.profileId })
    }

    private static func loadFromDefaults() -> LastTriggerRecord? {
        guard let data = UserDefaults.standard.data(forKey: userDefaultsKey) else {
            return nil
        }
        return try? JSONDecoder().decode(LastTriggerRecord.self, from: data)
    }

    private static func saveToDefaults(_ r: LastTriggerRecord) {
        guard let data = try? JSONEncoder().encode(r) else { return }
        UserDefaults.standard.set(data, forKey: userDefaultsKey)
    }
}

enum UserNotifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error = error {
                print("[OBScene] Notification permission error: \(error)")
            } else {
                print("[OBScene] Notification permission granted: \(granted)")
            }
        }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("[OBScene] Failed to post notification: \(error)")
            }
        }
    }
}

// MARK: - Trigger Action

/// The set of things OBScene can do when a trigger event fires. Some of these
/// have a meaningful start/stop distinction (recording, streaming, virtual
/// camera, replay buffer); others are one-shots (refreshing browsers).
enum TriggerActionKind: String, Codable, CaseIterable, Hashable {
    case recording = "recording"
    case streaming = "streaming"
    case virtualCam = "virtual_cam"
    case replayBuffer = "replay_buffer"
    case refreshBrowsers = "refresh_browsers"
    case refreshOBSBrowserSources = "refresh_obs_browser_sources"
    case refreshMacOSCaptureSource = "refresh_macos_capture_source"

    /// Human-readable label for Settings UI.
    var label: String {
        switch self {
        case .recording: return "Recording"
        case .streaming: return "Streaming"
        case .virtualCam: return "Virtual Camera"
        case .replayBuffer: return "Replay Buffer"
        case .refreshBrowsers: return "Refresh all browsers"
        case .refreshOBSBrowserSources: return "Refresh OBS browser sources"
        case .refreshMacOSCaptureSource: return "Refresh macOS capture source"
        }
    }

    /// SF Symbol for Settings UI.
    var symbol: String {
        switch self {
        case .recording: return "record.circle"
        case .streaming: return "dot.radiowaves.left.and.right"
        case .virtualCam: return "web.camera"
        case .replayBuffer: return "memorychip"
        case .refreshBrowsers: return "arrow.clockwise"
        case .refreshOBSBrowserSources: return "arrow.clockwise.circle"
        case .refreshMacOSCaptureSource: return "display.trianglebadge.exclamationmark"
        }
    }

    /// Whether this action has a separate "stop" counterpart. Refresh actions
    /// are one-shots — start-mode is the only valid mode for them.
    var supportsStop: Bool {
        switch self {
        case .recording, .streaming, .virtualCam, .replayBuffer: return true
        case .refreshBrowsers, .refreshOBSBrowserSources,
             .refreshMacOSCaptureSource:
            return false
        }
    }

    /// Stable display order for the action rows.
    static let displayOrder: [TriggerActionKind] = [
        .recording, .streaming, .virtualCam, .replayBuffer,
        .refreshBrowsers, .refreshOBSBrowserSources,
        .refreshMacOSCaptureSource
    ]
}

/// Direction of a trigger action: either kicking something off or tearing it
/// down. Refresh-type actions always use `.start` as a no-op "fire the action"
/// marker; their UI hides the mode picker.
enum TriggerActionMode: String, Codable, CaseIterable, Hashable {
    case start = "start"
    case stop = "stop"

    var label: String {
        switch self {
        case .start: return "Start"
        case .stop: return "Stop"
        }
    }
}

/// A concrete action configuration within a profile's action set. The
/// `(kind, mode)` pair uniquely identifies the behaviour: e.g. "start
/// recording" vs "stop recording". The UI lists all action kinds and lets
/// the user toggle each on/off and choose a mode (where applicable).
struct TriggerActionConfig: Codable, Equatable, Hashable, Identifiable {
    var id: UUID = UUID()
    var kind: TriggerActionKind
    var mode: TriggerActionMode

    init(id: UUID = UUID(), kind: TriggerActionKind, mode: TriggerActionMode) {
        self.id = id
        self.kind = kind
        // Refresh actions always force start mode.
        self.mode = kind.supportsStop ? mode : .start
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try container.decode(TriggerActionKind.self, forKey: .kind)
        let decodedMode = try container.decodeIfPresent(TriggerActionMode.self, forKey: .mode) ?? .start
        mode = kind.supportsStop ? decodedMode : .start
    }
}

/// Execution phases shared by the trigger runner and its regression tests.
/// Stops settle first, one-shot/toggle actions prepare the scene next, and
/// recording-family starts happen last so they capture the prepared state.
enum TriggerActionExecutionPhase: Equatable {
    case stop
    case middle
    case recordingStart
}

extension TriggerActionConfig {
    var executionPhase: TriggerActionExecutionPhase {
        switch kind {
        case .recording, .streaming, .replayBuffer:
            return mode == .start ? .recordingStart : .stop
        case .virtualCam:
            return mode == .start ? .middle : .stop
        case .refreshBrowsers, .refreshOBSBrowserSources,
             .refreshMacOSCaptureSource:
            return .middle
        }
    }
}

enum TriggerActionExecutionPlan {
    static func ordered(
        _ actions: [TriggerActionConfig]
    ) -> [TriggerActionConfig] {
        let stops = actions.filter { $0.executionPhase == .stop }
        let middles = actions.filter { $0.executionPhase == .middle }
        let recordingStarts = actions.filter {
            $0.executionPhase == .recordingStart
        }
        return stops + middles + recordingStarts
    }
}

// MARK: - Profile Trigger Mode

/// Whether a profile fires on the plug-in edge (display count goes up past
/// threshold / matching USB device appears) or the plug-out edge (display
/// count drops below threshold / matching USB device disappears). Each
/// profile is one-or-the-other; to react to both edges, create two profiles.
enum ProfileTriggerMode: String, Codable, CaseIterable, Hashable {
    case plugIn = "plug_in"
    case plugOut = "plug_out"

    var label: String {
        switch self {
        case .plugIn:  return "Plug in mode"
        case .plugOut: return "Plug out mode"
        }
    }

    var shortLabel: String {
        switch self {
        case .plugIn:  return "plug in"
        case .plugOut: return "plug out"
        }
    }

    var symbol: String {
        switch self {
        case .plugIn:  return "arrow.down.to.line"
        case .plugOut: return "arrow.up.from.line"
        }
    }
}

// MARK: - Trigger Profile

/// A single trigger profile. Each profile has its own trigger type (display,
/// USB device, or wake/lid-open), OBS configuration (scene collection,
/// profile, scene), and trigger actions. Hardware profiles also have a mode
/// (plug-in / plug-out); wake profiles fire once per system wake. Multiple
/// profiles can be active simultaneously.
struct TriggerProfile: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var name: String = "New Profile"
    var isEnabled: Bool = true

    /// The type of trigger for this profile.
    enum TriggerType: String, Codable, CaseIterable {
        case display = "display"
        case usbDevice = "usb_device"
        case wake = "wake"

        var label: String {
            switch self {
            case .display: return "External Display"
            case .usbDevice: return "USB Device"
            case .wake: return "Wake / Lid Open"
            }
        }

        var symbol: String {
            switch self {
            case .display: return "display.2"
            case .usbDevice: return "cable.connector"
            case .wake: return "sunrise"
            }
        }
    }

    var triggerType: TriggerType = .display

    /// Short description of the event that fires this profile. Wake profiles
    /// have no plug-in / plug-out edge, but retain the persisted `mode` field
    /// so changing an existing profile's trigger type is lossless.
    var triggerEventShortLabel: String {
        triggerType == .wake ? "wake" : mode.shortLabel
    }

    /// Whether the firing should be surfaced through the plug-out notification
    /// path. Wake deliberately ignores a retained legacy mode value.
    var usesPlugOutSemantics: Bool {
        triggerType != .wake && mode == .plugOut
    }

    /// Whether this profile fires on plug-in or plug-out. Defaults to plug-in
    /// for newly-created profiles.
    var mode: ProfileTriggerMode = .plugIn
    var runAtLogin: Bool = false

    var hasUSBDeviceName: Bool {
        !usbDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func matchesUSBDevice(names: [String]) -> Bool {
        hasUSBDeviceName && names.contains { $0.localizedCaseInsensitiveContains(usbDeviceName) }
    }

    func matchesConnection(_ connected: Bool) -> Bool {
        switch mode {
        case .plugIn: return connected
        case .plugOut: return !connected
        }
    }

    // "Dock and undock" can use a display threshold, a USB adapter, or both.
    // A failed hardware query can't establish that a device is unplugged. — GPT-6.3 Astra
    func matchesLogin(externalDisplays: Int?, usbNames: [String]?) -> Bool {
        guard isEnabled, runAtLogin else { return false }
        switch triggerType {
        case .display:
            guard let externalDisplays else { return false }
            return matchesConnection(externalDisplays >= requiredExternalDisplays)
        case .usbDevice:
            guard let usbNames, hasUSBDeviceName else { return false }
            return matchesConnection(matchesUSBDevice(names: usbNames))
        case .wake:
            return false
        }
    }

    // Display trigger settings
    var requiredExternalDisplays: Int = 1

    // USB trigger settings
    var usbDeviceName: String = ""

    // OBS configuration
    var selectedSceneCollection: String = ""
    var selectedProfile: String = ""
    var selectedScene: String = ""

    /// Actions that fire when this profile's trigger edge is crossed. Each
    /// entry pairs an action kind with a mode (start or stop). Users can
    /// freely combine e.g. "start recording" and "stop streaming" in a single
    /// plug-in profile.
    var actions: [TriggerActionConfig] = []

    // MARK: Legacy fields (kept for migration only)
    //
    // Pre-mode schema stored per-action booleans on the profile directly, and
    // an intermediate dev build briefly split them into `onConnect` /
    // `onDisconnect` arrays. Both of those shapes are decoded into the new
    // `actions` list (plus a derived sibling profile where appropriate) by
    // `AppConfig.expandLegacyProfilesIfNeeded()`.
    var legacyOnConnect: [TriggerActionConfig] = []
    var legacyOnDisconnect: [TriggerActionConfig] = []
    var startRecording: Bool = false
    var startStreaming: Bool = false
    var startVirtualCam: Bool = false
    var startReplayBuffer: Bool = false
    var stopRecordingOnUnplug: Bool = false
    var stopStreamingOnUnplug: Bool = false
    var stopVirtualCamOnUnplug: Bool = false
    var stopReplayBufferOnUnplug: Bool = false
    var refreshBrowsersOnTrigger: Bool = true
    var refreshOBSBrowserSourcesOnTrigger: Bool = false
    /// Marker: true once the AppConfig-level expansion has rewritten this
    /// profile into the new single-list shape. Prevents us from re-migrating
    /// a profile that the user has since intentionally emptied.
    var migratedToModeSchema: Bool = false

    // Trigger delay
    var triggerDelay: Int = 5

    /// Delay (seconds) between successive actions when the profile fires. The
    /// first action fires immediately; each subsequent action is offset by
    /// `index * delayBetweenActions`. New profiles default to 2 seconds so
    /// several OBS actions are not fired in one burst. The custom decoder
    /// keeps profiles saved by older releases at their historical 0-second
    /// value when this key is absent.
    var delayBetweenActions: Double = 2.0

    /// Optional shell command to run when this profile activates. It uses the
    /// user's login shell (`$SHELL -l -c <cmd>`, falling back to
    /// `/bin/bash -l -c`) and appends stdout/stderr to
    /// `~/Library/Logs/OBScene/script-runs.log`. Profiles without an OBS restart
    /// launch it detached; restart-ordered profiles wait up to 60 seconds before
    /// their next phase. Defaults to empty, which means no script is run. (Codex task: 019ff120-ea11-71a3-8b65-c55b45cac2fe)
    ///
    /// Security note: this runs arbitrary shell. Only configure scripts you
    /// trust — this is an intentional power-user hook, not a sandboxed API.
    var runScript: String = ""

    /// When true, OBScene will gracefully quit OBS, wait for it to relaunch,
    /// run `runScript`, wait for the script, and only then run later profile
    /// actions. This is a workaround for the Custom
    /// Browser Dock refresh limitation: there is no programmatic refresh API
    /// for docks, so a full app restart is the only reliable way to make the
    /// dock pick up an updated URL / cookie / channel.
    ///
    /// If OBS is recording or streaming, OBScene first requests a graceful
    /// output stop and aborts the restart if that stop cannot be verified. A
    /// configured start action can restore the required output after relaunch.
    ///
    /// Defaults to false so existing profiles keep their behaviour after an
    /// upgrade.
    var restartOBSBeforeRun: Bool = false

    /// When true (and `restartOBSBeforeRun` is also true), the profile's
    /// `runScript` is fired BEFORE the OBS restart instead of after. Useful
    /// when the script needs to run while OBS is still alive (e.g. talking to
    /// OBS over the WebSocket itself, capturing OBS state, or prepping
    /// something the restart will later consume).
    ///
    /// Timing semantics: the script is launched via
    /// `ScriptRunner.runAndWait` and OBScene WAITS for the underlying Process
    /// to exit before issuing the OBS terminate event. There's a 60s safety
    /// cap — if the script hangs past that we log a warning, leave the child
    /// running detached (orphaned to launchd, same fire-and-forget contract
    /// as the legacy path) and proceed with the restart anyway.
    ///
    /// No effect when `restartOBSBeforeRun` is false (the script always runs
    /// before the OBS pipeline in that case anyway — there's no restart to
    /// reorder against).
    ///
    /// Defaults to false to preserve the existing "restart then script"
    /// ordering for upgraded profiles.
    var runScriptBeforeRestart: Bool = false

    init() {}

    // Coding keys — we persist the legacy per-action flags under their
    // original JSON names for round-trip compatibility, and map the
    // intermediate `onConnect` / `onDisconnect` JSON keys onto our
    // `legacy*` properties so an existing dev build's data round-trips too.
    enum CodingKeys: String, CodingKey {
        case id, name, isEnabled, triggerType, mode, runAtLogin
        case requiredExternalDisplays, usbDeviceName
        case selectedSceneCollection, selectedProfile, selectedScene
        case actions
        case legacyOnConnect = "onConnect"
        case legacyOnDisconnect = "onDisconnect"
        case startRecording, startStreaming, startVirtualCam, startReplayBuffer
        case stopRecordingOnUnplug, stopStreamingOnUnplug
        case stopVirtualCamOnUnplug, stopReplayBufferOnUnplug
        case refreshBrowsersOnTrigger, refreshOBSBrowserSourcesOnTrigger
        case migratedToModeSchema
        case triggerDelay
        case delayBetweenActions
        case runScript
        case restartOBSBeforeRun
        case runScriptBeforeRestart
    }

    // Custom decoder for forward compatibility — new fields fall back to
    // defaults and legacy fields round-trip until the AppConfig-level
    // expansion rewrites them.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? name
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? isEnabled
        runAtLogin = try container.decodeIfPresent(Bool.self, forKey: .runAtLogin) ?? runAtLogin
        triggerType = try container.decodeIfPresent(TriggerType.self, forKey: .triggerType) ?? triggerType
        mode = try container.decodeIfPresent(ProfileTriggerMode.self, forKey: .mode) ?? mode
        requiredExternalDisplays = try container.decodeIfPresent(Int.self, forKey: .requiredExternalDisplays) ?? requiredExternalDisplays
        usbDeviceName = try container.decodeIfPresent(String.self, forKey: .usbDeviceName) ?? usbDeviceName
        selectedSceneCollection = try container.decodeIfPresent(String.self, forKey: .selectedSceneCollection) ?? selectedSceneCollection
        selectedProfile = try container.decodeIfPresent(String.self, forKey: .selectedProfile) ?? selectedProfile
        selectedScene = try container.decodeIfPresent(String.self, forKey: .selectedScene) ?? selectedScene
        actions = try container.decodeIfPresent([TriggerActionConfig].self, forKey: .actions) ?? actions
        legacyOnConnect = try container.decodeIfPresent([TriggerActionConfig].self, forKey: .legacyOnConnect) ?? legacyOnConnect
        legacyOnDisconnect = try container.decodeIfPresent([TriggerActionConfig].self, forKey: .legacyOnDisconnect) ?? legacyOnDisconnect
        startRecording = try container.decodeIfPresent(Bool.self, forKey: .startRecording) ?? startRecording
        startStreaming = try container.decodeIfPresent(Bool.self, forKey: .startStreaming) ?? startStreaming
        startVirtualCam = try container.decodeIfPresent(Bool.self, forKey: .startVirtualCam) ?? startVirtualCam
        startReplayBuffer = try container.decodeIfPresent(Bool.self, forKey: .startReplayBuffer) ?? startReplayBuffer
        stopRecordingOnUnplug = try container.decodeIfPresent(Bool.self, forKey: .stopRecordingOnUnplug) ?? stopRecordingOnUnplug
        stopStreamingOnUnplug = try container.decodeIfPresent(Bool.self, forKey: .stopStreamingOnUnplug) ?? stopStreamingOnUnplug
        stopVirtualCamOnUnplug = try container.decodeIfPresent(Bool.self, forKey: .stopVirtualCamOnUnplug) ?? stopVirtualCamOnUnplug
        stopReplayBufferOnUnplug = try container.decodeIfPresent(Bool.self, forKey: .stopReplayBufferOnUnplug) ?? stopReplayBufferOnUnplug
        refreshBrowsersOnTrigger = try container.decodeIfPresent(Bool.self, forKey: .refreshBrowsersOnTrigger) ?? refreshBrowsersOnTrigger
        refreshOBSBrowserSourcesOnTrigger = try container.decodeIfPresent(Bool.self, forKey: .refreshOBSBrowserSourcesOnTrigger) ?? refreshOBSBrowserSourcesOnTrigger
        migratedToModeSchema = try container.decodeIfPresent(Bool.self, forKey: .migratedToModeSchema) ?? migratedToModeSchema
        triggerDelay = try container.decodeIfPresent(Int.self, forKey: .triggerDelay) ?? triggerDelay
        // `delayBetweenActions` did not exist in early saved profiles. Keep
        // those profiles at the historical all-at-once value while allowing
        // genuinely new TriggerProfile() values to use the 2-second default.
        delayBetweenActions = try container.decodeIfPresent(Double.self, forKey: .delayBetweenActions) ?? 0.0
        runScript = try container.decodeIfPresent(String.self, forKey: .runScript) ?? runScript
        restartOBSBeforeRun = try container.decodeIfPresent(Bool.self, forKey: .restartOBSBeforeRun) ?? restartOBSBeforeRun
        runScriptBeforeRestart = try container.decodeIfPresent(Bool.self, forKey: .runScriptBeforeRestart) ?? runScriptBeforeRestart
    }

    /// Convenience: returns the config for a given action kind in this
    /// profile's action list, if present.
    func action(for kind: TriggerActionKind) -> TriggerActionConfig? {
        return actions.first { $0.kind == kind }
    }

    /// True if the profile has any configured action.
    var hasAnyAction: Bool {
        return !actions.isEmpty
    }
}

/// Pure profile-tab ordering used by the SwiftUI drag/drop delegate. Keeping
/// the mutation independent of the view lets us prove ordering semantics and
/// makes persistence automatic through ConfigStore's normal config save.
enum ProfileOrdering {
    static func moving(
        _ profiles: [TriggerProfile],
        draggedID: UUID,
        over targetID: UUID
    ) -> [TriggerProfile] {
        guard draggedID != targetID,
              let sourceIndex = profiles.firstIndex(where: { $0.id == draggedID }),
              let targetIndex = profiles.firstIndex(where: { $0.id == targetID }) else {
            return profiles
        }

        var reordered = profiles
        let draggedProfile = reordered.remove(at: sourceIndex)
        reordered.insert(
            draggedProfile,
            at: min(targetIndex, reordered.count)
        )
        return reordered
    }
}

/// Pure selection policy for the system-wake event. Keeping this separate
/// from AppKit's notification callback makes it possible to prove that only
/// enabled wake profiles fire, while display and USB profiles remain owned by
/// their existing hardware-edge monitors.
enum WakeTriggerPolicy {
    static func profilesToFire(
        from profiles: [TriggerProfile]
    ) -> [TriggerProfile] {
        profiles.filter { $0.isEnabled && $0.triggerType == .wake }
    }
}

// MARK: - App Config

struct AppConfig: Codable, Equatable {
    var obsHost: String = "localhost"
    var obsPort: Int = 4455
    var obsPassword: String = ""
    var hasBeenConfigured: Bool = false
    var autoLaunchOBS: Bool = true
    var obsLaunchTimeoutSeconds: Int = 30

    /// Reactivate stopped macOS Screen Capture streams after external displays
    /// connect, after system wake/lid-open, and when OBS starts recording.
    /// Also reconcile interrupted OBS profile/scene selections after wake.
    ///
    /// Defaults to false so upgrades and fresh installs never opt into capture
    /// automation implicitly. It is explicitly surfaced in Settings → Wake &
    /// Display Recovery and can be changed without relaunching OBScene. Capture
    /// recovery only presses OBS's native `reactivate_capture` property button;
    /// it never mutates source settings to force a rebuild.
    var automaticallyRecoverOBSAfterWakeAndDisplayChanges: Bool = false

    /// Restore the explicitly supported "set channels" and "chat" Custom
    /// Browser Docks after an OBS profile/scene switch settles.
    ///
    /// This is visibility repair only; it never reloads dock page content.
    /// Keep the default off because existing installs previously asked to
    /// disable this Accessibility automation. It is a visible opt-in under
    /// Settings → Wake & Display Recovery.
    var restoreMissingCustomBrowserDocksAfterProfileChanges: Bool = false

    /// Independent automatic recording-transfer setups. Keeping these at the
    /// app level (rather than inside OBS trigger profiles) lets a transfer run
    /// whenever its physical destination volume appears, even if OBS is not
    /// connected or the recording was produced by another application.
    var fileTransferRules: [FileTransferRule] = []

    /// Ordered list of trigger profiles. Each profile has its own trigger type,
    /// mode (plug-in / plug-out), OBS configuration, and actions. Multiple
    /// can be active simultaneously.
    var profiles: [TriggerProfile] = []

    /// Index of the currently selected profile tab in the Settings UI.
    /// Not used for trigger logic — purely a UI hint so the selected tab
    /// persists across settings window open/close.
    var selectedProfileIndex: Int = 0

    // Legacy fields kept for migration from pre-profiles config.
    // After migration these are ignored; the canonical data lives in `profiles`.
    var selectedSceneCollection: String = ""
    var selectedProfile: String = ""
    var selectedScene: String = ""
    var startRecording: Bool = false
    var startStreaming: Bool = false
    var startVirtualCam: Bool = false
    var startReplayBuffer: Bool = false
    var stopRecordingOnUnplug: Bool = false
    var stopStreamingOnUnplug: Bool = false
    var stopVirtualCamOnUnplug: Bool = false
    var stopReplayBufferOnUnplug: Bool = false
    var triggerDelay: Int = 5
    var requiredExternalDisplays: Int = 1
    var refreshBrowsersOnTrigger: Bool = true
    var refreshOBSBrowserSourcesOnTrigger: Bool = false

    /// Restore the macOS Space (Mission Control workspace) the OBS window was
    /// on before a "Restart OBS before running" cycle. Captured pre-terminate,
    /// reapplied post-relaunch via the SkyLight private SPI. Disabled
    /// gracefully if the SPI is unavailable on the user's macOS — see
    /// `SpaceManager` for the runtime guard.
    ///
    /// Defaults to true: most users have a deliberate Space layout for OBS
    /// (e.g. its own dedicated Space) and the bug this fixes (OBS reopening
    /// on whatever Space is current at restart time) is annoying enough that
    /// the safer default is "do the right thing automatically". A power
    /// user who wants the legacy behaviour can flip this off in Settings.
    var restoreSpaceOnRestart: Bool = true

    /// Controls the menu-bar "Simulate Trigger" submenu (the one-click
    /// "simulate ANY of my triggers" feature added 2026-07-11). When true
    /// (the default) the submenu appears directly under "Simulate Last
    /// Trigger" and lists every configured profile so any of them can be
    /// fired on demand. When false the submenu is hidden entirely; "Simulate
    /// Last Trigger" is unaffected and always stays in the menu. Defaults to
    /// ON so the feature is discoverable out of the box; a user who finds the
    /// extra submenu cluttered can switch it off in Settings → General.
    var showSimulateAnyTriggerMenu: Bool = true

    init() {}

    // Custom decoder so that adding new fields to `AppConfig` doesn't wipe out
    // an existing user's saved configuration. Any key missing from the stored
    // JSON falls back to the property's default value above.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        obsHost = try container.decodeIfPresent(String.self, forKey: .obsHost) ?? obsHost
        obsPort = try container.decodeIfPresent(Int.self, forKey: .obsPort) ?? obsPort
        obsPassword = try container.decodeIfPresent(String.self, forKey: .obsPassword) ?? obsPassword
        hasBeenConfigured = try container.decodeIfPresent(Bool.self, forKey: .hasBeenConfigured) ?? hasBeenConfigured
        autoLaunchOBS = try container.decodeIfPresent(Bool.self, forKey: .autoLaunchOBS) ?? autoLaunchOBS
        obsLaunchTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .obsLaunchTimeoutSeconds) ?? obsLaunchTimeoutSeconds
        automaticallyRecoverOBSAfterWakeAndDisplayChanges = try container.decodeIfPresent(
            Bool.self,
            forKey: .automaticallyRecoverOBSAfterWakeAndDisplayChanges
        ) ?? automaticallyRecoverOBSAfterWakeAndDisplayChanges
        restoreMissingCustomBrowserDocksAfterProfileChanges = try container.decodeIfPresent(
            Bool.self,
            forKey: .restoreMissingCustomBrowserDocksAfterProfileChanges
        ) ?? restoreMissingCustomBrowserDocksAfterProfileChanges
        fileTransferRules = try container.decodeIfPresent([FileTransferRule].self, forKey: .fileTransferRules) ?? fileTransferRules
        profiles = try container.decodeIfPresent([TriggerProfile].self, forKey: .profiles) ?? profiles
        selectedProfileIndex = try container.decodeIfPresent(Int.self, forKey: .selectedProfileIndex) ?? selectedProfileIndex

        // Legacy fields (for migration)
        selectedSceneCollection = try container.decodeIfPresent(String.self, forKey: .selectedSceneCollection) ?? selectedSceneCollection
        selectedProfile = try container.decodeIfPresent(String.self, forKey: .selectedProfile) ?? selectedProfile
        selectedScene = try container.decodeIfPresent(String.self, forKey: .selectedScene) ?? selectedScene
        startRecording = try container.decodeIfPresent(Bool.self, forKey: .startRecording) ?? startRecording
        startStreaming = try container.decodeIfPresent(Bool.self, forKey: .startStreaming) ?? startStreaming
        startVirtualCam = try container.decodeIfPresent(Bool.self, forKey: .startVirtualCam) ?? startVirtualCam
        startReplayBuffer = try container.decodeIfPresent(Bool.self, forKey: .startReplayBuffer) ?? startReplayBuffer
        stopRecordingOnUnplug = try container.decodeIfPresent(Bool.self, forKey: .stopRecordingOnUnplug) ?? stopRecordingOnUnplug
        stopStreamingOnUnplug = try container.decodeIfPresent(Bool.self, forKey: .stopStreamingOnUnplug) ?? stopStreamingOnUnplug
        stopVirtualCamOnUnplug = try container.decodeIfPresent(Bool.self, forKey: .stopVirtualCamOnUnplug) ?? stopVirtualCamOnUnplug
        stopReplayBufferOnUnplug = try container.decodeIfPresent(Bool.self, forKey: .stopReplayBufferOnUnplug) ?? stopReplayBufferOnUnplug
        triggerDelay = try container.decodeIfPresent(Int.self, forKey: .triggerDelay) ?? triggerDelay
        requiredExternalDisplays = try container.decodeIfPresent(Int.self, forKey: .requiredExternalDisplays) ?? requiredExternalDisplays
        refreshBrowsersOnTrigger = try container.decodeIfPresent(Bool.self, forKey: .refreshBrowsersOnTrigger) ?? refreshBrowsersOnTrigger
        refreshOBSBrowserSourcesOnTrigger = try container.decodeIfPresent(Bool.self, forKey: .refreshOBSBrowserSourcesOnTrigger) ?? refreshOBSBrowserSourcesOnTrigger
        restoreSpaceOnRestart = try container.decodeIfPresent(Bool.self, forKey: .restoreSpaceOnRestart) ?? restoreSpaceOnRestart
        // Missing key (older saved configs) falls back to the property default
        // (true) — so the simulate-any-trigger menu is ON for existing users
        // after they update, matching the "default = ON" spec.
        showSimulateAnyTriggerMenu = try container.decodeIfPresent(Bool.self, forKey: .showSimulateAnyTriggerMenu) ?? showSimulateAnyTriggerMenu
    }

    /// Migrate legacy single-config settings into the profiles array. Called
    /// once on load when `profiles` is empty but legacy fields have data. After
    /// migration the legacy fields remain in the JSON but are ignored — the
    /// canonical source of truth is `profiles`.
    mutating func migrateToProfilesIfNeeded() {
        guard profiles.isEmpty else { return }
        // Only migrate if the user had actually configured something.
        guard hasBeenConfigured else {
            // Fresh install — seed a default "Displays" plug-in profile with
            // the historical default of "Refresh all browsers" enabled.
            var defaultProfile = TriggerProfile()
            defaultProfile.name = "Displays"
            defaultProfile.triggerType = .display
            defaultProfile.mode = .plugIn
            defaultProfile.actions = [
                TriggerActionConfig(kind: .refreshBrowsers, mode: .start)
            ]
            defaultProfile.migratedToModeSchema = true
            profiles = [defaultProfile]
            return
        }
        var profile = TriggerProfile()
        // This profile represents a pre-delay installation, so preserve the
        // old simultaneous-action behavior during the one-time migration.
        profile.delayBetweenActions = 0
        profile.name = "Displays"
        profile.triggerType = .display
        profile.requiredExternalDisplays = requiredExternalDisplays
        profile.selectedSceneCollection = selectedSceneCollection
        profile.selectedProfile = selectedProfile
        profile.selectedScene = selectedScene
        profile.startRecording = startRecording
        profile.startStreaming = startStreaming
        profile.startVirtualCam = startVirtualCam
        profile.startReplayBuffer = startReplayBuffer
        profile.stopRecordingOnUnplug = stopRecordingOnUnplug
        profile.stopStreamingOnUnplug = stopStreamingOnUnplug
        profile.stopVirtualCamOnUnplug = stopVirtualCamOnUnplug
        profile.stopReplayBufferOnUnplug = stopReplayBufferOnUnplug
        profile.refreshBrowsersOnTrigger = refreshBrowsersOnTrigger
        profile.refreshOBSBrowserSourcesOnTrigger = refreshOBSBrowserSourcesOnTrigger
        profile.triggerDelay = triggerDelay
        profiles = [profile]
    }

    /// Expand any profiles that are still in a legacy shape into the new
    /// mode-based single-list schema. If a legacy profile has both "start"
    /// actions and "stop-on-unplug" actions, it gets cloned into two profiles:
    /// one plug-in (with the start actions) and one plug-out (with the stop
    /// actions). Must be called AFTER `migrateToProfilesIfNeeded()`.
    ///
    /// Migration rules (mirroring the spec):
    /// - An old profile with only start actions (no stop-on-unplug) →
    ///   1 new profile: `{ mode: .plugIn, actions: original start actions }`.
    /// - An old profile with stop-on-unplug flags set → 2 new profiles:
    ///     - `{ mode: .plugIn,  actions: original start actions, name suffix "(plug in)" }`
    ///     - `{ mode: .plugOut, actions: the stop actions,       name suffix "(plug out)" }`
    /// - Enabled-state rule: the plug-in clone inherits the original's
    ///   `isEnabled`. The plug-out clone is enabled iff the original was
    ///   enabled AND at least one stop-on-unplug flag was set.
    mutating func expandLegacyProfilesIfNeeded() {
        var expanded: [TriggerProfile] = []
        expanded.reserveCapacity(profiles.count)

        for profile in profiles {
            if profile.migratedToModeSchema {
                expanded.append(profile)
                continue
            }

            // If the profile already has a non-empty `actions` list but the
            // migration flag wasn't set, assume it's in the new shape and
            // just stamp the flag. No sibling synthesis.
            if !profile.actions.isEmpty {
                var stamped = profile
                stamped.migratedToModeSchema = true
                expanded.append(stamped)
                continue
            }

            // Gather the split — either from the intermediate onConnect/
            // onDisconnect arrays, or from the oldest per-action bool flags.
            let plugInActions: [TriggerActionConfig]
            let plugOutActions: [TriggerActionConfig]

            if !profile.legacyOnConnect.isEmpty || !profile.legacyOnDisconnect.isEmpty {
                plugInActions = profile.legacyOnConnect
                plugOutActions = profile.legacyOnDisconnect
            } else {
                var start: [TriggerActionConfig] = []
                if profile.startRecording    { start.append(.init(kind: .recording,    mode: .start)) }
                if profile.startStreaming    { start.append(.init(kind: .streaming,    mode: .start)) }
                if profile.startVirtualCam   { start.append(.init(kind: .virtualCam,   mode: .start)) }
                if profile.startReplayBuffer { start.append(.init(kind: .replayBuffer, mode: .start)) }
                if profile.refreshBrowsersOnTrigger {
                    start.append(.init(kind: .refreshBrowsers, mode: .start))
                }
                if profile.refreshOBSBrowserSourcesOnTrigger {
                    start.append(.init(kind: .refreshOBSBrowserSources, mode: .start))
                }

                var stop: [TriggerActionConfig] = []
                if profile.stopRecordingOnUnplug    { stop.append(.init(kind: .recording,    mode: .stop)) }
                if profile.stopStreamingOnUnplug    { stop.append(.init(kind: .streaming,    mode: .stop)) }
                if profile.stopVirtualCamOnUnplug   { stop.append(.init(kind: .virtualCam,   mode: .stop)) }
                if profile.stopReplayBufferOnUnplug { stop.append(.init(kind: .replayBuffer, mode: .stop)) }

                plugInActions = start
                plugOutActions = stop
            }

            let hasPlugOut = !plugOutActions.isEmpty
            let baseName = profile.name

            // Plug-in clone — always produced so the user still has an
            // editable profile after migration even if everything was empty.
            var plugIn = profile
            plugIn.id = UUID()
            plugIn.mode = .plugIn
            plugIn.actions = plugInActions
            plugIn.name = hasPlugOut ? "\(baseName) (plug in)" : baseName
            plugIn.isEnabled = profile.isEnabled
            plugIn.migratedToModeSchema = true
            AppConfig.clearLegacy(on: &plugIn)
            expanded.append(plugIn)

            if hasPlugOut {
                var plugOut = profile
                plugOut.id = UUID()
                plugOut.mode = .plugOut
                plugOut.actions = plugOutActions
                plugOut.name = "\(baseName) (plug out)"
                plugOut.isEnabled = profile.isEnabled && hasPlugOut
                plugOut.migratedToModeSchema = true
                AppConfig.clearLegacy(on: &plugOut)
                expanded.append(plugOut)
            }
        }

        profiles = expanded

        // Keep the selected tab pointing somewhere sane after expansion.
        if profiles.isEmpty {
            selectedProfileIndex = 0
        } else if selectedProfileIndex >= profiles.count {
            selectedProfileIndex = profiles.count - 1
        }
    }

    /// Wipes every legacy field on a profile after migration so the encoded
    /// JSON stops carrying the old per-action toggles around.
    private static func clearLegacy(on profile: inout TriggerProfile) {
        profile.legacyOnConnect = []
        profile.legacyOnDisconnect = []
        profile.startRecording = false
        profile.startStreaming = false
        profile.startVirtualCam = false
        profile.startReplayBuffer = false
        profile.stopRecordingOnUnplug = false
        profile.stopStreamingOnUnplug = false
        profile.stopVirtualCamOnUnplug = false
        profile.stopReplayBufferOnUnplug = false
        // Refresh toggles live in the actions list now; drop the bools so
        // we don't double up on re-save.
        profile.refreshBrowsersOnTrigger = false
        profile.refreshOBSBrowserSourcesOnTrigger = false
    }
}

// Resolve once, before ConfigStore.shared runs any migrations. A screenshot
// may have been given sample profiles through the argument domain. — GPT-6.3 Astra
enum OffscreenRender: String, CaseIterable {
    case settings = "OBSCENE_RENDER_SETTINGS"
    case menu = "OBSCENE_RENDER_MENU"
    case transfers = "OBSCENE_RENDER_FILE_TRANSFERS"

    static let request: (view: OffscreenRender, path: String)? = {
        let environment = ProcessInfo.processInfo.environment
        for view in allCases {
            if let path = environment[view.rawValue] { return (view, path) }
        }
        return nil
    }()
}

class ConfigStore: ObservableObject {
    static let shared = ConfigStore()

    @Published var config: AppConfig {
        didSet {
            save()
        }
    }

    private let key = "OBSceneConfig"
    private let persistsChanges: Bool

    private init() {
        persistsChanges = OffscreenRender.request == nil
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(AppConfig.self, from: data) {
            self.config = decoded
        } else {
            self.config = AppConfig()
        }
        config.migrateToProfilesIfNeeded()
        config.expandLegacyProfilesIfNeeded()
    }

    /// Preview edits stay in memory even when a control changes on appearance.
    init(previewConfig: AppConfig) {
        persistsChanges = false
        config = previewConfig
    }

    private func save() {
        guard persistsChanges else { return }
        if let encoded = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(encoded, forKey: key)
        }
    }

    // MARK: - Profile helpers

    /// Returns all enabled profiles of the given trigger type (any mode).
    func enabledProfiles(ofType type: TriggerProfile.TriggerType) -> [TriggerProfile] {
        return config.profiles.filter { $0.isEnabled && $0.triggerType == type }
    }

    /// Returns all enabled profiles with a specific trigger type AND mode
    /// (plug-in / plug-out).
    func enabledProfiles(ofType type: TriggerProfile.TriggerType,
                         mode: ProfileTriggerMode) -> [TriggerProfile] {
        return config.profiles.filter {
            $0.isEnabled && $0.triggerType == type && $0.mode == mode
        }
    }

    /// Returns all enabled USB-trigger profiles of the given mode whose
    /// hardware name OR any mounted volume label matches the user-configured
    /// `usbDeviceName` (case-insensitive substring).
    func usbProfilesMatching(deviceName: String,
                             volumeLabels: [String] = [],
                             mode: ProfileTriggerMode) -> [TriggerProfile] {
        let candidates = [deviceName] + volumeLabels
        return enabledProfiles(ofType: .usbDevice, mode: mode).filter { profile in
            profile.matchesUSBDevice(names: candidates)
        }
    }
}
