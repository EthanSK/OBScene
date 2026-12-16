# Learnings

Per-repo institutional memory for fixes. Every entry below is a real bug we hit + how we solved it. Check this file BEFORE attempting a same-looking fix.

Maintained by the `learnings` skill — see `~/.claude/skills/learnings/skill.md`.

## 2026-11-17 — Confirm streaming from the OBS output event

An acknowledged StartStream request can precede actual live output. Subscribe to the Outputs events already used by recording recovery. Report the streaming start only for StreamStateChanged with OBS_WEBSOCKET_OUTPUT_STARTED. This also alerts on a start initiated in OBS itself and keeps recording capture recovery independent. The capture-recovery suite checks the intermediate, stopped and unrelated recording states.

## 2026-12-16 — Match the dock at login without faking hardware events

The display and USB monitors start with the current hardware as their baseline. A dock already present at login produces no new connection. Match opted-in profiles against that baseline, then use the existing cancellable trigger queue. Recheck the condition before running a script or touching OBS. A missing hardware result is different from a confirmed disconnect. Keep wake, manual launches, USB changes and recording transfers independent. Run `scripts/run-tests.sh` to check the profile selection and persistence cases.

## 2026-12-16 — Keep screenshot settings in memory

An offscreen launch initializes the shared store before rendering a separate preview. Either store can save during migration or view setup. Keep both read-only on disk during rendering. A temporary home directory alone does not isolate macOS preferences. Use a separate test bundle identifier for sample profiles and check that rendering leaves preferences unchanged.

## Format

Each entry looks like:

```
---
**Date:** YYYY-MM-DDTHH:MM:SSZ
**Trigger:** <voice N / message snippet / null>
**Symptom:** <what was visible>
**Root cause:** <what we actually found>
**Fix:** <file:line + short prose + commit SHA>
**Guard:** <test / lint / watchdog / comment that prevents regression — or 'none'>
---
```

## Entries

(newest first)

---
**Date:** 2026-11-14
**Trigger:** The display-trigger recording setup was left unfinished after a slow OBS recording stop; Ethan requested a one-minute wait.
**Symptom:** OBScene sent StopRecord, abandoned its required restart after 20 seconds, and correctly blocked later scene/profile/output actions. OBS finished stopping at 22.637 seconds, just after the deadline.
**Root cause:** The stop-completion window was shorter than this observed asynchronous stop. The logs do not establish what made OBS stop slowly, and this is not proof of an OBS or Aitum crash.
**Fix:** Increase only `OBSAppController.stopOutputsTimeoutSeconds` to 60 seconds. Keep immediate continuation on verified inactive outputs, single stop requests, bounded per-request probes, one completion, and the required-restart safety guard.
**Guard:** `scripts/test-stop-outputs.py` extracts the actual production waiter and constants onto a virtual clock. It covers the observed delay, quick and near-deadline success, a stop beyond the minute, streaming still active, unknown/missing/late/duplicate replies, and already inactive outputs without controlling live OBS. `--source-ref 2f08cf9` reproduces the old failure. The existing restart-continuation fixture reads the production timeout rather than maintaining another value.

---

---
**Date:** 2026-10-11T16:00:00Z
**Trigger:** OBS++ exited after a scene-change warning when the dock was connected.
**Symptom:** OBS logged that five sources survived scene cleanup, showed `SourceCleanupError`, and later shut down. There was no corresponding new crash report. OBScene's log first said live output state was unknown and the configured restart was aborted, then switched the profile and scene collection anyway.
**Root cause:** `restartOBS` used a result-free continuation for both successful restarts and safety aborts. Both restart/script orderings consequently allowed the remaining OBS pipeline after a refused restart. This reproduced the previously identified unsafe live collection-switch path; the exact owner retaining the sources remains unproven.
**Fix:** Pass an explicit continuation permission through restart preflight and relaunch outcomes. Both DisplayMonitor orderings still honor the configured script behavior but skip profile, collection, scene, and output actions when the required restart did not succeed. Keep the existing cold-launch path, live-output checks, Space restoration, and OBS's protective error intact.
**Guard:** `scripts/test-restart-continuation.py` exercises the production restart entry in isolation for ten outcomes, including unknown state, disconnection, failed stops, throttling, and cold launch. Both caller guards are retained in source checks; the full test suite and universal application build pass. Do not claim this proves the underlying source-retention bug is fixed, and do not install the older public v1.62 over this safety branch.

---

---
**Date:** 2026-08-19T17:52:00Z
**Trigger:** Final Release verification after adding restart-ordered script gating
**Symptom:** `scripts/build-app.sh` compiled successfully, but the Xcode Release scheme failed because `OBSWebSocketManager.swift` could not find `OBSLaunchArguments`.
**Root cause:** The earlier helper was added as a Swift file and therefore picked up by the shell build's source glob, but it was never added to the Xcode project's file group and Sources phase.
**Fix:** Add `OBSLaunchArguments.swift` to both the PBX file references and the OBScene Sources build phase.
**Commit:** branch `codex/obscene-safe-display-switch`
**Guard:** When adding a Swift source file, verify both `scripts/build-app.sh` and the Xcode Release scheme; the two build paths discover source files differently.

---

---
**Date:** 2026-08-19T17:35:00Z
**Trigger:** User required the display-plug profile to restart OBS before its Restream script and every later OBS action
**Symptom:** With `restartOBSBeforeRun` enabled and `runScriptBeforeRestart` disabled, OBScene restarted OBS and launched the profile script, but immediately continued to profile, collection, scene, and output actions while the script was still running.
**Root cause:** The script-before-restart branch used `ScriptRunner.runAndWait`, while the default restart-before-script branch still used the detached `ScriptRunner.run` path. The UI ordering choice therefore changed launch order but did not provide a completion barrier before later actions.
**Fix:** Run the post-restart script through `ScriptRunner.runAndWait` too, and resume the OBS pipeline only after exit, launch failure, signal termination, or the existing 60-second safety timeout. The timeout leaves the script running in the background and proceeds so a broken script cannot lock the trigger forever.
**Commit:** branch `codex/obscene-safe-display-switch`
**Guard:** Keep both restart/script orderings completion-gated. In restart-before-script mode, never restore a detached script launch before recording/streaming actions; the user's Restream preparation must finish first.

---

---
**Date:** 2026-08-19T17:12:00Z
**Trigger:** The 3000AD OBS preview remained black after a controlled restart during display setup
**Symptom:** The webcam rendered but the main capture-card picture was black. `GetSourceScreenshot` could not render the `Capture Card Device` source, and substituting the generic `USB Video` endpoint produced `Configured format not found on device`.
**Root cause:** OBS restarted while the exact `Live Gamer Ultra 2.1-Video` endpoint (`0x20000007ca2553`) was absent. The source was still configured for that device and its 3440x1440 60 FPS format, so there was no compatible fallback. After the USB capture device was replugged, OBS received its connect event and the exact source produced frames again.
**Fix:** Preserve the exact Live Gamer device binding and supported 3440x1440 60 FPS format; reconnect the hardware endpoint when it is genuinely absent. Do not silently bind this source to an arbitrary generic UVC device.
**Commit:** runtime diagnosis; no source change
**Guard:** Diagnose the OBS log and input property list before changing capture settings. Require the exact device endpoint and a successful source-frame probe before calling the capture recovered; a live webcam or non-black composite preview does not prove the capture-card input works.

---

---
**Date:** 2026-08-18T21:00:00Z
**Trigger:** Plugging in the dock repeatedly made OBS freeze or exit while OBScene changed to the 3000AD profile and scene collection
**Symptom:** The `Displays (plug in)` trigger could switch the OBS profile, stall while switching the scene collection, and then lose the WebSocket because OBS exited. The same source-clear failure appeared intermittently across several plug-in events.
**Root cause:** OBScene applied the selected profile and scene collection through the WebSocket after Aitum++ had loaded. Changing the scene collection at runtime tears down and rebuilds every source while Aitum++ owns additional canvases; on this Mac that transition intermittently failed to release five shared sources and destabilised OBS. The existing controlled-restart path also relaunched OBS without its selected state, so it could not avoid the same post-launch reload.
**Fix:** Pass the trigger's selected profile, scene collection, and scene to OBS's supported `--profile`, `--collection`, and `--scene` startup arguments during cold launches and controlled restarts. `VerifiedSetEngine` already checks the current value before applying a WebSocket change, so once OBS starts in the requested state the dangerous runtime reload is skipped.
**Commit:** branch `codex/obscene-safe-display-switch`
**Guard:** `test-obs-launch-arguments.swift` verifies exact argument ordering, preserves names containing spaces as single arguments, and omits empty selections. Keep the display trigger's `restartOBSBeforeRun` enabled when it changes between Aitum++ scene collections; do not revert to a live WebSocket-only collection switch for this workflow.

---

---
**Date:** 2026-08-01T13:25:49Z
**Trigger:** User reported the v1.60 Settings header was visibly broken and requested drag-reorderable profile tabs plus a 2-second default action gap
**Symptom:** At the user's narrower Settings width, the `Trigger:` label collapsed into one character per line between the profile name and the fixed-width trigger picker. Profile tabs could not be reordered, and newly created profiles fired actions simultaneously by default.
**Root cause:** The profile header put a flexible text label beside a 190-point picker in one compressible `HStack`, while release visual QA rendered only the 980-point default window and never exercised the 640-point minimum or the narrower left pane of the two-column layout. Profile order had no drag/drop mutation path, and `TriggerProfile.delayBetweenActions` still initialized to 0.
**Fix:** Make the header choose between a fixed-label horizontal layout and a compact two-row layout with `ViewThatFits`; add persistent ID-based profile-tab drag/drop while preserving the selected profile; default genuinely new profiles to a 2-second action gap while decoding/migrating older saved profiles at 0; and add configurable offscreen Settings widths.
**Guard:** `AGENTS.md` now requires built, inspected Settings screenshots at 640, 760, and 980 points for every UI change. AppConfig tests prove forward/backward/end/self drag ordering, JSON order persistence, a 2-second fresh-profile default, explicit 0 round-trip, and 0-second compatibility for older saved and migrated profiles.

---
**Date:** 2026-08-01T12:04:15Z
**Trigger:** User wanted a configurable lid-open trigger because display and USB edges did not map cleanly to post-sleep capture repair
**Symptom:** OBScene observed system wake only for the separate global recovery feature; a normal Trigger Profile could not use wake/lid-open to run its selected actions.
**Root cause:** `TriggerProfile.TriggerType` modeled only external displays and USB devices even though `DisplayMonitor` already owned an `NSWorkspace.didWakeNotification` observer.
**Fix:** Add **Wake / Lid Open** as a first-class profile trigger. On each real system wake, select only enabled wake profiles and schedule them through the existing delayed profile/action pipeline. Wake profiles have no plug-in/plug-out mode UI; they retain that persisted field only so trigger-type edits remain lossless. Login is not used because it would miss later ordinary lid-open events.
**Guard:** AppConfig tests decode and round-trip the new raw value and prove the pure wake policy selects only enabled wake profiles. Keep real sleep/lid testing manual because automating sleep would disrupt the user's live Mac. The existing global wake/display recovery remains a separate off-by-default option; avoid configuring both it and a wake profile with the same capture-refresh action unless duplicate attempts are intentional.

---
**Date:** 2026-07-31T13:49:04Z
**Trigger:** User reported that **Check for Updates…** worked from Settings but appeared to do nothing from the menu-bar dropdown
**Symptom:** Sparkle created its update alert, but selecting the status-item command could leave that alert out of sight behind the currently active app. Opening Settings made the updater appear to work because that path explicitly activated OBScene first.
**Root cause:** OBScene is an `LSUIElement` menu-bar app. A status-item action does not activate the application, and the menu wired directly to `UpdaterManager.checkForUpdates(_:)` without waiting for menu tracking to finish or calling `NSApp.activate(ignoringOtherApps:)`.
**Fix:** Route the menu item through `AppDelegate.checkForUpdatesFromMenu()`. On the next main-queue turn, activate OBScene and then invoke the existing interactive Sparkle check. This also brings an already-open Sparkle alert forward when a check is busy instead of making another click look inert.
**Guard:** Keep the menu target on `AppDelegate`, retain the next-run-loop dispatch before activation, and compile the full app in addition to running all focused tests. For live verification, distinguish an updater alert that exists but is not frontmost from a check that never started; the app-control bridge may not attach to a windowless `LSUIElement` process, so do not claim a status-item click was exercised unless the actual click was observed.
---

---
**Date:** 2026-07-31T12:58:12Z
**Trigger:** User decided the native macOS capture refresh was useful after all, but wanted it as an ordinary opt-in action on each trigger profile
**Symptom:** OBScene v1.57 offered a manual menu command and a separate global automatic-recovery toggle, but no profile-scoped checkbox that could refresh capture only for a chosen display or USB trigger.
**Root cause:** `TriggerActionKind` modeled browser refreshes but did not model the existing serialized `reactivateStoppedMacOSScreenCaptures(reason:)` operation.
**Fix:** Add the one-shot **Refresh macOS capture source** action to every profile's Trigger Actions checklist. Execute it in the middle action bucket through the existing serialized native-only recovery gate, before recording-family starts, and preserve the global wake/display/recording automation as a separate off-by-default opt-in.
**Guard:** AppConfig tests must prove the new raw value decodes, coerces an invalid stop mode to one-shot start, appears in `displayOrder`, round-trips, and is ordered before recording-family starts. The full focused suite, universal build, exhaustive-switch compilation, source audit, and an expanded-height offscreen Trigger Actions render must pass; never replace this action with source-setting mutation, OBS restart, or an implicit default action.
---

---
**Date:** 2026-07-30T12:02:33Z
**Trigger:** User asked for a menu-bar command to refresh macOS capture manually while automatic capture recovery remains disabled
**Symptom:** The safe native `reactivate_capture` transaction existed only behind automatic wake, display-connect, and recording-start triggers. After those triggers were disabled, there was no user-invoked recovery path in the menu-bar dropdown.
**Root cause:** `AppDelegate.setupMenuBar()` exposed OBS reconnect and file-transfer commands but did not expose `OBSWebSocketManager.reactivateStoppedMacOSScreenCaptures(reason:)`.
**Fix:** Add **Refresh macOS Capture Source** beside the OBS commands. Enable it only while OBS WebSocket is connected and route clicks through the existing serialized native-only recovery gate with reason `manual menu bar refresh`. Manual invocation intentionally bypasses the automatic-recovery preference but never changes capture-source settings. Mirror the row in `MenuBarDropdownMockupView`. Default automatic recovery to off for missing/legacy configuration keys so fresh installs and upgrades never opt in implicitly.
**Guard:** AppConfig tests must prove missing recovery preferences default off while an explicit opt-in decodes and round-trips. The full focused test suite, Debug app build, source audit, and offscreen menu render must pass. Keep automatic recovery disabled in persisted user configuration; this command is the explicit one-shot replacement.
---

---
**Date:** 2026-07-27T12:04:00Z
**Trigger:** User opened the MacBook lid and the stopped macOS Screen Capture did not reactivate, then requested the same recovery whenever recording starts
**Symptom:** The native-only recovery installed on 2026-07-26 ran after an external display connection only. Opening the lid produced `NSWorkspace.didWakeNotification` but no capture-recovery schedule, and starting an OBS recording could not trigger recovery because OBScene subscribed to output events but ignored every obs-websocket Event message (`op` 5).
**Root cause:** The prior safety narrowing deliberately removed wake recovery while eliminating the unsafe `show_cursor` rebuild, and OBScene's WebSocket message switch had no event handler. The safe native Reactivate Capture transaction existed, but neither missing trigger fed it.
**Fix:** System wake/lid-open now schedules one native recovery after a ten-second ScreenCaptureKit settle window. An exact `RecordStateChanged` event with `outputState == OBS_WEBSOCKET_OUTPUT_STARTED` schedules one native recovery after one second. Display-connect, wake, and recording-start own independent pending work so repeated callbacks replace only the same trigger; the existing serial gate still prevents OBS operations from overlapping. Success notifications are trigger-neutral, Settings documents all three schedules, and no source setting is changed.
**Guard:** The focused test proves `[10]` display, `[10]` wake, and `[1]` recording-start schedules and rejects starting-state or non-record events. All five test binaries, an unsigned Xcode Debug build, the Developer ID-signed universal build, `git diff --check`, and the source audit pass. The signed v1.56.0 local app was installed and reconnected while OBS PID 67170 remained unchanged; the persisted recovery toggle is enabled, OBScene stayed healthy, and reconnect emitted no recovery transaction. Real lid-open and real recording-start notifications remain manual verification boundaries because sleeping the Mac or starting a recording was not performed automatically. Never simulate those events by controlling the UI, and never restore the `show_cursor`/`SetInputSettings` rebuild path.
---

---
**Date:** 2026-07-26T21:13:08Z
**Trigger:** User rejected the `show_cursor` toggle/restore fallback after OBS beachballed during automated capture recovery
**Symptom:** Capture recovery could run immediately and repeatedly on wake, display add/remove callbacks, settled scene selections, and WebSocket reconnects. When OBS returned 604 for a black source, the fallback changed `show_cursor` twice to force ScreenCaptureKit teardown/recreation, even though that setting was unrelated to the requested recovery action.
**Root cause:** OBScene treated source-setting mutation as an implicit restart API and had too many automatic trigger surfaces. Even serialized, the fallback deliberately caused two ScreenCaptureKit rebuilds and could disturb OBS while the display topology was still settling.
**Fix:** Capture recovery now runs only when the external-display count increases. Each additional display connection restarts one ten-second settle window; display removal cancels it. OBScene then presses OBS's native `reactivate_capture` property button once per macOS Screen Capture input, waits one second to verify frames after a successful press, and sends a macOS notification for success, already-active, unavailable, missing-source, connection, and request-failure outcomes. Code 604 is reported and inspected read-only; recovery never changes capture-source settings. Wake-time profile/collection/scene reconciliation remains but no longer refreshes capture, and scene-selection plus WebSocket-reconnect capture triggers were removed.
**Guard:** `scripts/test-macos-capture-recovery.swift` proves the only capture schedule is `[10]`, native outcomes remain classified, inputs and transactions stay serial, and frame/placement diagnostics remain read-only. Source audit finds no `show_cursor`, `SetInputSettings`, forced-reinitialize flag, wake trigger, scene-selection trigger, or reconnect trigger in the capture-recovery path. All five test binaries, the unsigned Debug app build, and `git diff --check` pass. A Developer ID-signed local replacement was installed over v1.56 while OBS recorded: OBScene relaunched from `/Applications`, its reconnect emitted no capture-recovery event, the OBS PID stayed unchanged, and the active recording continued growing. A physical display connection and its notification remain a manual verification boundary. Do not reintroduce a settings-based capture rebuild without explicit user approval and live OBS/ScreenCaptureKit safety evidence.
---

---
**Date:** 2026-07-26T19:24:00Z
**Trigger:** OBS beachballed during display/capture recovery and the macOS Screen Capture feed appeared black
**Symptom:** OBScene diagnostics showed display-change recovery attempts starting one second apart, overlapping for 3.3–4.3 seconds, and then reporting `capture_reinitialized` immediately after two `SetInputSettings` acknowledgements. The user saw an OBS rainbow wheel and a black capture feed.
**Root cause:** The retry schedule bounded when attempts were submitted but did not serialize the complete asynchronous recovery transactions. A second `reactivate_capture` probe could therefore run while the first probe or a settings-driven ScreenCaptureKit rebuild was still in flight. The forced fallback also restored `show_cursor` immediately after toggling it and treated WebSocket code 100 as proof of recovery even though macOS content-sharing telemetry showed no corresponding stream stop/start. This proves an unsafe recovery race and false-positive success reporting; because no recovery attempt was logged at the exact time of the later beachball, it does not prove that this path caused every OBS stall.
**Fix:** Serialize full capture-recovery transactions through a single-flight gate and coalesce trigger churn into at most one pending request. Treat 604 as ambiguous: inspect a 160-pixel source screenshot first, skip rebuilding a visibly non-black source, and only permit the final wake/display attempt to rebuild a black or unavailable frame. During a forced rebuild, leave two seconds between the `show_cursor` toggle and restore, wait one more second for the restored stream, and verify the resulting frame before logging success. Diagnostics record actual request/start/finish timing, coalescing, response codes, dimensions, brightness ratios, and SHA-256 only—never screenshot pixels or source settings.
**Guard:** Unit tests prove recovery submissions never overlap, coalesced requests preserve all reasons and the strongest final-force requirement, black/cursor-only frames are rejected, and visible frames are accepted. The full unit suite and an unsigned Xcode Debug build pass. In a live OBS 32.2.0 recording, the manual serialized sequence kept OBS responsive and preserved recording plus `show_cursor`; macOS logged a distinct stream stop/start for both settings changes, and non-black before/after source screenshots had different hashes.
---

---
**Date:** 2026-07-24T13:51:18Z
**Trigger:** Follow-up request to restore the previously disabled Custom Browser Dock behavior without hiding it in profile scripts
**Symptom:** The safe standalone `restore-obs-browser-docks` helper still existed at its reversible disabled path, but every OBScene profile command was clean and there was no visible way to opt back into dock restoration.
**Root cause:** The old integration appended `&& restore-obs-browser-docks` to profile `runScript` strings before the verified OBS selection pipeline. That made the Accessibility side effect hard to discover and could invoke it while OBS was still launching or restarting.
**Fix:** Add the persisted **Restore missing Custom Browser Docks after profile changes** setting under Wake & Display Recovery. When enabled, OBScene invokes the existing one-shot helper only after its connected profile/scene-collection/scene pipeline settles. The UI names the exact `set channels` and `chat` targets, states that the behavior restores visibility rather than page content, and opens the seven-day dock diagnostics. Keep legacy profile commands free of dock suffixes.
**Guard:** AppConfig tests prove the setting defaults off for upgrades and an explicit enabled value decodes and round-trips. The standalone helper passes Bash 3.2 syntax, embedded AppleScript compilation, fake one-shot execution, overlap-skip/lock-release, structured-log, and retention tests; the personal dock skill validates. The full OBScene unit suite, Release build, and offscreen Settings render pass.
---

---
**Date:** 2026-07-24T13:36:26Z
**Trigger:** Follow-up objection that OBScene's new wake/display capture recovery must not be hidden behavior
**Symptom:** Automatic ScreenCaptureKit repair and wake-time OBS selection reconciliation were enabled globally but had no visible control or explanation in OBScene.
**Root cause:** The recovery was implemented as internal event handling rather than as a persisted user-facing preference.
**Fix:** Add a dedicated Settings → Wake & Display Recovery group. Its enabled-by-default toggle gates display-change recovery, wake recovery, wake-time profile/scene reconciliation, and WebSocket-reconnect recovery; turning it off does not disable normal configured display profiles. The group states the bounded 0/1-second display and 0/2-second wake schedule and opens the seven-day diagnostics directory.
**Guard:** AppConfig tests prove legacy configs default to enabled and an explicit disabled value decodes and round-trips. Every delayed recovery attempt checks the current setting again, so disabling it while a retry is pending suppresses that retry. The full unit suite, Release build, and offscreen Settings render pass.
---

---
**Date:** 2026-07-24T13:13:49Z
**Trigger:** Follow-up request to re-enable the disabled OBS Lua capture restarter with self-cleaning logs for future diagnosis
**Symptom:** The old `obs-macos-capture-restarter.lua` had successfully restarted capture twice on 2026-07-22 but later threw `FILE* expected, got string`; there was no durable, focused recovery history to distinguish a missed trigger, disabled-button 604, successful reactivation, or forced rebuild.
**Root cause:** Re-enabling the Lua would duplicate OBScene's new event-driven recovery and let two independent systems race over the same ScreenCaptureKit source. The evidence does not establish that the Lua crashed OBS: the verified OBS 32.2.0 crash in this task came from the separate `GetInputPropertiesListPropertyItems` WebSocket request.
**Fix:** Keep the Lua disabled and record structured recovery events from the owning OBScene implementation. `CaptureRecoveryDiagnostics.swift` writes trigger topology, attempts, WebSocket result codes, reactivation outcomes, and forced-rebuild results to daily `~/Library/Logs/OBScene/capture-recovery/YYYY-MM-DD.ndjson` files. It never stores screenshots, source settings, or credentials and deletes only `.ndjson` files older than seven full days.
**Guard:** The capture-recovery test suite proves eight-day-old diagnostics are deleted, recent and exactly-seven-day files remain, and unrelated files are untouched. The full unit suite and Xcode Release build pass. Keep the Lua file and all registrations disabled unless OBScene recovery is deliberately removed first.
---

---
**Date:** 2026-07-24T12:40:29Z
**Trigger:** 2026-07-24 task: macOS Screen Capture froze after unplugging displays and closing/reopening the MacBook lid; OBS could also wake with its profile switched but its scene collection left behind
**Symptom:** OBS logged `Stream stopped as no capture source was not found` five seconds before Clamshell Sleep and left the `macOS Screen Capture` input stopped after wake. A prior sleep had also interrupted OBScene after the profile verified but before the scene-collection switch verified.
**Root cause:** ScreenCaptureKit stops a built-in-display stream when the lid removes that display, and OBS does not automatically reactivate it when the display returns. The disabled Lua restarter was both broken (`FILE* expected, got string`) and only reacted to an OBS properties update; OBScene had no `NSWorkspace.didWakeNotification` reconciliation, and its WebSocket can remain connected through sleep, so reconnect-only handling cannot cover this state. OBS error 604 means only that `reactivate_capture` is disabled: OBS 32.2.0 can also return 604 while a missing-display target remains black, so 604 is not proof that frames are healthy.
**Fix:** Commit `df537357ba48` adds event-driven OBScene recovery after wake, display changes, settled scene selection, and WebSocket reconnect. It lists only `screen_capture` inputs and presses OBS's `reactivate_capture` property; success 100 recovers a stopped stream. Wake also reapplies only the last automatic display profile's OBS profile/collection/scene selections, without replaying scripts or output actions. Commit `87daf3d90a89` handles the black-with-604 case on the final bounded wake/display attempt by toggling `show_cursor` and restoring its original value, forcing OBS to rebuild ScreenCaptureKit without changing the selected display or the user's saved cursor preference.
**Guard:** `scripts/test-macos-capture-recovery.swift` covers stopped success, disabled-button 604, disconnected/no-input no-ops, unexpected failure, the bounded immediate retry schedule, and which triggers may force the final rebuild. The full unit suite, universal CLI build, and Xcode Release build pass. Live OBS 32.2.0 verification first reproduced the misleading state (`reactivate_capture` returned 604 and `GetSourceScreenshot` returned 702), then manually drove the same `show_cursor` toggle/restore sequence as the automatic fallback: both settings updates returned 100, source screenshots succeeded, contained non-black pixels, and produced different hashes one second apart. A screenshot/hash check is still required before calling any 604 result healthy. Do not query `GetInputPropertiesListPropertyItems` for the macOS Screen Capture display property: OBS 32.2.0 crashed with `EXC_BAD_ACCESS` during that request on 2026-07-24. Use the verified-safe `GetInputSettings`, `SetInputSettings`, `GetSourceScreenshot`, `PressInputPropertiesButton`, and profile/scene-collection requests instead.
---

---
**Date:** 2026-07-21T14:21:04Z
**Trigger:** 2026-07-21 task: investigate why the Mac commonly runs out of memory and fix OBScene without changing file-transfer behavior
**Symptom:** macOS Jetsam snapshots caught installed OBScene 1.54.0 at about 26 GiB resident with a 31 GiB lifetime peak during automatic recording retention verification; the same process returned to 36 MiB after the pass, but system compression and swap pressure restarted other development apps.
**Root cause:** `FileTransferEngine` read every 4 MiB `FileHandle` chunk in one long-lived autorelease scope. Large copy and SHA-256 passes therefore retained temporary Foundation `Data` backing storage until the whole pass ended. The seven-day cleanup path hashes both the laptop and backup copy, so roughly 13.8 GiB of newly eligible recordings could create about 27.6 GiB of temporary allocation, matching the captured peak.
**Fix:** Added one shared `forEachChunk` helper in `FileTransferEngine.swift`. It keeps the existing 4 MiB streaming, hashing, atomic copy, verification, retention, and deletion behavior, but wraps each read plus its consumer in an `autoreleasepool` so temporary chunk storage is released before the next read. Both copy and standalone hash paths now use the same helper.
**Commit:** none
**Guard:** The normal file-transfer test now crosses the 4 MiB chunk boundary. Set `OBSCENE_RUN_MEMORY_REGRESSION=1` when running `obscene-file-transfer-tests` to hash a 2 GiB sparse recording; the release worktree passed with 36,159,488 bytes maximum RSS and 25,068,096 bytes peak footprint instead of memory growing with file size.
---

---
**Date:** 2026-07-12T00:05:00Z
**Trigger:** 2026-07-12 task: file-transfer keeps firing "everything is already transferred and verified" decently often
**Symptom:** OBScene file-transfer over-triggered — repeated "Everything is already transferred and verified" notifications, without plugging in anything new.
**Root cause:** `FileTransferManager.startMonitoring()` registered `NSWorkspace.didMountNotification` → `requestScan(reason: .driveMounted)` with NO check that the mounted volume was the rule's destination drive and NO edge detection. A dock connect emits a BURST of mount events; unrelated USB drives / disk images / network shares also fire `didMount`. With the backup drive already connected, every one of these re-ran the scan, found nothing new, and hit the no-op notification branch (`else if reason == .driveMounted || .manual`) → spam.
**Fix:** Edge-only + debounced trigger in `FileTransferManager.swift`. Added `lastKnownMountedUUIDs` (seeded at launch); mount AND unmount now funnel through `handleMountChange()`, which fires a rule ONLY on a NOT-connected → connected rising edge of its `destinationVolumeUUID`. `connectSettleDelay` (3s) coalesces the dock burst; `reTriggerGuardInterval` (30s) swallows unplug→replug bounce so one physical connection = one run. The no-op branch is now log-only (`ActivityLog … userVisible:false`) instead of `UserNotifier.post` — only an actual transfer or a real error notifies. UI wording in `FileTransferSettingsView.swift` now states "Runs once when <drive> is plugged in (on connect)".
**Commit:** (branch fix/file-transfer-edge-trigger — see PR)
**Guard:** Thorough inline comments at the trigger site (edge + debounce rationale) + this entry. The no-op path can never notify again (log-only). Do NOT revert to scanning on every `didMount` — that is the spam.
---

---
**Date:** 2026-07-11T14:48:08Z
**Trigger:** 2026-07-11 task: 'plug-in didn't switch to right scene' (later retracted by Ethan as expected behavior)
**Symptom:** OBScene 'plugged in and it didn't change to the right scene' — dock connect appeared to switch OBS to the wrong scene (coffee shop coding instead of 3000AD)
**Root cause:** NOT A BUG. Dock plug-in correctly fired the display-plug-in profile and switched to 3000AD (14:27 log verified). The later 'coffee shop coding' switch was Ethan manually plugging in his public USB flash drive, which correctly fired the USB-plug-in profile. Two separate, correct trigger firings — expected behavior.
**Fix:** No code change. Do NOT add trigger-conflict / display-vs-USB precedence / debounce / suppression logic. Dock auto-switch works; a USB-drive plug firing the USB profile is intended.
**Commit:** none
**Guard:** This LEARNINGS entry — stops future agents chasing a phantom scene-switch bug in DisplayMonitor/USBMonitor/VerifiedSetEngine.
---

## Menu-bar identity comes from the running bundle

The menu's actionable first row and its screenshot renderer share
`AppDelegate.menuBarTitle`, which reads `CFBundleShortVersionString` from
`Bundle.main`. Keep both the plain and attributed NSMenuItem titles in sync.
The Quit action remains `Quit OBScene`.
The row targets the existing `openSettings` action, as does Settings and the
app's normal reopen path. It must reveal the existing control window when one
exists, without introducing another window owner or starting OBS outputs.
