import Foundation
import Combine
import AppKit
import WarmthKit
import AbendrotControl
#if !APP_STORE
import WarmthKitPrivate
#endif

// MARK: - AppModel
//
// The `@Observable`, `@MainActor` view-model that sits between SwiftUI and the
// FROZEN `WarmthEngine` actor. It:
// - owns the `WarmthEngine` and `HotkeyService`,
// - consumes `engine.stateUpdates()` and republishes the latest `WarmthState`
// for the views to render,
// - turns view intents (toggle, slider, mode, per-display overrides, reveal)
// into `await engine.…` calls.
//
// Integration is ONLY via the contract (`import WarmthKit`). No engine internals.
//
// Previews and engine-not-green builds construct `AppModel(previewState:)`, which
// seeds `state` from `MockWarmthState` and does NOT start the actor — so the UI
// renders without a live engine.
@MainActor
final class AppModel: ObservableObject {

    // MARK: Observed surface (what the views render)

    /// Latest snapshot from the engine (or a seeded mock in previews).
    @Published private(set) var state: WarmthState

    /// UI mode for the menu-bar popover (left-click = simple, ⌥/right = advanced).
    @Published var isAdvancedExpanded: Bool = false

    /// Which Settings tab is selected — bound to the sidebar so the popover can deep-link (e.g. the
    /// "Per-app exclusions" row opens Settings → Advanced).
    @Published var settingsTab: SettingsTab = .general

    /// One-shot focus cue for Settings -> Advanced -> Excluded apps.
    @Published var excludedAppsFocusRequest: UUID?

    /// One-shot focus cue for Settings -> General -> Maximum warmth.
    @Published var maximumWarmthFocusRequest: UUID?

    /// Whether the menu-bar icon is shown (Settings → General). When false the app
    /// keeps running and is reachable via the global hotkey + relaunch.
    @Published var showInMenuBar: Bool = true

    /// Reveal-True-Color behaviour: hold (default) vs toggle. Mirrors
    /// `HotkeyService.mode`; surfaced here so the Settings picker can bind and previews (no live
    /// service) still render. Persisted; restored in `applyPersistedState()`.
    @Published var revealMode: RevealMode = .hold

    /// Bundle ids the user has excluded — while one is frontmost the engine suspends warmth (true
    /// colour) across all displays. The UI source of truth for the Advanced → Excluded apps picker;
    /// mirrored into the engine via `setExcludedApps`. Persisted; restored in `applyPersistedState()`.
    @Published var excludedApps: Set<String> = []

    /// Last suitable frontmost app. Kept when Abendrot or a system agent activates, so the popover
    /// can still exclude the app the user was in.
    @Published var frontAppBundleID: String?
    /// True when `frontAppBundleID` is the app actually in front.
    @Published var frontAppIsLive = false
    /// Screenshot/preview override for the sunrise pill. Nil in the live app.
    var previewSunrise: Date?
    /// The night the timeline is laid out around, and the clock it is read on. Set only by
    /// previews and screenshots, which must not depend on where or when they run.
    var previewNight: (now: Date, zone: TimeZone)?
    /// `nextSunriseDate` scans the day. The popover reads it several times per frame while the slider drags.
    private var sunriseCache: (latitude: Double, longitude: Double, minute: Double, value: Date?)?
    /// Optimistic pause held until the engine snapshot echoes it, including a cleared pause.
    private var pauseHold: (active: Bool, pause: TimedPause?)?
    private var pendingFullScreenPreference: Bool?
    private var pendingOtherWindowsPreference: Bool?

    /// Manual Sunset location override. nil = Auto from system time zone; no permission or network.
    @Published var userCoordinate: TimeZoneCoordinates.Coordinate? = nil

    // MARK: Late-night stage (Sunset mode, opt-in)

    /// Deepen the warmth by `bedtimeMinutes` and hold it until sunrise. Off by default.
    @Published private(set) var lateNightEnabled = false
    /// Bedtime on the Mac's clock, minutes after midnight (0..<1440).
    @Published private(set) var bedtimeMinutes = LateNightStage.defaultBedtimeMinutes
    /// Late-night warmth on the everyday curve.
    @Published private(set) var lateNightWarmth = WarmthLevel(strength: 1)
    /// Go all the way to Cozy at bedtime instead of `lateNightWarmth`.
    @Published private(set) var lateNightCozy = false
    /// Length of the ease that ends at bedtime: one of `LateNightStage.allowedEaseMinutes`.
    @Published private(set) var lateNightEaseMinutes = LateNightStage.defaultEaseMinutes
    private var pendingLateNightStage: LateNightStage??
    private var lateNightStageDrain: Task<Void, Never>?
    private var nightTimelineCache: (key: NightTimelineKey, value: NightTimeline)?

    private var sunsetMaximumWarmth = WarmthLevel(strength: 0.7)
    private var manualWarmth = WarmthLevel(strength: 1.0)
    private var manualCozyWarmth = WarmthLevel(strength: 1.0)
    private var pendingEnabled: Bool?
    private var pendingScheduleMode: ScheduleModeOption?
    private var persistedDisplaySettings: [String: DisplaySettingsPreference] = [:]

    // MARK: Warmth drag hold (stops the engine echo from fighting the slider)
    //
    // `state.globalWarmth` is written optimistically the instant the slider moves, but the engine
    // only ingests that value after an unstructured Task reaches its actor prologue. `publish()`
    // reads the engine's box LIVE, so any publish landing inside that window carries the PREVIOUS
    // drag frame's warmth — and `applyEngineSnapshot`'s wholesale `state = next` used to write it
    // back over the finger. Forward drag writes are un-animated (the gesture wraps them in a
    // `disablesAnimations` transaction) but the echo arrives with the default transaction, so
    // WarmSlider's `.smooth(0.16)` glided the thumb BACKWARDS while the finger moved forwards —
    // the reported "moves up and down sporadically". It's a race the drag usually wins, which is
    // why it was intermittent.
    //
    // The hold is a self-expiring timestamp rather than an is-dragging flag on purpose: the slider
    // reports press state via `@GestureState`, which never fires its `false` if the popover closes
    // mid-drag — a flag would stick on and freeze warmth until the next drag. A stamp cannot stick.
    // ponytail: one window for both sliders; the user only drags one at a time.
    private var warmthWriteAt: TimeInterval = 0
    /// Which slider was last written — nil = the global one, otherwise that display's own slider.
    private var warmthWriteDisplay: DisplayIdentity?
    /// How long a local warmth value outranks the engine's echo. Comfortably longer than a drag's
    /// ~8–16ms frame cadence, short enough that release reconciles immediately.
    private static let warmthHoldWindow: TimeInterval = 0.3

    private var warmthHoldIsFresh: Bool {
        ProcessInfo.processInfo.systemUptime - warmthWriteAt < Self.warmthHoldWindow
    }

    private func stampWarmthWrite(display: DisplayIdentity? = nil) {
        warmthWriteAt = ProcessInfo.processInfo.systemUptime
        warmthWriteDisplay = display
    }

    // MARK: Engine warmth writes (latest-wins, serialized)
    //
    // A drag emits 60–120 values/sec. One unstructured `Task` per value gave Swift no ordering
    // guarantee between them, so the engine could ingest them out of order and settle — and
    // publish — a stale warmth, which is also what the hardware would land on. Draining a
    // latest-wins slot with a single in-flight task fixes the ordering AND collapses the
    // intermediate values, which cuts engine publishes (and the main-thread snapshot write each
    // one triggered) by roughly an order of magnitude during a drag.
    private var pendingGlobalWarmth: WarmthLevel?
    private var globalWarmthDrain: Task<Void, Never>?
    private var pendingDisplayWarmth: [DisplayIdentity: WarmthLevel] = [:]
    private var displayWarmthDrain: Task<Void, Never>?

    /// Throttle bookkeeping for the engine-stream snapshot write. See `writeControlSnapshotThrottled`.
    private var lastSnapshotWriteAt: TimeInterval = 0
    private var snapshotTrailingWrite: Task<Void, Never>?
    private static let snapshotWriteInterval: TimeInterval = 0.25

    // MARK: Statistics (local-only — never leaves this Mac, "Private by default")

    /// Total seconds Abendrot has actively warmed, EXCLUDING any in-flight period (the live total
    /// adds the open period via `totalWarmedSeconds`). Persisted.
    @Published private(set) var warmedSecondsBase: Double = 0
    /// Sunsets that occurred while in Sunset mode + enabled — counted once per local day. Persisted.
    @Published private(set) var warmSunsetCount: Int = 0
    /// Whether to accumulate the local stats at all (default on; nothing leaves the Mac either way).
    @Published private(set) var statsEnabled: Bool = true
    /// Start of the current warming period, or nil when not warming. In-memory bookkeeping only.
    private var warmingStartedAt: Date?
    /// Start-of-day (timeIntervalSince1970) of the last counted warm sunset — de-dupes per day.
    private var lastWarmSunsetDay: Double = 0
    /// Reusable chime graph: the system "Glass" sound, played bright on warming-ON and PITCHED-DOWN
    /// (deeper, dampened) on warming-OFF. Built lazily on first toggle; nil if the sound file is missing.
    private lazy var confirmationChime: ConfirmationChime? = ConfirmationChime()

    /// Airy, synthesized "swoosh" for the advanced popover panel — rising on expand, falling on collapse.
    /// Built lazily on first toggle; nil only if the audio buffers can't be allocated. See `toggleAdvanced()`.
    private lazy var expandSwoosh: SwooshSound? = SwooshSound()

    /// Soft native fire cues for Cozy mode — ignite on ON, snuff on OFF.
    private lazy var cozyFireSound: CozyFireSound? = CozyFireSound()

    // MARK: Engine wiring (nil in previews)

    private let engine: WarmthEngine?
    private var hotkeyService: HotkeyService?
    private var frontmostMonitor: FrontmostAppMonitor?
    private var observationTask: Task<Void, Never>?

    // MARK: Control surface

    /// Regenerated once per app launch. Lets the CLI tell "this is the same running instance" apart
    /// from a relaunch even if the pid is reused. Written into every `ControlStateSnapshot`.
    private let appLaunchID = UUID().uuidString

    /// The `requestID` of the last control message this app applied. The CLI polls
    /// `state.json.lastAppliedRequestID` to confirm its own command landed (the live ack).
    private(set) var lastAppliedRequestID: String?

    /// Same-user control socket. Started in `start()`, stopped in `shutdown()`.
    /// App Store builds do not listen.
    #if !APP_STORE
    private var controlServer: ControlServer?
    #endif

    /// Pending reveal auto-end task from a `reveal` control action (cancelled if superseded).
    private var controlRevealTask: Task<Void, Never>?

    // MARK: Init

    /// Live initializer — owns a real engine. Call `start()` from the App entry.
    init(configuration: EngineConfiguration = EngineConfiguration()) {
        UserDefaults.standard.register(defaults: ["softConfirmationTone": true])
        #if APP_STORE
        let engine = WarmthEngine(configuration: configuration)
        #else
        let engine = WarmthEngine.directDistribution(configuration: configuration)
        #endif
        self.engine = engine
        self.state = WarmthState(scheduleMode: configuration.defaultScheduleMode)
        self.frontmostMonitor = FrontmostAppMonitor(engine: engine)
        frontmostMonitor?.onFrontmostBundleID = { [weak self] bundleID in
            self?.noteFrontmostApp(bundleID)
        }
        self.hotkeyService = HotkeyService(engine: engine) { [weak self] in
            guard let self else { return }
            self.setEnabled(!self.state.isEnabled)
        }
    }

    /// Preview / scaffold initializer — seeds a mock state, no live actor.
    init(previewState: WarmthState) {
        self.engine = nil
        self.hotkeyService = nil
        self.frontmostMonitor = nil
        self.state = previewState
        self.sunsetMaximumWarmth = previewState.globalWarmth
        self.manualWarmth = previewState.globalWarmth
    }

    // MARK: Lifecycle

    /// Start the engine, install the reveal hotkey, and begin streaming state.
    /// No-ops in preview mode (no engine).
    func start() {
        guard let engine else { return }
        hotkeyService?.installRevealHotkey()
        // The frontmost seed waits until the restored pause is installed, so launch cannot flash warm.
        observationTask = Task { [weak self] in
            for await snapshot in await engine.stateUpdates() {
                self?.applyEngineSnapshot(snapshot)
                self?.updateWarmingStats()
                // Publish the live control snapshot so `abendrot status` reflects current runtime
                // truth. Throttled: this is a synchronous JSON encode + atomic file write + chmod
                // ON THE MAIN ACTOR, and it used to run once per engine publish — i.e. once per
                // drag frame. That jammed the same main thread the drag runs on, which is what made
                // the slider's echo race intermittent. Trailing-edge, so the final state still lands.
                #if !APP_STORE
                self?.writeControlSnapshotThrottled()
                #endif
            }
        }
        #if !APP_STORE
        // Same-uid Unix socket. A rejected peer is closed and never applied.
        // The accept thread is not the main actor; hop before touching UI state.
        let server = ControlServer { [weak self] message in
            Task { @MainActor in
                self?.handleControlMessage(message)
            }
        }
        server.start()
        controlServer = server
        #endif
        // Start the engine, THEN replay persisted user state in the same task so the
        // restore is ordered strictly after start() — avoiding a reentrancy race where it could
        // land before the engine finishes booting.
        // The task holds the engine for its own run (it calls it below); the failure handler is
        // stored by the controller for the app's lifetime, so it keeps only a weak reference.
        Task { [weak self, engine] in
            #if !APP_STORE
            await NativeColorFilterController.shared.setFailureHandler { [weak engine] recovery in
                guard let engine else { return }
                let verified: Bool
                switch recovery {
                case .restored: verified = true
                case .unknown: verified = false
                case let .pending(uuids):
                    let displays = await engine.state.displays
                    verified = !displays.contains(where: { uuids.contains($0.id.cgUUID) })
                }
                await engine.colorFilterFailed(recoveryVerified: verified)
            }
            // Recovery runs even when the persisted settings disable warming.
            try? await NativeColorFilterController.shared.start()
            #endif
            let pause = self?.validatedPersistedPause()
            let fullscreen = self?.cfPrefBool(PreferenceKey.pausesForFullScreen) ?? false
            await engine.prepareSessionPause(pause, pausesForFullScreen: fullscreen)
            self?.frontmostMonitor?.watchesFullScreen = fullscreen
            self?.frontmostMonitor?.start()
            await engine.start()
            #if !APP_STORE
            switch await NativeColorFilterController.shared.latestRecoveryState {
            case .restored: break
            case let .pending(uuids):
                let displays = await engine.state.displays
                if displays.contains(where: { uuids.contains($0.id.cgUUID) }) {
                    await engine.colorFilterFailed(recoveryVerified: false)
                }
            case .unknown:
                await engine.colorFilterFailed(recoveryVerified: false)
            }
            #endif
            self?.applyPersistedState()
            // Write an initial snapshot so the CLI sees a live app immediately, before the first
            // engine state tick (a healthy idle app may not emit one for a while).
            #if !APP_STORE
            self?.writeControlSnapshot()
            #endif
        }
    }

    private func applyEngineSnapshot(_ snapshot: WarmthState) {
        var next = snapshot
        if let pending = pendingScheduleMode {
            if ScheduleModeOption(snapshot.scheduleMode) == pending {
                pendingScheduleMode = nil
            } else {
                next.scheduleMode = state.scheduleMode
                next.globalWarmth = state.globalWarmth
            }
        }
        if let pending = pendingEnabled {
            if snapshot.isEnabled == pending {
                pendingEnabled = nil
            } else {
                next.isEnabled = state.isEnabled
            }
        }
        if let hold = pauseHold {
            next.timedPause = hold.pause
            if snapshot.timedPause == hold.pause { pauseHold = nil }
        }
        if let pending = pendingFullScreenPreference {
            next.pausesForFullScreen = pending
            if snapshot.pausesForFullScreen == pending { pendingFullScreenPreference = nil }
        }
        if let pending = pendingOtherWindowsPreference {
            next.keepsOtherWindowsWarm = pending
            if snapshot.keepsOtherWindowsWarm == pending { pendingOtherWindowsPreference = nil }
        }
        // A warmth the user set moments ago outranks the engine's echo of the frame before it —
        // otherwise the echo rewinds the thumb mid-drag. Only the slider actually being dragged is
        // held: `resolvedWarmth` (the Sunset ramp, shown by the locked popover slider) and every
        // other display keep tracking the engine live.
        if warmthHoldIsFresh {
            if let id = warmthWriteDisplay {
                if let local = state.displays.first(where: { $0.id == id }),
                   let i = next.displays.firstIndex(where: { $0.id == id }) {
                    next.displays[i].warmth = local.warmth
                    next.displays[i].warmthOverridden = local.warmthOverridden
                }
            } else {
                next.globalWarmth = state.globalWarmth
            }
        }
        applyPersistedDisplaySettings(to: &next, pushToEngine: true)
        state = next
    }

    /// Queue a global warmth for the engine, latest-wins. See `pendingGlobalWarmth`.
    private func pushWarmthToEngine(_ level: WarmthLevel) {
        pendingGlobalWarmth = level
        guard globalWarmthDrain == nil, let engine else { return }
        globalWarmthDrain = Task { [weak self] in
            while let next = self?.takePendingGlobalWarmth() {
                await engine.setWarmth(next)
            }
            self?.globalWarmthDrain = nil
        }
    }

    private func takePendingGlobalWarmth() -> WarmthLevel? {
        defer { pendingGlobalWarmth = nil }
        return pendingGlobalWarmth
    }

    /// Queue the late-night stage for the engine, latest-wins: its slider and the bedtime drag
    /// both write at frame rate. `.some(nil)` is a queued "off".
    private func pushLateNightStageToEngine() {
        pendingLateNightStage = .some(lateNightStage)
        guard lateNightStageDrain == nil, let engine else { return }
        lateNightStageDrain = Task { [weak self] in
            while let next = self?.takePendingLateNightStage() {
                await engine.setLateNightStage(next)
            }
            self?.lateNightStageDrain = nil
        }
    }

    private func takePendingLateNightStage() -> LateNightStage?? {
        defer { pendingLateNightStage = nil }
        return pendingLateNightStage
    }

    /// Queue a per-display warmth for the engine, latest-wins per display.
    private func pushWarmthToEngine(_ level: WarmthLevel, for id: DisplayIdentity) {
        pendingDisplayWarmth[id] = level
        guard displayWarmthDrain == nil, let engine else { return }
        displayWarmthDrain = Task { [weak self] in
            while let next = self?.takePendingDisplayWarmth() {
                await engine.setWarmth(next.level, for: next.id)
            }
            self?.displayWarmthDrain = nil
        }
    }

    private func takePendingDisplayWarmth() -> (id: DisplayIdentity, level: WarmthLevel)? {
        guard let first = pendingDisplayWarmth.first else { return nil }
        pendingDisplayWarmth.removeValue(forKey: first.key)
        return (first.key, first.value)
    }

    /// Replay persisted user state through the normal setters so the engine and the published
    /// `state` converge exactly as a live interaction would. Called once from `start()`, strictly
    /// after `engine.start()`. Only keys explicitly written before are restored — a fresh install
    /// keeps the engine's defaults.
    private func applyPersistedState() {
        // Restore the reloadable user settings (warmth, mode, enabled, …) through the shared path
        // the CLI/AI control surface also uses, so launch and a live reload converge identically.
        reloadUserSettingsFromDisk()

        // ── Launch-only tail (NEVER reload these) ────────────────────────────────────────────────
        // Everything below is a cold-launch-only side effect. It lives ONLY here, never in
        // `reloadUserSettingsFromDisk()`, so a settings reload triggered by a CLI notification can
        // never re-pop onboarding or double-count the stats.
        let defaults = UserDefaults.standard

        // Statistics (local-only). `double`/`integer` return 0 for an unset key — the right
        // fresh-install default; the collect flag defaults ON. Then start counting immediately if
        // we're already warming / past today's sunset.
        warmedSecondsBase = defaults.double(forKey: Self.warmedSecondsKey)
        warmSunsetCount = defaults.integer(forKey: Self.warmSunsetCountKey)
        lastWarmSunsetDay = defaults.double(forKey: Self.lastWarmSunsetDayKey)
        statsEnabled = (defaults.object(forKey: Self.statsEnabledKey) as? Bool) ?? true
        updateWarmingStats()

        // First run: no completion flag yet → present onboarding once, here on the main actor (this runs
        // after `engine.start()`). Presented imperatively rather than via a Scene `.onChange`, which has
        // no prior art on `MenuBarExtra` and isn't guaranteed to fire on a cold launch where the menu is
        // never clicked. The completion key is written when the window closes (finished OR dismissed —
        // see OnboardingWindowController), so onboarding never shows twice.
        if defaults.object(forKey: Self.hasCompletedOnboardingKey) == nil {
            OnboardingWindowController.show(model: self)
        }
    }

    /// Re-read the reloadable user settings from the app's preference domain and replay them through
    /// the normal setters. Called once on launch (from `applyPersistedState()`) and again whenever a
    /// `settingsChanged` notification arrives with no decodable payload (the raw-`defaults`
    /// compatibility path, plan) — so this method holds ONLY settings, never the launch-only
    /// stats/onboarding side effects.
    ///
    /// Reads use **CFPreferences against the app domain**, not `UserDefaults.standard`: a sibling
    /// process (the `abendrot` CLI, or a bare `defaults write`) may have changed the on-disk plist,
    /// and the running app's `UserDefaults` cache is not guaranteed to reflect a cross-process write.
    /// `CFPreferencesAppSynchronize` drops the cache first so each read sees the latest persisted value.
    func reloadUserSettingsFromDisk() {
        let domain = AbendrotControl.preferenceDomain as CFString
        CFPreferencesAppSynchronize(domain)

        // Warmest point (the slider's warmest end / hybrid expanded-range pick). Clamp on read:
        // only restore a sane, warm ceiling (500…3400K). `Kelvin.init` already floors at 500; the
        // upper clamp guards against any future writer persisting a non-warm value that would
        // neuter warming. The only writer today is the Maximum-warmth control.
        if let saved = cfPrefInt(PreferenceKey.warmestPointKelvin),
           saved <= Kelvin.ceilingCoolBound.value {
            // One-time migration to the two-state ceiling (Cozy is now derived from
            // warmestPoint < 1900): the granular slider was removed, so any persisted value in the
            // band 1900 < wp ≤ 3400 is stale and makes the Cozy round-trip incoherent. Snap it up to
            // everydayWarmest (1900) so the persisted state matches the 2-state ceiling and
            // setCozy(false)→1900 is correct. setWarmestPoint re-persists, so this self-heals on load
            // and is idempotent on any later reload.
            let migrated = saved > Kelvin.everydayWarmest.value ? Kelvin.everydayWarmest.value : saved
            setWarmestPoint(Kelvin(migrated))
        }

        // Schedule mode (Codable JSON — carries associated values). If the blob is ever malformed
        // (schema drift, a renamed case, a partial write), drop the key so it re-derives cleanly
        // rather than silently stranding the user on the default — the "it worked then broke" class
        // exists to kill.
        var restoredMode: ScheduleMode?
        if let data = cfPrefData(PreferenceKey.scheduleMode) {
            if let mode = try? JSONDecoder().decode(ScheduleMode.self, from: data) {
                restoredMode = mode
            } else {
                CFPreferencesSetAppValue(PreferenceKey.scheduleMode as CFString, nil, domain)
                CFPreferencesAppSynchronize(domain)
            }
        }

        // Sunset maximum and Manual warmth are separate dials. The existing global key remains the
        // Sunset maximum for CLI/back-compat; the new manual key falls back to it once for migration.
        let savedSunsetStrength = cfPrefDouble(PreferenceKey.globalWarmthStrength)
            .flatMap { try? ControlValidation.validatedStrength($0) }
        if let strength = savedSunsetStrength {
            sunsetMaximumWarmth = WarmthLevel(strength: strength)
        }
        if let strength = cfPrefDouble(PreferenceKey.manualWarmthStrength)
            .flatMap({ try? ControlValidation.validatedStrength($0) }) {
            manualWarmth = WarmthLevel(strength: strength)
        } else if let strength = savedSunsetStrength {
            manualWarmth = WarmthLevel(strength: strength)
        }
        let cozyStrength = cfPrefDouble(PreferenceKey.manualCozyWarmthStrength)
            .flatMap { try? ControlValidation.validatedStrength($0) } ?? 1
        manualCozyWarmth = WarmthLevel(strength: cozyStrength)
        if let restoredMode {
            setScheduleMode(restoredMode, userInitiated: false)   // restore must not tick
        } else {
            applyActiveWarmth()
        }

        // Late-night stage. Five plain keys, deliberately outside the schedule-mode blob: a bad
        // value here can only fall back to its own default, never drop the user's mode.
        // The defaults and repairs live in `LateNightSnapshot.configured`, which the CLI's
        // app-closed `status`/`get` also read through. An unset ease keeps the hour the stage
        // shipped with; a stored value outside the set snaps to the nearest length.
        let savedNight = LateNightSnapshot.configured(
            enabled: cfPrefBool(PreferenceKey.lateNightEnabled),
            bedtimeMinutes: cfPrefInt(PreferenceKey.bedtimeMinutes),
            warmthStrength: cfPrefDouble(PreferenceKey.lateNightWarmthStrength),
            cozy: cfPrefBool(PreferenceKey.lateNightCozy),
            easeMinutes: cfPrefInt(PreferenceKey.lateNightEaseMinutes)
        )
        lateNightEnabled = savedNight.enabled
        bedtimeMinutes = savedNight.bedtimeMinutes
        lateNightWarmth = WarmthLevel(strength: savedNight.warmthStrength)
        lateNightCozy = savedNight.cozy
        lateNightEaseMinutes = savedNight.easeMinutes ?? LateNightStage.defaultEaseMinutes
        pushLateNightStageToEngine()

        // Master toggle last. The final converged engine state is order-independent — each setter
        // sets one box field and the engine recomputes from the whole box — so this is a mild nicety,
        // not a correctness requirement. (Any brief default-state flash at launch comes from the
        // engine's initial state-stream snapshot landing before these restores publish; this ordering
        // doesn't affect that — the published state converges once the engine applies the restores.)
        if let enabled = cfPrefBool(PreferenceKey.isEnabled) {
            setEnabled(enabled, userInitiated: false)   // restore must not play the confirmation tone
        }

        // Reveal behaviour. A fresh install keeps the default hold.
        if let raw = cfPrefString(PreferenceKey.revealMode),
           let mode = RevealMode(rawValue: raw) {
            setRevealMode(mode, userInitiated: false)
        }

        // Excluded apps (suspend warmth while one is frontmost). Fresh install = none.
        if let arr = cfPrefStringArray(PreferenceKey.excludedApps) {
            let validApps = ControlValidation.normalizedPersistedBundleIDs(arr)
            if !validApps.isEmpty || arr.isEmpty {
                setExcludedApps(Set(validApps))
            }
        }
        discardStalePausePreference()
        if let pause = validatedPersistedPause() {
            applyTimedPause(pause, userInitiated: false)
        }
        if let fullscreen = cfPrefBool(PreferenceKey.pausesForFullScreen) {
            setPausesForFullScreen(fullscreen, userInitiated: false)
        }
        #if !APP_STORE
        if let otherWindows = cfPrefBool(PreferenceKey.keepsOtherWindowsWarm) {
            setKeepsOtherWindowsWarm(otherWindows, userInitiated: false)
        }
        #endif

        if let data = cfPrefData(PreferenceKey.displaySettings) {
            if let decoded = ControlValidation.decodedPersistedDisplaySettings(from: data) {
                persistedDisplaySettings = decoded
                persistDisplaySettings()
                applyPersistedDisplaySettingsToCurrentRows()
            } else {
                CFPreferencesSetAppValue(PreferenceKey.displaySettings as CFString, nil, domain)
                CFPreferencesAppSynchronize(domain)
                persistedDisplaySettings = [:]
            }
        }

        if let lat = cfPrefDouble(PreferenceKey.userLatitude),
           let lon = cfPrefDouble(PreferenceKey.userLongitude),
           let coordinate = try? ControlValidation.validatedCoordinate(lat: lat, lon: lon) {
            setUserCoordinate(.init(latitude: coordinate.lat, longitude: coordinate.lon))
        }
    }

    // MARK: ── CFPreferences typed reads (app domain — cross-process safe) ─────
    //
    // Read the app's own preference domain via CFPreferences (not `UserDefaults.standard`) so a
    // value written by a sibling process — the `abendrot` CLI or a `defaults write` — is observed
    // even though the running app's UserDefaults cache may be stale. Each helper bridges the
    // CFPropertyList to the expected Swift type and returns nil for "key unset / wrong type" so the
    // caller keeps the engine default. Callers `CFPreferencesAppSynchronize` once before reading.

    private func cfPrefValue(_ key: String) -> CFPropertyList? {
        CFPreferencesCopyAppValue(key as CFString, AbendrotControl.preferenceDomain as CFString)
    }
    private func cfPrefBool(_ key: String) -> Bool? {
        // CFBoolean and NSNumber both bridge to NSNumber here; `defaults write -bool` and the CLI's
        // CFBoolean write both round-trip through this.
        (cfPrefValue(key) as? NSNumber)?.boolValue
    }
    private func cfPrefInt(_ key: String) -> Int? {
        (cfPrefValue(key) as? NSNumber)?.intValue
    }
    private func cfPrefDouble(_ key: String) -> Double? {
        (cfPrefValue(key) as? NSNumber)?.doubleValue
    }
    private func cfPrefString(_ key: String) -> String? {
        cfPrefValue(key) as? String
    }
    private func cfPrefData(_ key: String) -> Data? {
        cfPrefValue(key) as? Data
    }
    private func cfPrefStringArray(_ key: String) -> [String]? {
        cfPrefValue(key) as? [String]
    }

    // MARK: ── Control surface: apply messages + write snapshot ─

    /// Entry point for a received `settingsChanged` notification, taking the already-decoded message
    /// (decoded off-actor in the observer block). A nil message means no decodable payload was
    /// present — the sender used a raw `defaults write` — so fall back to re-reading the domain.
    /// Factored from the observer so it can be exercised without a live engine.
    func handleControlMessage(_ message: ControlMessage?) {
        if let message {
            applyControlMessage(message)
        } else {
            // No decodable payload → the sender used raw `defaults`. Re-read the domain and
            // converge. This NEVER touches the launch-only stats/onboarding (those stay in
            // `applyPersistedState`'s tail), so a reload can't re-pop onboarding or double-count.
            reloadUserSettingsFromDisk()
            writeControlSnapshot()
        }
    }

    /// Convenience for tests/callers that hold a raw `userInfo` (decodes then dispatches).
    func applyControlMessage(from userInfo: [AnyHashable: Any]?) {
        handleControlMessage(ControlMessage.from(userInfo: userInfo))
    }

    /// Apply a decoded control message through the SAME setters the UI uses (so the engine and the
    /// published `state` converge exactly as a live interaction would). Only record the ack requestID
    /// after at least one valid patch field/action was accepted; a malformed/no-op payload must not
    /// look applied to the CLI just because it reached this process.
    func applyControlMessage(_ message: ControlMessage) {
        var accepted = false
        if let patch = message.patch {
            accepted = apply(patch) || accepted
        }
        if let action = message.action {
            accepted = apply(action) || accepted
        }
        guard accepted else { return }
        lastAppliedRequestID = message.requestID
        writeControlSnapshot()
    }

    /// Apply a settings patch field-by-field. Each present field is validated (defense in depth —
    /// a malformed notification must not bypass the invariants the UI enforces) and routed through
    /// the existing setter with `userInitiated: false` so no tone/tick plays for a programmatic change.
    @discardableResult
    private func apply(_ patch: SettingsPatch) -> Bool {
        var accepted = false
        if let mode = patch.scheduleMode {
            setScheduleMode(mode.toScheduleMode(), userInitiated: false)
            accepted = true
        }
        if let strength = patch.globalWarmthStrength,
           let valid = try? ControlValidation.validatedStrength(strength) {
            setGlobalWarmth(valid)
            accepted = true
        }
        if let kelvin = patch.warmestPointKelvin,
           let valid = try? ControlValidation.validatedKelvin(kelvin) {
            // Enforce the SAME warm-ceiling invariant the cold-launch restore path uses: a warmest
            // point above `ceilingCoolBound` (3400K) neuters warming, so the live control path must
            // clamp to it too (validatedKelvin only guards the full 500…6500 type domain).
            setWarmestPoint(Kelvin(min(valid, Kelvin.ceilingCoolBound.value)))
            accepted = true
        }
        if let revealRaw = patch.revealMode,
           let valid = try? ControlValidation.validatedRevealMode(revealRaw),
           let mode = RevealMode(rawValue: valid) {
            setRevealMode(mode, userInitiated: false)
            accepted = true
        }
        if let apps = patch.excludedApps,
           let validApps = try? ControlValidation.validatedBundleIDs(apps) {
            setExcludedApps(Set(validApps))
            accepted = true
        }
        // Coordinate: an explicit clear wins; otherwise apply a complete, VALIDATED lat+lon pair.
        // Defense in depth — a non-finite/out-of-range value (e.g. 1e308) from a malformed control
        // message would otherwise trap downstream in `approximateTimeZone`'s mired/longitude math.
        if patch.clearUserCoordinate == true {
            setUserCoordinate(nil)
            accepted = true
        } else if let lat = patch.userLatitude, let lon = patch.userLongitude,
                  let coord = try? ControlValidation.validatedCoordinate(lat: lat, lon: lon) {
            setUserCoordinate(.init(latitude: coord.lat, longitude: coord.lon))
            accepted = true
        }
        // Cozy routes through the same temporary full-strength override used by Settings/onboarding.
        // Applied after the raw `warmestPointKelvin` setter so, in the (CLI never sends this) both-set
        // case, the Cozy toggle's ceiling wins. No validation needed — it's a plain Bool.
        if let cozy = patch.cozy {
            setCozy(cozy, userInitiated: false)
            accepted = true
        }
        if patch.clearPause == true {
            applyTimedPause(nil, userInitiated: false)
            accepted = true
        } else if let until = patch.pauseUntil, let kindRaw = patch.pauseKind,
                  let kind = TimedPause.Kind(rawValue: kindRaw),
                  state.isEnabled {
            let pause = TimedPause(until: until, kind: kind)
            if PausePolicy.active(pause, at: Date()) != nil {
                applyTimedPause(pause, userInitiated: false)
                accepted = true
            }
        }
        if let fullscreen = patch.pausesForFullScreen {
            setPausesForFullScreen(fullscreen, userInitiated: false)
            accepted = true
        }
        // Late-night stage: the same setters Settings calls, after the same validators the CLI
        // ran. A bedtime off the offered grid is dropped here, not clamped into something the
        // sender did not ask for.
        if let bedtime = patch.bedtimeMinutes,
           let valid = try? ControlValidation.validatedBedtimeMinutes(bedtime) {
            setBedtime(minutes: valid)
            accepted = true
        }
        if let strength = patch.lateNightWarmthStrength,
           let valid = try? ControlValidation.validatedStrength(strength) {
            setLateNightWarmth(valid)
            accepted = true
        }
        if let ease = patch.lateNightEaseMinutes,
           let valid = try? ControlValidation.validatedEaseMinutes(ease) {
            setLateNightEase(minutes: valid)
            accepted = true
        }
        if let cozy = patch.lateNightCozy {
            setLateNightCozy(cozy, userInitiated: false)
            accepted = true
        }
        if let enabled = patch.lateNightEnabled {
            setLateNightEnabled(enabled, userInitiated: false)
            accepted = true
        }
        // Enabled last so turning warmth off clears a pause set earlier in this same patch.
        if let enabled = patch.isEnabled {
            setEnabled(enabled, userInitiated: false)
            accepted = true
        }
        return accepted
    }

    /// Apply a transient control action. Reveal is live-only (never persisted): begin the peek and
    /// schedule its end after `holdSeconds` (default 3s), superseding any in-flight reveal task.
    @discardableResult
    private func apply(_ action: ControlAction) -> Bool {
        switch action {
        case .reveal(let holdSeconds):
            guard let hold = try? ControlValidation.validatedRevealHold(
                holdSeconds ?? ControlValidation.defaultRevealHoldSeconds
            ) else { return false }
            beginReveal()
            controlRevealTask?.cancel()
            controlRevealTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.endReveal()
                self?.writeControlSnapshot()
            }
            return true
        }
    }

    /// Encode the current state to `~/Library/Application Support/Abendrot/state.json` atomically.
    /// Called every engine state tick and after each accepted control message. Errors are swallowed
    /// quietly — a failed status write must never disrupt warming.
    /// Rate-limited `writeControlSnapshot` for the engine's state stream, which can fire once per
    /// drag frame. Writes immediately when the last write is old enough, otherwise schedules a
    /// single trailing write so the settled state always reaches disk. Direct callers (control-message
    /// acks, launch) keep calling `writeControlSnapshot()` so the CLI's ack stays immediate.
    private func writeControlSnapshotThrottled() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSnapshotWriteAt < Self.snapshotWriteInterval else {
            lastSnapshotWriteAt = now
            writeControlSnapshot()
            return
        }
        guard snapshotTrailingWrite == nil else { return }   // one already queued
        snapshotTrailingWrite = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.snapshotWriteInterval * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.snapshotTrailingWrite = nil
            self.lastSnapshotWriteAt = ProcessInfo.processInfo.systemUptime
            self.writeControlSnapshot()
        }
    }

    func writeControlSnapshot() {
        let info = Bundle.main.infoDictionary
        let snapshot = ControlStateSnapshot(
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "0.0.0",
            appBuild: info?["CFBundleVersion"] as? String ?? "0",
            pid: ProcessInfo.processInfo.processIdentifier,
            appLaunchID: appLaunchID,
            updatedAt: Date(),
            lastAppliedRequestID: lastAppliedRequestID,
            isEnabled: state.isEnabled,
            scheduleMode: ControlScheduleMode(state.scheduleMode),
            isScheduleActiveNow: state.isScheduleActiveNow,
            isRevealing: state.isRevealing,
            globalWarmthStrength: state.globalWarmth.strength,
            globalKelvin: globalKelvin.value,
            warmestPointKelvin: state.warmestPoint.value,
            revealMode: revealMode.rawValue,
            excludedApps: excludedApps.sorted(),
            pauseUntil: state.timedPause?.until,
            pauseKind: state.timedPause?.kind.rawValue,
            pausesForFullScreen: state.pausesForFullScreen,
            lateNight: lateNightSnapshot,
            displays: state.displays.map { display in
                DisplaySnapshot(
                    id: display.id.cgUUID.uuidString,
                    name: display.name,
                    appliedMethod: display.appliedMethod.rawValue,
                    preferredMethod: display.preferredMethod?.rawValue,
                    warmthStrength: display.warmth.strength,
                    warmthOverridden: display.warmthOverridden,
                    isHardwareDDCEnabled: display.isHardwareDDCEnabled,
                    lastError: display.lastError?.message
                )
            }
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            try SecureAtomicFileWriter.write(data, to: ControlStateSnapshot.fileURL())
        } catch {
            // Best-effort: a status-file failure must not affect the user's warming.
        }
    }

    /// Neutral-reset + tear down. Call on app quit.
    func shutdown() async {
        flushWarmingSession()   // capture the in-flight warming time before quitting
        observationTask?.cancel()
        observationTask = nil
        controlRevealTask?.cancel()
        controlRevealTask = nil
        globalWarmthDrain?.cancel()
        globalWarmthDrain = nil
        displayWarmthDrain?.cancel()
        displayWarmthDrain = nil
        #if !APP_STORE
        // Drop any queued trailing write and flush synchronously — the throttle must never be the
        // reason the CLI's `state.json` misses the final state.
        snapshotTrailingWrite?.cancel()
        snapshotTrailingWrite = nil
        writeControlSnapshot()
        controlServer?.stop()
        controlServer = nil
        #endif
        frontmostMonitor?.stop()
        await engine?.shutdown()
        #if !APP_STORE
        try? await NativeColorFilterController.shared.shutdown()
        #endif
    }

    // MARK: ── Global intents ────────────────────────────────────────────────

    func setEnabled(_ enabled: Bool, userInitiated: Bool = true) {
        // Optimistic UI (no spinners): reflect immediately, engine confirms.
        let changed = enabled != state.isEnabled
        if !enabled && state.isEnabled {
            // An explicit off is stronger than a temporary pause, and must not resume later.
            holdPause(nil)
            persistPause(nil)
            Task { await engine?.setTimedPause(nil) }
        }
        state.isEnabled = enabled
        pendingEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.isEnabledKey)
        Task { await engine?.setEnabled(enabled) }
        // Tone only on a real user toggle (not the launch-time restore, which passes userInitiated: false).
        if userInitiated, changed { playSoftConfirmationTone(warming: enabled) }
    }

    func pauseForOneHour() {
        guard state.isEnabled else { return }
        applyTimedPause(PausePolicy.oneHour(from: Date()), userInitiated: true)
    }

    func pauseUntilSunrise() {
        guard state.isEnabled, let until = nextSunriseDate() else { return }
        applyTimedPause(TimedPause(until: until, kind: .untilSunrise), userInitiated: true)
    }

    func resumeTimedPause() {
        applyTimedPause(nil, userInitiated: true)
    }

    func setPausesForFullScreen(_ enabled: Bool, userInitiated: Bool = true) {
        frontmostMonitor?.watchesFullScreen = enabled
        let current = pendingFullScreenPreference ?? state.pausesForFullScreen
        guard enabled != current else { return }
        pendingFullScreenPreference = enabled
        state.pausesForFullScreen = enabled
        UserDefaults.standard.set(enabled, forKey: PreferenceKey.pausesForFullScreen)
        Task { await engine?.setPausesForFullScreen(enabled) }
        if userInitiated { playSoftToggleTone(on: enabled) }
    }

    func setKeepsOtherWindowsWarm(_ enabled: Bool, userInitiated: Bool = true) {
        let current = pendingOtherWindowsPreference ?? state.keepsOtherWindowsWarm
        guard enabled != current else { return }
        pendingOtherWindowsPreference = enabled
        state.keepsOtherWindowsWarm = enabled
        UserDefaults.standard.set(enabled, forKey: PreferenceKey.keepsOtherWindowsWarm)
        Task { await engine?.setKeepsOtherWindowsWarm(enabled) }
        if userInitiated { playSoftToggleTone(on: enabled) }
    }

    func toggleFrontAppExclusion() {
        guard let id = frontAppBundleID, FrontAppPolicy.isSuitable(id) else { return }
        if excludedApps.contains(id) {
            removeExcludedApp(id)
        } else {
            addExcludedApp(id)
        }
    }

    /// Next local sunrise from the same coordinate Sunset mode uses. Nil in polar day or polar night.
    func nextSunriseDate(at date: Date = Date()) -> Date? {
        if let previewSunrise { return previewSunrise }
        let coordinate = userCoordinate ?? TimeZoneCoordinates.current()
        let minute = (date.timeIntervalSince1970 / 60).rounded(.down)
        if let cache = sunriseCache,
           cache.latitude == coordinate.latitude,
           cache.longitude == coordinate.longitude,
           cache.minute == minute {
            return cache.value
        }
        let value = PausePolicy.nextSunrise(
            at: date, latitude: coordinate.latitude, longitude: coordinate.longitude)
        sunriseCache = (coordinate.latitude, coordinate.longitude, minute, value)
        return value
    }

    func noteFrontmostApp(_ bundleID: String?) {
        // The engine ignores the screenshot UI, so the popover keeps naming the app being captured.
        guard bundleID != "com.apple.screencaptureui" else { return }
        if FrontAppPolicy.isSuitable(bundleID) {
            frontAppBundleID = bundleID
            frontAppIsLive = true
        } else {
            frontAppIsLive = false
        }
    }

    private func applyTimedPause(_ pause: TimedPause?, userInitiated: Bool) {
        let active = pause.flatMap { PausePolicy.active($0, at: Date()) }
        holdPause(active)
        persistPause(active)
        Task { await engine?.setTimedPause(active) }
        if userInitiated { playSoftConfirmationTone(warming: active == nil) }
    }

    private func holdPause(_ pause: TimedPause?) {
        pauseHold = (active: true, pause: pause)
        state.timedPause = pause
    }

    private func persistPause(_ pause: TimedPause?) {
        let defaults = UserDefaults.standard
        if let pause {
            defaults.set(pause.until.timeIntervalSince1970, forKey: PreferenceKey.pauseUntil)
            defaults.set(pause.kind.rawValue, forKey: PreferenceKey.pauseKind)
        } else {
            defaults.removeObject(forKey: PreferenceKey.pauseUntil)
            defaults.removeObject(forKey: PreferenceKey.pauseKind)
        }
    }

    private func validatedPersistedPause() -> TimedPause? {
        CFPreferencesAppSynchronize(AbendrotControl.preferenceDomain as CFString)
        guard cfPrefBool(PreferenceKey.isEnabled) == true,
              let until = cfPrefDouble(PreferenceKey.pauseUntil), until.isFinite,
              let kindRaw = cfPrefString(PreferenceKey.pauseKind),
              let kind = TimedPause.Kind(rawValue: kindRaw) else { return nil }
        return PausePolicy.active(
            TimedPause(until: Date(timeIntervalSince1970: until), kind: kind), at: Date())
    }

    private func discardStalePausePreference() {
        let hasKey = cfPrefDouble(PreferenceKey.pauseUntil) != nil || cfPrefString(PreferenceKey.pauseKind) != nil
        guard hasKey, validatedPersistedPause() == nil else { return }
        persistPause(nil)
    }

    /// A pleasant chime when the user toggles warming, if "Soft confirmation tone" is on (General tab;
    /// key owned by that tab's `@AppStorage("softConfirmationTone")`). ON plays the bright system "Glass"
    /// chime; OFF plays the SAME chime at a lower playback rate — a deeper, muted/dampened version of it
    /// (by preference: muted timbre, not quieter). Fresh, retained player each time so overlapping toggles each
    /// finish (a local player would deallocate before its async playback ends).
    private func playSoftConfirmationTone(warming: Bool) {
        guard UserDefaults.standard.bool(forKey: "softConfirmationTone") else { return }
        // ON = the bright Glass chime; OFF = the SAME chime pitched DOWN ~5 semitones — a deeper,
        // dampened version . (AVAudioPlayer.rate only time-stretches — it PRESERVES pitch — so
        // it was imperceptible; a real pitch shift needs the AVAudioUnitTimePitch graph below.)
        confirmationChime?.play(pitchCents: warming ? 0 : -500, volume: 0.7)   // ~0.35 effective vs the 0.5 master
    }

    /// Same Glass cue as the master toggle, just lower and darker for secondary toggles.
    func playSoftToggleTone(on: Bool) {
        guard UserDefaults.standard.bool(forKey: "softConfirmationTone") else { return }
        confirmationChime?.play(pitchCents: on ? -180 : -620, volume: 0.36)
    }

    /// A soft tick when the user switches Schedule mode (Sunset · Manual), gated by the SAME
    /// "Soft confirmation tone" pref as the warming chime (General tab).
    /// Internal (not private) so onboarding can play the same mode tick when its picker is toggled.
    func playSoftModeTone(_ mode: ScheduleMode) {
        guard UserDefaults.standard.bool(forKey: "softConfirmationTone") else { return }
        let cents: Float = ScheduleModeOption(mode) == .alwaysOn ? 700 : 300
        confirmationChime?.play(pitchCents: cents, volume: 0.22)
    }

    /// Flip the popover's advanced panel. Plays the airy swoosh — rising on EXPAND, falling on COLLAPSE
    /// gated by the SAME "Soft confirmation tone" pref as the chimes. The caller wraps this in
    /// `withAnimation` so the panel still animates; the swoosh is just a side effect of the flip.
    func toggleAdvanced() {
        isAdvancedExpanded.toggle()
        guard UserDefaults.standard.bool(forKey: "softConfirmationTone") else { return }
        // ponytail: quiet by ear; tune with the synth knobs in SwooshSound.
        expandSwoosh?.play(opening: isAdvancedExpanded, volume: 0.03)
    }

    /// Internal (not private) so onboarding can play the fire sound when its custom Cozy toggle is flipped.
    func playCozyFireSound(starting: Bool) {
        guard UserDefaults.standard.bool(forKey: "softConfirmationTone") else { return }
        cozyFireSound?.play(starting: starting)
    }


    func setGlobalWarmth(_ strength: Double) {
        let level = WarmthLevel(strength: strength)
        if ScheduleModeOption(state.scheduleMode) == .alwaysOn {
            if state.warmestPoint.value < Kelvin.everydayWarmest.value {
                // Cozy adjustments must not overwrite the normal Manual warmth restored on exit.
                manualCozyWarmth = level
                UserDefaults.standard.set(level.strength, forKey: PreferenceKey.manualCozyWarmthStrength)
            } else {
                manualWarmth = level
                UserDefaults.standard.set(level.strength, forKey: Self.manualWarmthStrengthKey)
            }
        } else {
            sunsetMaximumWarmth = level
            UserDefaults.standard.set(level.strength, forKey: Self.globalWarmthStrengthKey)
        }
        applyActiveWarmth()
    }

    func setSunsetMaximumWarmth(_ strength: Double) {
        let level = WarmthLevel(strength: strength)
        sunsetMaximumWarmth = level
        UserDefaults.standard.set(level.strength, forKey: Self.globalWarmthStrengthKey)
        if ScheduleModeOption(state.scheduleMode) != .alwaysOn {
            applyActiveWarmth()
        }
    }

    private func configuredWarmth(for mode: ScheduleMode) -> WarmthLevel {
        ScheduleModeOption(mode) == .alwaysOn ? manualWarmth : sunsetMaximumWarmth
    }

    private func activeWarmth(for mode: ScheduleMode) -> WarmthLevel {
        guard state.warmestPoint.value < Kelvin.everydayWarmest.value else {
            return configuredWarmth(for: mode)
        }
        return ScheduleModeOption(mode) == .alwaysOn ? manualCozyWarmth : WarmthLevel(strength: 1)
    }

    private func applyActiveWarmth() {
        let level = activeWarmth(for: state.scheduleMode)
        state.globalWarmth = level
        stampWarmthWrite()
        pushWarmthToEngine(level)
    }

    // MARK: ── Late-night stage ──────────────────────────────────────────────

    /// The earliest and latest bedtime the controls offer, as minutes after the evening's
    /// midnight: 8 PM through 4 AM the next morning.
    /// Defined once in the core, so the CLI's validator and these controls cannot drift.
    static let bedtimeRange = LateNightStage.bedtimeRange
    static let bedtimeStep = LateNightStage.bedtimeStep

    /// `bedtimeMinutes` counted from the evening's midnight, so 1 AM is 1500 and the range is
    /// one unbroken span.
    var eveningBedtimeMinutes: Int {
        bedtimeMinutes < 12 * 60 ? bedtimeMinutes + 1440 : bedtimeMinutes
    }

    /// Any minute count → a clock bedtime inside `bedtimeRange`, 0..<1440.
    private static func clampedBedtime(_ minutes: Int) -> Int {
        LateNightStage.clampedBedtime(minutesOfDay: minutes)
    }

    /// The colour the screen reaches at bedtime.
    var lateNightKelvin: Kelvin {
        LateNightSnapshot.targetKelvin(strength: lateNightWarmth.strength, cozy: lateNightCozy)
    }

    /// The colour Sunset mode reaches once the sun is down, before any late-night stage.
    var eveningKelvin: Kelvin {
        activeWarmth(for: ScheduleModeOption.followSunset.toScheduleMode()).kelvin(warmestPoint: state.warmestPoint)
    }

    private var lateNightStage: LateNightStage? {
        lateNightEnabled
            ? LateNightStage(bedtimeMinutes: bedtimeMinutes, target: lateNightKelvin, easeMinutes: lateNightEaseMinutes)
            : nil
    }

    /// The stage as `abendrot status --json` reports it. `phase` is read off the schedule's own
    /// maths for this instant (`ScheduleResolver.lateNightPhase`), never off a Kelvin comparison:
    /// a screen cooling at sunrise is between the same two colours as one easing in.
    var lateNightSnapshot: LateNightSnapshot {
        LateNightSnapshot(
            enabled: lateNightEnabled, bedtimeMinutes: bedtimeMinutes,
            warmthStrength: lateNightWarmth.strength, cozy: lateNightCozy,
            easeMinutes: lateNightEaseMinutes, phase: lateNightPhase(at: Date()).rawValue
        )
    }

    /// What the stage is doing to the screen at `date`. The engine's published state says whether
    /// the stage is running at all (a resolved Kelvin exists only in Sunset mode with the stage
    /// contributing) and whether the screen is held neutral over it; the schedule says the rest.
    func lateNightPhase(at date: Date, calendar: Calendar = .current) -> LateNightPhase {
        guard let stage = lateNightStage else { return .inactive }
        let coordinate = userCoordinate ?? TimeZoneCoordinates.current()
        let schedule = ScheduleResolver.lateNightPhase(
            at: date, latitude: coordinate.latitude, longitude: coordinate.longitude,
            configuredWarmth: activeWarmth(for: ScheduleModeOption.followSunset.toScheduleMode()),
            warmestPoint: state.warmestPoint, lateNight: stage, calendar: calendar
        )
        return schedule.reported(
            stageRunning: state.isEnabled && state.resolvedKelvin != nil,
            screenHeldNeutral: state.timedPause != nil || state.isFullScreenPauseActive || state.isRevealing
        )
    }

    func setLateNightEnabled(_ enabled: Bool, userInitiated: Bool = true) {
        guard enabled != lateNightEnabled else { return }
        lateNightEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: PreferenceKey.lateNightEnabled)
        pushLateNightStageToEngine()
        if userInitiated { playSoftToggleTone(on: enabled) }
    }

    /// Takes minutes on either scale: a clock time, or counted past the evening's midnight.
    func setBedtime(minutes: Int) {
        let clamped = Self.clampedBedtime(minutes)
        guard clamped != bedtimeMinutes else { return }
        bedtimeMinutes = clamped
        UserDefaults.standard.set(clamped, forKey: PreferenceKey.bedtimeMinutes)
        pushLateNightStageToEngine()
    }

    func setLateNightWarmth(_ strength: Double) {
        let level = WarmthLevel(strength: strength)
        guard level != lateNightWarmth else { return }
        lateNightWarmth = level
        UserDefaults.standard.set(level.strength, forKey: PreferenceKey.lateNightWarmthStrength)
        pushLateNightStageToEngine()
    }

    func setLateNightCozy(_ on: Bool, userInitiated: Bool = true) {
        guard on != lateNightCozy else { return }
        lateNightCozy = on
        UserDefaults.standard.set(on, forKey: PreferenceKey.lateNightCozy)
        pushLateNightStageToEngine()
        if userInitiated { playSoftToggleTone(on: on) }
    }

    /// Takes any minute count and keeps the nearest length the controls offer.
    func setLateNightEase(minutes: Int) {
        let allowed = LateNightStage.nearestEaseMinutes(to: minutes)
        guard allowed != lateNightEaseMinutes else { return }
        lateNightEaseMinutes = allowed
        UserDefaults.standard.set(allowed, forKey: PreferenceKey.lateNightEaseMinutes)
        pushLateNightStageToEngine()
    }

    #if DEBUG
    /// Seed the stage on a preview model. Nothing is persisted and no engine is told.
    func previewLateNight(
        bedtimeMinutes: Int, strength: Double = 1, cozy: Bool = false,
        easeMinutes: Int = LateNightStage.defaultEaseMinutes
    ) {
        lateNightEnabled = true
        self.bedtimeMinutes = Self.clampedBedtime(bedtimeMinutes)
        lateNightWarmth = WarmthLevel(strength: strength)
        lateNightCozy = cozy
        lateNightEaseMinutes = LateNightStage.nearestEaseMinutes(to: easeMinutes)
    }
    #endif

    /// The Mac's own clock, which bedtime follows and the night is drawn on.
    var nightClock: Calendar {
        var calendar = Calendar.current
        if let zone = previewNight?.zone { calendar.timeZone = zone }
        return calendar
    }

    /// True when the Sunset location keeps a different clock from this Mac (a far-away city is
    /// pinned): its sunset then reads differently here than in the Location readout.
    var sunsetLocationKeepsAnotherClock: Bool {
        let now = previewNight?.now ?? Date()
        return sunsetLocationTimeZone.secondsFromGMT(for: now) != nightClock.timeZone.secondsFromGMT(for: now)
    }

    /// One sample every five minutes, noon to noon: fine enough that a 15-minute ease is drawn
    /// as the 15 minutes it is.
    static let nightTimelineSampleCount = 289

    /// Tonight laid out for the Settings anchors strip, from the same resolver the engine runs.
    /// Cached: the strip redraws on every publish, and a timeline is a few thousand solar evaluations.
    var nightTimeline: NightTimeline {
        let coordinate = userCoordinate ?? TimeZoneCoordinates.current()
        let evening = activeWarmth(for: ScheduleModeOption.followSunset.toScheduleMode())
        let now = previewNight?.now ?? Date()
        let clock = nightClock
        let key = NightTimelineKey(
            latitude: coordinate.latitude, longitude: coordinate.longitude,
            evening: evening, warmestPoint: state.warmestPoint, stage: lateNightStage,
            tenMinutes: Int(now.timeIntervalSince1970 / 600),
            clockOffset: clock.timeZone.secondsFromGMT(for: now)
        )
        if let cached = nightTimelineCache, cached.key == key { return cached.value }
        let value = ScheduleResolver.nightTimeline(
            containing: now, latitude: coordinate.latitude, longitude: coordinate.longitude,
            configuredWarmth: evening, warmestPoint: state.warmestPoint, lateNight: lateNightStage,
            calendar: clock, sampleCount: Self.nightTimelineSampleCount
        )
        nightTimelineCache = (key, value)
        return value
    }

    func setScheduleMode(_ mode: ScheduleMode, userInitiated: Bool = true) {
        // Compare at the UI grain (Sunset · Manual): the dormant cases (.solar/.custom/...) all read
        // as Sunset, so re-selecting one is not a user-visible change and must not tick.
        let changed = ScheduleModeOption(mode) != ScheduleModeOption(state.scheduleMode)
        if changed { pendingScheduleMode = ScheduleModeOption(mode) }
        state.scheduleMode = mode
        state.globalWarmth = activeWarmth(for: mode)
        // ScheduleMode carries associated values (.solar/.custom) → encode as Codable JSON,
        // not a bare string.
        if let data = try? JSONEncoder().encode(mode) {
            UserDefaults.standard.set(data, forKey: Self.scheduleModeKey)
        }
        let level = state.globalWarmth
        Task {
            await engine?.setScheduleMode(mode)
            await engine?.setWarmth(level)
        }
        // Tick only on a real user-initiated switch (not the launch-time restore, userInitiated: false).
        if userInitiated, changed { playSoftModeTone(mode) }
    }

    // MARK: ── Persistence ───────────────────────────────────────────
    //
    // User-facing engine state that must survive relaunch. `warmestPoint` already
    // persisted (the hybrid expanded-range pick); this extends the same pattern to the
    // master toggle, the nightly warmth, and the schedule mode so the app reopens exactly
    // as the user left it instead of resetting to disabled / off / follow-Night-Shift every
    // launch (a major "it worked then broke" contributor — Session-5 RESULTS).
    //
    // Each value is written in its setter and restored once in `start()` *after*
    // `engine.start()` by replaying that same setter, so the engine and the published
    // `state` converge through the path a live interaction would take. Reads use
    // `object(forKey:)` (NOT `bool`/`double`, which collapse "never saved" into false/0.0)
    // so a fresh install keeps the engine's defaults — notably the 0.7 out-of-box warmth,
    // which a `double(forKey:)` miss would silently clobber to 0.0.
    // The CLI control-surface keys are sourced from the shared `PreferenceKey` (AbendrotControl) so
    // the app and the `abendrot` CLI can never drift on a key string. The `*Key` names are kept so
    // the rest of AppModel is untouched — only the right-hand side now points at the shared constant.
    static let warmestPointKey = PreferenceKey.warmestPointKelvin
    static let isEnabledKey = PreferenceKey.isEnabled
    static let globalWarmthStrengthKey = PreferenceKey.globalWarmthStrength
    static let manualWarmthStrengthKey = PreferenceKey.manualWarmthStrength
    static let scheduleModeKey = PreferenceKey.scheduleMode
    static let revealModeKey = PreferenceKey.revealMode
    static let excludedAppsKey = PreferenceKey.excludedApps
    static let userLatitudeKey = PreferenceKey.userLatitude
    static let userLongitudeKey = PreferenceKey.userLongitude
    static let displaySettingsKey = PreferenceKey.displaySettings
    // Stats + onboarding keys stay local — they are NOT part of the CLI control surface.
    static let warmedSecondsKey = "stats.warmedSeconds"
    static let warmSunsetCountKey = "stats.warmSunsetCount"
    static let lastWarmSunsetDayKey = "stats.lastWarmSunsetDay"
    static let statsEnabledKey = "stats.enabled"
    static let hasCompletedOnboardingKey = "hasCompletedOnboarding"

    func setWarmestPoint(_ kelvin: Kelvin) {
        // Optimistic UI so the Kelvin readout updates immediately, then persist + tell the engine.
        state.warmestPoint = kelvin
        UserDefaults.standard.set(kelvin.value, forKey: Self.warmestPointKey)
        Task { await engine?.setWarmestPoint(kelvin) }
    }

    /// Cozy mode — the master "expanded warmth" toggle, in ONE place so the Settings card, onboarding,
    /// and the `abendrot cozy on|off` CLI all share this exact path (UI and CLI can never disagree).
    ///
    /// Cozy starts at full strength, with an adjustable Manual level kept separate from normal warmth.
    /// ON leaves the saved Sunset maximum and Manual warmth intact. OFF restores the active mode's saved warmth
    /// at the everyday 1900K ceiling. Warmth + ceiling move atomically so the display never sees an
    /// intermediate curve.
    func setCozy(_ on: Bool, userInitiated: Bool = true) {
        let changed = on != (state.warmestPoint.value < Kelvin.everydayWarmest.value)
        if on && changed {
            manualCozyWarmth = WarmthLevel(strength: 1)
            UserDefaults.standard.set(1.0, forKey: PreferenceKey.manualCozyWarmthStrength)
        }
        let warmestPoint = on ? Kelvin.warmestSupported : Kelvin.everydayWarmest
        state.warmestPoint = warmestPoint
        let level = activeWarmth(for: state.scheduleMode)
        state.globalWarmth = level
        stampWarmthWrite()
        UserDefaults.standard.set(warmestPoint.value, forKey: Self.warmestPointKey)
        Task { await engine?.setWarmth(level, warmestPoint: warmestPoint) }
        if userInitiated, changed { playCozyFireSound(starting: on) }
    }

    // MARK: ── Reveal True Color ─────────────────────────────────────────────

    func beginReveal() {
        state.isRevealing = true
        Task { await engine?.beginReveal() }
    }

    func endReveal() {
        state.isRevealing = false
        Task { await engine?.endReveal() }
    }

    /// Switch the reveal behaviour between hold and toggle. `HotkeyService.mode` already honours
    /// this live in `handleKeyDown/Up`; this surfaces + persists the choice. The service call is a
    /// no-op in previews (no live hotkey), but the observed `revealMode` still updates so the picker
    /// tracks the selection.
    func setRevealMode(_ mode: RevealMode, userInitiated: Bool = true) {
        let changed = mode != revealMode
        revealMode = mode
        hotkeyService?.mode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.revealModeKey)
        if userInitiated, changed { playSoftToggleTone(on: mode == .toggle) }
    }

    // MARK: ── Per-display intents ───────────────────────────────────────────

    func setWarmth(_ strength: Double, for id: DisplayIdentity) {
        let level = WarmthLevel(strength: strength)
        if let i = state.displays.firstIndex(where: { $0.id == id }) {
            state.displays[i].warmth = level
            state.displays[i].warmthOverridden = true   // setting a per-display value IS the override
            rememberDisplaySettings(state.displays[i])
        }
        stampWarmthWrite(display: id)
        pushWarmthToEngine(level, for: id)
    }

    /// Enable/disable a display's "Custom warmth" override. Off → the display follows the global
    /// warmth; on → it keeps its own value (seeded to the current global by the engine).
    func setWarmthOverride(_ enabled: Bool, for id: DisplayIdentity, userInitiated: Bool = true) {
        var changed = false
        if let i = state.displays.firstIndex(where: { $0.id == id }) {
            changed = state.displays[i].warmthOverridden != enabled
            state.displays[i].warmthOverridden = enabled
            if enabled {
                state.displays[i].warmth = state.globalWarmth
            }
            rememberDisplaySettings(state.displays[i])
        }
        Task { await engine?.setWarmthOverride(enabled, for: id) }
        if userInitiated, changed { playSoftToggleTone(on: enabled) }
    }

    func setPreferredMethod(_ method: DisplayMethod?, for id: DisplayIdentity) {
        if let i = state.displays.firstIndex(where: { $0.id == id }) {
            // Reflect the user's *choice* immediately so the method picker tracks taps without lag.
            // The engine re-resolves and republishes the actually-applied method (which can differ
            // if the chosen layer isn't usable). nil = automatic best-available.
            state.displays[i].preferredMethod = method
            rememberDisplaySettings(state.displays[i])
        }
        Task { await engine?.setPreferredMethod(method, for: id) }
    }

    func setHardwareDDCEnabled(_ enabled: Bool, for id: DisplayIdentity, userInitiated: Bool = true) {
        var changed = false
        if let i = state.displays.firstIndex(where: { $0.id == id }) {
            changed = state.displays[i].isHardwareDDCEnabled != enabled
            state.displays[i].isHardwareDDCEnabled = enabled
            rememberDisplaySettings(state.displays[i])
        }
        Task { await engine?.setHardwareDDCEnabled(enabled, for: id) }
        if userInitiated, changed { playSoftToggleTone(on: enabled) }
    }

    private func applyPersistedDisplaySettingsToCurrentRows() {
        applyPersistedDisplaySettings(to: &state, pushToEngine: true)
    }

    private func applyPersistedDisplaySettings(to next: inout WarmthState, pushToEngine: Bool) {
        for index in next.displays.indices {
            let id = next.displays[index].id
            guard let saved = persistedDisplaySettings[id.persistentKey] else { continue }
            let original = next.displays[index]
            next.displays[index].warmth = saved.warmth
            next.displays[index].warmthOverridden = saved.warmthOverridden
            next.displays[index].isHardwareDDCEnabled = saved.isHardwareDDCEnabled
            next.displays[index].preferredMethod = saved.preferredMethod
            guard pushToEngine, next.displays[index] != original else { continue }
            let display = next.displays[index]
            Task {
                await engine?.setDisplaySettings(
                    warmth: display.warmth,
                    warmthOverridden: display.warmthOverridden,
                    isHardwareDDCEnabled: display.isHardwareDDCEnabled,
                    preferredMethod: display.preferredMethod,
                    for: id
                )
            }
        }
    }

    private func rememberDisplaySettings(_ display: DisplayState) {
        persistedDisplaySettings[display.id.persistentKey] = DisplaySettingsPreference(
            warmth: display.warmth,
            warmthOverridden: display.warmthOverridden,
            isHardwareDDCEnabled: display.isHardwareDDCEnabled,
            preferredMethod: display.preferredMethod
        )
        persistDisplaySettings()
    }

    private func persistDisplaySettings() {
        let sanitized = ControlValidation.normalizedPersistedDisplaySettings(persistedDisplaySettings)
        persistedDisplaySettings = sanitized
        guard let data = try? JSONEncoder().encode(sanitized) else { return }
        UserDefaults.standard.set(data, forKey: Self.displaySettingsKey)
    }

    func setExcludedApps(_ bundleIDs: Set<String>) {
        excludedApps = bundleIDs
        // Persist a sorted [String] (stable, plist-native) so the set survives relaunch.
        UserDefaults.standard.set(bundleIDs.sorted(), forKey: Self.excludedAppsKey)
        Task { await engine?.setExcludedApps(bundleIDs) }
    }

    func setUserCoordinate(_ coordinate: TimeZoneCoordinates.Coordinate?) {
        userCoordinate = coordinate
        let defaults = UserDefaults.standard
        if let c = coordinate {
            defaults.set(c.latitude, forKey: Self.userLatitudeKey)
            defaults.set(c.longitude, forKey: Self.userLongitudeKey)
        } else {
            defaults.removeObject(forKey: Self.userLatitudeKey)
            defaults.removeObject(forKey: Self.userLongitudeKey)
        }
        Task { await engine?.setUserCoordinate(coordinate) }
    }

    /// "h:mm a" formatter for the sunset readout, built once (DateFormatter is expensive to create).
    private static let sunsetReadoutFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        formatter.timeZone = .current
        return formatter
    }()

    /// Live "Today's sunset ≈ h:mm a" for the chosen (or auto) location — zero permission, zero network
    /// (time-zone coordinates). Shared by Settings → Schedule and onboarding so the picked city feels real.
    /// The Sunset location's clock: Auto = the system zone; a picked city = its real IANA zone
    /// (looked up from the city). Longitude zone is only a last-ditch fallback.
    private var sunsetLocationTimeZone: TimeZone {
        guard let coordinate = userCoordinate else { return previewNight?.zone ?? .current }
        if let city = MajorCities.all.first(where: { $0.coordinate == coordinate }),
           let cityZone = TimeZone(identifier: city.timeZone) {
            return cityZone
        }
        return TimeZoneCoordinates.approximateTimeZone(forLongitude: coordinate.longitude) ?? .current
    }

    var todaysSunsetReadout: String {
        let coordinate = userCoordinate ?? TimeZoneCoordinates.current()
        guard let sunset = ScheduleResolver.sunsetTime(forCoordinate: coordinate, on: Date()) else {
            return "Today's sunset: —"
        }
        // The sunset prints in the location's own clock with a proper DST-aware abbreviation
        // (PST/PDT, EST/EDT). Mutating the shared formatter is safe: AppModel is @MainActor.
        let zone = sunsetLocationTimeZone
        let formatter = Self.sunsetReadoutFormatter
        formatter.timeZone = zone
        // Show a real, named abbreviation ("EDT", "PDT") but NOT a bare "GMT-5" offset — a picked city's
        // longitude-derived zone has no place name, and the city name is already in the field .
        let time = formatter.string(from: sunset)
        if let abbr = zone.abbreviation(for: sunset), !abbr.hasPrefix("GMT") {
            return "Today's sunset ≈ \(time) \(abbr)"
        }
        return "Today's sunset ≈ \(time)"
    }

    /// Add one bundle id to the exclusion set (Advanced → Excluded apps "Add app…").
    func addExcludedApp(_ id: String) { setExcludedApps(excludedApps.union([id])) }

    /// Remove one bundle id from the exclusion set (the row's ✕ button).
    func removeExcludedApp(_ id: String) { setExcludedApps(excludedApps.subtracting([id])) }

    // MARK: ── Safety ────────────────────────────────────────────────────────

    func restoreAllDisplays() {
        Task { await engine?.restoreAllDisplays() }
    }

    // MARK: ── Statistics (local-only) ───────────────────────────────────────

    /// Live total warmed time = the persisted base + any in-flight period's elapsed.
    var totalWarmedSeconds: Double {
        warmedSecondsBase + (warmingStartedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0)
    }

    /// `totalWarmedSeconds` rendered as "2d 17h 41m", dropping leading-zero top units and seconds.
    /// Shared by the Statistics tab and the About window so the two read the same.
    var warmedDurationString: String {
        let s = max(0, Int(totalWarmedSeconds))
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        var parts: [String] = []
        if d > 0 { parts.append("\(d)d") }
        if h > 0 || d > 0 { parts.append("\(h)h") }
        parts.append("\(m)m")
        return parts.joined(separator: " ")
    }

    func setStatsEnabled(_ on: Bool, userInitiated: Bool = true) {
        let changed = on != statsEnabled
        statsEnabled = on
        UserDefaults.standard.set(on, forKey: Self.statsEnabledKey)
        updateWarmingStats()   // off → closes any open session; on → resumes if currently warming
        if userInitiated, changed { playSoftToggleTone(on: on) }
    }

    func resetStatistics() {
        flushWarmingSession()  // close the open warming run cleanly first
        warmedSecondsBase = 0
        warmSunsetCount = 0
        // Mark today's sunset as already accounted-for so a reset done in the EVENING reads 0, not 1:
        // updateWarmingStats() below would otherwise immediately re-count today. Next count = tomorrow.
        lastWarmSunsetDay = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        warmingStartedAt = nil
        persistStats()
        updateWarmingStats()   // re-open the warming run immediately if still warming
    }

    /// Edge-detect actual warming on each state tick and accrue time (only while `statsEnabled`).
    /// Accrues incrementally each tick so an unclean exit loses at most the un-flushed tail.
    // ponytail: best-effort local stats — steady warming emits no state ticks, so a crash can lose the
    // current run's un-flushed time; add a periodic flush timer only if that ever matters.
    private func updateWarmingStats() {
        updateWarmSunsetCount()
        // "Actively warming" = enabled, the schedule says warm NOW, and not mid-reveal. NOT merely
        // "enabled with strength > 0", which is also true in daytime Sunset mode (the solar ramp applies
        // 0 while the schedule is inactive) and would over-count the daylight hours.
        let warmingNow = statsEnabled && state.isEnabled && state.isScheduleActiveNow && !state.isRevealing && state.timedPause == nil
        let now = Date()
        if warmingNow {
            if let start = warmingStartedAt {
                warmedSecondsBase += max(0, now.timeIntervalSince(start))   // accrue since last tick
                warmingStartedAt = now
            } else {
                warmingStartedAt = now                                      // begin a new warming run
            }
            persistStats()
        } else if let start = warmingStartedAt {
            warmedSecondsBase += max(0, now.timeIntervalSince(start))       // close the run
            warmingStartedAt = nil
            persistStats()
        }
    }

    /// Count one "warm sunset" per local day: the user is in Sunset mode + enabled and today's real
    /// sunset has passed. The dayKey guard makes the (1440-sample) sunset scan run ~once/day.
    private func updateWarmSunsetCount() {
        guard statsEnabled, state.isEnabled,
              ScheduleModeOption(state.scheduleMode) == .followSunset else { return }
        let cal = Calendar.current
        let dayKey = cal.startOfDay(for: Date()).timeIntervalSince1970
        guard lastWarmSunsetDay != dayKey else { return }
        let coord = userCoordinate ?? TimeZoneCoordinates.current()
        guard let sunset = ScheduleResolver.sunsetTime(forCoordinate: coord, on: Date()),
              Date() >= sunset else { return }
        warmSunsetCount += 1
        lastWarmSunsetDay = dayKey
        persistStats()
    }

    private func flushWarmingSession() {
        guard let start = warmingStartedAt else { return }
        warmedSecondsBase += max(0, Date().timeIntervalSince(start))
        warmingStartedAt = nil
        persistStats()
    }

    private func persistStats() {
        let d = UserDefaults.standard
        d.set(warmedSecondsBase, forKey: Self.warmedSecondsKey)
        d.set(warmSunsetCount, forKey: Self.warmSunsetCountKey)
        d.set(lastWarmSunsetDay, forKey: Self.lastWarmSunsetDayKey)
    }

    // MARK: ── Derived display helpers ───────────────────────────────────────

    /// The current global Kelvin readout, derived from strength + the *actual* warmest point the
    /// engine is using (published in `state`). Previously hardcoded 2700K, which made the readout
    /// disagree with the applied warmth — fixed so the number never lies.
    var globalKelvin: Kelvin {
        state.globalWarmth.kelvin(warmestPoint: state.warmestPoint)
    }

    /// The Kelvin the engine is ACTUALLY applying right now (the ramped target), vs `globalKelvin`
    /// which is the configured peak. Equal in Always-on; in Sunset it tracks the time-of-day ramp
    /// (neutral by day → peak by night). Drives the live, locked popover readout.
    var liveKelvin: Kelvin {
        // The late-night stage resolves a Kelvin the strength curve cannot express.
        state.appliedKelvin
    }

    /// In Sunset mode the popover warmth slider is LOCKED: warmth is set automatically by time of
    /// day, so the menu-bar control shows the live value read-only and points to Settings for the
    /// maximum. (Always-on keeps the slider editable; off hides it.)
    var isWarmthLockedInSunset: Bool {
        state.isEnabled && ScheduleModeOption(state.scheduleMode) == .followSunset
    }

    /// True when the screen is actually being warmed right now — drives the menu-bar icon's amber
    /// "active" state. Mirrors the `warmingNow` stats signal (minus the analytics-only `statsEnabled`
    /// gate): enabled, the schedule says warm now, and not mid-reveal.
    var isWarmingActive: Bool {
        state.isEnabled && state.isScheduleActiveNow && !state.isRevealing && state.timedPause == nil
    }

    /// The standing pause holding every screen neutral, so the popover does not show a warmth it is
    /// not applying (#40). Nil while any screen is warm.
    var standingHold: PausePolicy.StandingHold? {
        let displays = state.displays
        let frontAppPaused = frontAppIsLive && frontAppBundleID.map { excludedApps.contains($0) } == true
        return PausePolicy.standingHold(
            warmingNow: isWarmingActive,
            everyScreenNeutral: !displays.isEmpty && displays.allSatisfy { $0.appliedMethod == .off },
            frontAppPaused: frontAppPaused,
            frontAppHeldByFullScreen: state.pausesForFullScreen && state.isFrontAppFullScreenPaused
        )
    }

    // MARK: ── Incompatibility ("can only be tinted") detection — ──────────

    /// Whether Abendrot currently falls back to Screen tint: gamma and color filters are unsupported or unverified
    /// (or advanced methods are off) and hardware control is unavailable. This is app capability,
    /// not a claim about the Mac's physical limits. Shared by the popover and per-display rows.
    func isTintOnly(_ display: DisplayState) -> Bool {
        let priv = state.privateAPIsEnabled
        let gammaPossible = priv && display.capabilities.gamma.isSupported
        let colorFilterPossible = priv && display.capabilities.colorFilter.isSupported
        let ddcPossible = priv && display.capabilities.hardware.isSupported
        return !(gammaPossible || colorFilterPossible || ddcPossible)
    }
}

// MARK: - NightTimelineKey

/// Everything the night timeline depends on. The time bucket only has to notice solar noon passing.
private struct NightTimelineKey: Equatable {
    let latitude: Double
    let longitude: Double
    let evening: WarmthLevel
    let warmestPoint: Kelvin
    let stage: LateNightStage?
    let tenMinutes: Int
    let clockOffset: Int
}

// MARK: - Capability

extension Capability {
    /// True when this capability is `.supported`. Shared by `AppModel.isTintOnly` and the Settings →
    /// Displays method/warning logic so the "can this display be truly warmed?" test reads one way.
    var isSupported: Bool {
        if case .supported = self { return true }
        return false
    }
}

// MARK: - Kelvin display rounding

extension Kelvin {
    /// Display-only: rounded to the nearest 10K so readouts read cleanly (e.g. 2826K → 2830K). The engine
    /// keeps the exact `value` (persistence, schedule, gamma math all use it); this only changes what the
    /// UI shows — and it stops the readout jittering by 1s as the slider drags. (Founder.)
    var displayValue: Int { ((value + 5) / 10) * 10 }
}
