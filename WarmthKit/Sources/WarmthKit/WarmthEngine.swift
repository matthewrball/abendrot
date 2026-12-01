import Foundation
import CoreGraphics
import WarmthCore
import DisplayServices
import OverlayRenderer
import Logging

// MARK: - WarmthEngine

/// The public actor the app drives. The only WarmthKit type the app constructs.
///
/// Holds the three warmth layers behind the `WarmthBackend` protocol (overlay default, DDC
/// opt-in, gamma capability-classified) and publishes `WarmthState` through an `AsyncStream`.
/// Internals are minimal/TODO for this scaffold milestone; the public surface is complete and
/// actor/Sendable-correct under Swift 6 strict concurrency.
public actor WarmthEngine {

    // MARK: Stored configuration & state

    private let configuration: EngineConfiguration
    private var box: WarmthStateBox

    // MARK: Backends (behind the protocol)

    private let overlay: any WarmthBackend
    private let gamma: any WarmthBackend
    private let colorFilter: any WarmthBackend
    /// Direct-download only: warms a display around an excluded app's windows. No-op elsewhere.
    private let windowFilter: any WarmthBackend
    private let ddc: any WarmthBackend
    private let registry: DisplayRegistry
    private let nightShiftFollower: any NightShiftStateFollowing

    /// Persisted DDC native-state snapshot + write-ahead dirty flag, shared with the DDC transport
    /// so launch-time recovery (engine-driven) and native-gain restore (transport-driven) read the
    /// same record. Crash/exit handlers can't reliably do async DDC, so recovery is driven
    /// from this store on the next `start()`, not from teardown hooks (invariant 7).
    private let snapshotStore: any WarmthSnapshotStore

    /// Test-only fixed display list. When non-nil the engine is in test mode: it enumerates these
    /// identities instead of the live CoreGraphics registry, and does NOT start the real system
    /// observers (hotplug is driven by `simulateReconfiguration(present:)`).
    private var injectedDisplays: [DisplayIdentity]?

    /// Display keys a PRIOR run left warmed (read from `snapshotStore` at launch). Each is restored
    /// to native BEFORE this run applies anything, then drained so it can't re-fire mid-session.
    private var staleKeys: Set<String> = []

    /// Displays (by `persistentKey`) whose gamma table the neutral branch of `applyCurrentState`
    /// has reset and not written since. Resets made elsewhere are not recorded, which only costs
    /// one extra reset.
    /// The gamma reset restores every display, so a display that stays neutral must not repeat it
    /// on each pass: every repeat blanks its neighbours' ramps until they are rewritten.
    private var gammaNeutralKeys: Set<String> = []
    /// Set by the wake / hotplug reasserts: the system may rewrite gamma tables around those, so
    /// the next pass resets neutral displays again instead of trusting `gammaNeutralKeys`.
    private var gammaNeutralKeysAreStale = false

    /// Per-display user settings retained by STABLE identity even while a display is disconnected,
    /// so warmth / DDC opt-in / layer override survive an unplug→replug (stable identity,
    /// re-applies per-display state). Keyed by `persistentKey`.
    private var rememberedSettings: [String: RememberedDisplaySettings] = [:]

    private struct RememberedDisplaySettings {
        var warmth: WarmthLevel
        var warmthOverridden: Bool
        var isHardwareDDCEnabled: Bool
        var preferredMethod: DisplayMethod?
    }

    // MARK: System layers (hotplug / wake re-baseline)

    /// Hotplug / mode-change observer (CoreGraphics reconfiguration callback).
    private let reconfigurationObserver: DisplayReconfigurationObserver
    /// System-wake observer (NSWorkspace) — main-actor, owned by the umbrella.
    private let wakeObserver: SystemWakeObserver
    /// The long-lived task that coalesces reconfiguration + wake bursts and re-baselines once
    /// per quiet window. Cancelled in `shutdown()`.
    private var rebaselineTask: Task<Void, Never>?

    /// Low-frequency timer that advances the Sunset-mode ramp. Night Shift change / wake / hotplug
    /// all trigger `reapply`, but with Night Shift OFF (the common case for an app that replaces it)
    /// there are no notifications, so time-varying schedules need their own tick. Static schedules
    /// return before touching a backend.
    private var rampTask: Task<Void, Never>?
    /// Fires at a timed pause's absolute end so Manual mode does not wait for the sunset ramp tick.
    private var pauseTask: Task<Void, Never>?
    private let rampTickInterval: TimeInterval = 60

    /// Short post-launch / wake / reconfiguration re-assert burst. Some panels (notably the built-in,
    /// whose gamma macOS rewrites as True Tone / auto-brightness / Night Shift settle, and displays that
    /// enumerate a beat late) come up un-warmed and would otherwise wait up to a full 60s ramp tick to be
    /// re-asserted. The burst re-applies at ~1/3/6/12s without resetting an already-active backend.
    private var catchUpTask: Task<Void, Never>?
    /// Backend calls suspend the actor; serialize writes so a newer Off/Reveal finishes last.
    private var applyTask: Task<Void, Never>?
    private var isShuttingDown = false
    /// Debounce policy (the timing arithmetic is pure / unit-tested in `ReconfigurationDebounce`).
    private let rebaselineDebounceWindow: TimeInterval = 0.4

    // MARK: Observation

    /// One continuation per active `stateUpdates()` subscriber.
    private var continuations: [UUID: AsyncStream<WarmthState>.Continuation] = [:]

    private let logger = Logger(label: "com.abendrot.WarmthKit.WarmthEngine")

    // MARK: Init

    public init(configuration: EngineConfiguration) {
        let store = NoopWarmthSnapshotStore()
        self.init(
            configuration: configuration,
            overlay: OverlayBackend(),
            gamma: GammaBackend(),
            colorFilter: NoopBackend(method: .colorFilter),
            ddc: NoopBackend(method: .hardware),
            snapshotStore: store,
            nightShiftFollower: NoopNightShiftFollower(),
            injectedDisplays: nil
        )
    }

    /// Designated initializer with injectable layers + snapshot store. Internal so it does not
    /// widen the frozen public surface; the public `init(configuration:)` delegates here with
    /// production defaults, and `test(...)` uses it to inject fakes for the failure-injection suite
    /// neither changes the contract.
    package init(
        configuration: EngineConfiguration,
        overlay: any WarmthBackend,
        gamma: any WarmthBackend,
        colorFilter: any WarmthBackend,
        ddc: any WarmthBackend,
        windowFilter: any WarmthBackend = NoopBackend(method: .windowFilter),
        snapshotStore: any WarmthSnapshotStore,
        nightShiftFollower: any NightShiftStateFollowing,
        injectedDisplays: [DisplayIdentity]?
    ) {
        self.configuration = configuration
        self.overlay = overlay
        self.gamma = gamma
        self.colorFilter = colorFilter
        self.windowFilter = windowFilter
        self.ddc = ddc
        self.snapshotStore = snapshotStore
        self.registry = DisplayRegistry()
        self.nightShiftFollower = nightShiftFollower
        self.reconfigurationObserver = DisplayReconfigurationObserver()
        self.wakeObserver = SystemWakeObserver()
        self.injectedDisplays = injectedDisplays
        self.box = WarmthStateBox(
            value: WarmthState(
                isEnabled: false,
                scheduleMode: configuration.defaultScheduleMode,
                // A sensible non-zero default so flipping the master toggle visibly warms even
                // before the user touches the slider. With the everyday warmest point at 1900K
                // (blue fully removed), strength 0.7 lands at ~2412K — a warm, clearly-warm-but-
                // readable evening white (between incandescent and candle), and it matches the
                // onboarding preview's default. The deep extreme toward pure red is opt-in only via
                // the expanded-range control.
                globalWarmth: WarmthLevel(strength: 0.7),
                warmestPoint: configuration.defaultWarmestPoint,
                privateAPIsEnabled: configuration.startWithPrivateAPIsEnabled
            )
        )
    }

    /// Test factory for the failure-injection suite. Picks backends by `method` (filling absent
    /// layers with a neutral no-op), injects a snapshot store and a fixed display list, and runs in
    /// test mode (no real system observers). Internal — not part of the public surface.
    static func test(
        configuration: EngineConfiguration = EngineConfiguration(),
        backends: [any WarmthBackend],
        store: any WarmthSnapshotStore,
        displays: [DisplayIdentity]
    ) -> WarmthEngine {
        func backend(_ method: DisplayMethod) -> any WarmthBackend {
            backends.first { $0.method == method } ?? NoopBackend(method: method)
        }
        return WarmthEngine(
            configuration: configuration,
            overlay: backend(.overlay),
            gamma: backend(.gamma),
            colorFilter: backend(.colorFilter),
            ddc: backend(.hardware),
            windowFilter: backend(.windowFilter),
            snapshotStore: store,
            nightShiftFollower: NoopNightShiftFollower(),
            injectedDisplays: displays
        )
    }

    // MARK: ── Lifecycle ───────────────────────────────────────────────────────

    /// The native helper restored its displays or exited; the old applied badge is no longer valid.
    public func colorFilterFailed(recoveryVerified: Bool = true) {
        colorFilterFailureGeneration &+= 1
        colorFilterRecoveryPending = !recoveryVerified
        for index in box.value.displays.indices {
            let display = box.value.displays[index]
            if display.appliedMethod != .colorFilter {
                guard display.appliedMethod == .off,
                      colorFilterRecoveryPending || display.lastError?.method == .colorFilter,
                      case .supported = display.capabilities.colorFilter else { continue }
            }
            box.value.displays[index].appliedMethod = .off
            box.value.displays[index].lastError = EngineErrorSummary(
                method: .colorFilter, reason: .privateSymbolUnavailable,
                message: colorFilterFailureMessage
            )
        }
        publish()
    }

    private var colorFilterFailureGeneration: UInt64 = 0
    private var colorFilterRecoveryPending = false
    private var colorFilterFailureMessage: String {
        colorFilterRecoveryPending
            ? "Display color restoration could not be verified. Recovery is pending."
            : "Color filter unavailable. Warming is off for this display."
    }

    /// Build the display registry, run launch-time stale-state recovery, baseline
    /// capabilities, then apply current settings. Safe to call once at app launch.
    public func start() async {
        // Live system integration only outside test mode (tests are hermetic: they never touch the
        // real CBBlueLightClient / CoreGraphics observers, and drive reconfiguration explicitly via
        // `simulateReconfiguration`).
        if injectedDisplays == nil {
            // Start the read-only Night Shift follower. Its change hook re-applies the schedule so
            // following the system state is live, not just sampled at launch. The follower degrades
            // cleanly to `.unknown(.privateSymbolUnavailable)` when CBBlueLightClient is unavailable
            // or the kill switch is engaged, and the engine falls back to the evening window.
            nightShiftFollower.start { [weak self] in
                // Runs on an arbitrary CoreBrightness queue → hop onto the actor.
                Task { await self?.handleNightShiftChange() }
            }
            // Start the hotplug + wake observers and the coalescing re-baseline loop.
            await startSystemObservers()
            // Advance the Sunset ramp over the evening even when Night Shift is off (no system
            // notifications then). Live mode only; tests drive time/reapply explicitly.
            startRampTicker()
        }

        // Launch-time stale-state recovery (invariant 7). A prior run may have died (crash /
        // SIGKILL) with DDC gain or gamma left altered; crash/exit handlers can't reliably do async
        // DDC, so we recover here. Capture the persisted dirty set, build display rows WITHOUT
        // applying, restore every stale display to native FIRST, then apply current settings.
        do {
            staleKeys = try await snapshotStore.dirtyKeys()
        } catch {
            staleKeys = []
            logger.notice("DDC dirty snapshot store could not be read; hardware writes will fall back until persistence works: \(String(describing: error))")
        }
        await rebuildDisplayRows(for: currentDisplays())
        await recoverStaleDisplays()
        await reapply()
        publish()
        scheduleCatchUpReasserts()
    }

    /// Neutral-reset every display via every active layer, then tear down. Called on quit.
    public func shutdown() async {
        isShuttingDown = true
        rebaselineTask?.cancel()
        rebaselineTask = nil
        rampTask?.cancel()
        rampTask = nil
        catchUpTask?.cancel()
        catchUpTask = nil
        pauseTask?.cancel()
        pauseTask = nil
        reconfigurationObserver.stop()
        await wakeObserver.stop()
        nightShiftFollower.stop()
        await applyTask?.value

        for display in box.value.displays {
            try? await overlay.reset(display.id)
            try? await windowFilter.reset(display.id)
            await resetColorFilter(display.id)
            try? await gamma.reset(display.id)
            // Restore native DDC gain and, on a verified restore, clear the write-ahead dirty flag
            // so a clean quit doesn't trigger launch-time recovery next run; a failed restore keeps
            // it dirty for recovery.
            await restoreHardwareAndClearDirty(display.id)
            if let index = box.value.displays.firstIndex(where: { $0.id == display.id }) {
                box.value.displays[index].appliedMethod = .off
                box.value.displays[index].lastError = pendingColorFilterError(for: display.id)
            }
        }
        publish()
        finishContinuations()
    }

    /// Re-resolve the schedule when the followed Night Shift state changes. (Re-apply only; the
    /// display set is unchanged, so no re-baseline is needed.)
    private func handleNightShiftChange() async {
        await reapply()
        publish()
    }

    // MARK: ── Global controls ──────────────────────────────────────────────────

    public func setEnabled(_ enabled: Bool) async {
        let wasEnabled = box.value.isEnabled
        box.value.isEnabled = enabled
        // Turning warmth off is a stronger choice than a temporary pause. Turning it back on
        // must not resurrect that pause.
        if !enabled && wasEnabled {
            clearTimedPause()
        }
        await reapply()
        publish()
    }

    /// Hold warmth off until `pause.until`, or clear the hold when `pause` is nil or already expired.
    /// Does not write `isEnabled` or the schedule. An expired or absurdly distant instant is discarded
    /// so a stale preference cannot leave displays neutral.
    public func setTimedPause(_ pause: TimedPause?) async {
        let active = PausePolicy.active(pause, at: Date())
        guard active != box.timedPause else { return }
        box.timedPause = active
        refreshPublishedPauseFlags()
        schedulePauseExpiry()
        await reapply()
        publish()
    }

    /// Standing preference. When on, a frontmost window that covers a display suspends that display only.
    public func setPausesForFullScreen(_ enabled: Bool) async {
        guard enabled != box.pausesForFullScreen else { return }
        box.pausesForFullScreen = enabled
        refreshPublishedPauseFlags()
        await reapply()
        publish()
    }

    /// Experimental preference. While an excluded app is in front, keep only its windows neutral
    /// and the rest of that display warm, where the window filter is available.
    public func setKeepsOtherWindowsWarm(_ enabled: Bool) async {
        guard enabled != box.value.keepsOtherWindowsWarm else { return }
        box.value.keepsOtherWindowsWarm = enabled
        await reapply()
        publish()
    }

    /// Install a restored pause before `start()` so the first apply cannot flash warmth and then drop it.
    public func prepareSessionPause(_ pause: TimedPause?, pausesForFullScreen: Bool) {
        box.timedPause = PausePolicy.active(pause, at: Date())
        box.pausesForFullScreen = pausesForFullScreen
        refreshPublishedPauseFlags()
        schedulePauseExpiry()
    }

    public func setWarmth(_ level: WarmthLevel) async {
        box.value.globalWarmth = level
        await reapply()
        publish()
    }

    /// Update both inputs to the warmth curve before one display apply/publish cycle.
    public func setWarmth(_ level: WarmthLevel, warmestPoint: Kelvin) async {
        box.value.globalWarmth = level
        box.value.warmestPoint = warmestPoint
        await reapply()
        publish()
    }

    public func setScheduleMode(_ mode: ScheduleMode) async {
        box.value.scheduleMode = mode
        await reapply()
        publish()
    }

    /// Manual location override for Sunset mode. `nil` = derive the coordinate from the system time zone
    /// (the default). Set = use this exact coordinate for the solar sunset calc. No permission, no network.
    public func setUserCoordinate(_ coordinate: TimeZoneCoordinates.Coordinate?) async {
        box.userCoordinate = coordinate
        await reapply()
        publish()
    }

    /// The opt-in late-night stage of Sunset mode: deepen to `stage.target` by a clock bedtime and
    /// hold it until sunrise. `nil` (the default) leaves Sunset exactly as it was. Ignored in
    /// every other mode, and by displays with their own warmth.
    public func setLateNightStage(_ stage: LateNightStage?) async {
        guard stage != box.lateNight else { return }
        box.lateNight = stage
        await reapply()
        publish()
    }

    public func setWarmestPoint(_ kelvin: Kelvin) async {
        box.value.warmestPoint = kelvin
        await reapply()
        publish()
    }

    // MARK: ── Reveal True Color ─────────────────────────────────────────────────

    /// Suspend warmth across ALL displays (true colour). Idempotent.
    public func beginReveal() async {
        // Reveal is meaningless while warming is off (nothing to reveal-from), so the hotkey is
        // effectively disabled until "Warm my displays" is on.
        guard box.value.isEnabled else { return }
        guard !box.value.isRevealing else { return }
        box.value.isRevealing = true
        await reapply()
        publish()
    }

    /// Ease warmth back across all displays (~100–150ms). Idempotent.
    public func endReveal() async {
        guard box.value.isRevealing else { return }
        box.value.isRevealing = false
        // TODO(milestone): ease back over ~100–150ms instead of a hard re-apply.
        await reapply()
        publish()
    }

    // MARK: ── Per-display ───────────────────────────────────────────────────────

    public func setWarmth(_ level: WarmthLevel, for id: DisplayIdentity) async {
        guard let index = box.value.displays.firstIndex(where: { $0.id == id }) else { return }
        box.value.displays[index].warmth = level
        box.value.displays[index].warmthOverridden = true   // setting a per-display value IS the override
        rememberSettings(box.value.displays[index])
        await reapply()
        publish()
    }

    /// Enable/disable a display's "Custom warmth" override. Enabling seeds the per-display warmth to
    /// the current global so the slider starts where the display already is; disabling makes the
    /// display follow the global warmth/schedule again.
    public func setWarmthOverride(_ enabled: Bool, for id: DisplayIdentity) async {
        guard let index = box.value.displays.firstIndex(where: { $0.id == id }) else { return }
        box.value.displays[index].warmthOverridden = enabled
        if enabled {
            box.value.displays[index].warmth = box.value.globalWarmth
        }
        rememberSettings(box.value.displays[index])
        await reapply()
        publish()
    }

    /// Restore all user-controlled fields for one display in a single apply/publish cycle.
    public func setDisplaySettings(
        warmth: WarmthLevel,
        warmthOverridden: Bool,
        isHardwareDDCEnabled: Bool,
        preferredMethod: DisplayMethod?,
        for id: DisplayIdentity
    ) async {
        guard let index = box.value.displays.firstIndex(where: { $0.id == id }) else { return }
        box.value.displays[index].warmth = warmth
        box.value.displays[index].warmthOverridden = warmthOverridden
        box.value.displays[index].isHardwareDDCEnabled = isHardwareDDCEnabled
        box.value.displays[index].preferredMethod = preferredMethod
        rememberSettings(box.value.displays[index])
        await reapply()
        publish()
    }

    /// Force a specific layer for a display, or nil to return to automatic best-available.
    public func setPreferredMethod(_ method: DisplayMethod?, for id: DisplayIdentity) async {
        guard let index = box.value.displays.firstIndex(where: { $0.id == id }) else { return }
        // Record the per-display override; nil → automatic best-available. The layer is resolved
        // (and validated against capability + opt-in + kill switch) in `reapply()`, never written
        // straight to `appliedMethod` — that conflation is what would trap a display off.
        box.value.displays[index].preferredMethod = method
        rememberSettings(box.value.displays[index])
        await reapply()
        publish()
    }

    /// DDC opt-in toggle. No-op (returns .unsupported in state) where DDC isn't capable.
    public func setHardwareDDCEnabled(_ enabled: Bool, for id: DisplayIdentity) async {
        guard let index = box.value.displays.firstIndex(where: { $0.id == id }) else { return }
        box.value.displays[index].isHardwareDDCEnabled = enabled
        rememberSettings(box.value.displays[index])
        await reapply()
        publish()
    }

    /// Retain a display's user settings by stable identity so they survive a disconnect→reconnect.
    private func rememberSettings(_ display: DisplayState) {
        rememberedSettings[display.id.persistentKey] = RememberedDisplaySettings(
            warmth: display.warmth,
            warmthOverridden: display.warmthOverridden,
            isHardwareDDCEnabled: display.isHardwareDDCEnabled,
            preferredMethod: display.preferredMethod
        )
    }

    /// Per-app exclusions (v1.0 = per-app only; per-website is future). Re-evaluates suspend
    /// immediately so excluding the app you're currently in (or un-excluding it) takes effect now.
    public func setExcludedApps(_ bundleIDs: Set<String>) async {
        box.excludedApps = bundleIDs
        await wireFloatingWindowFilterIfNeeded()
        await (windowFilter as? any ExcludedWindowFilter)?.setExcludedApps(bundleIDs)
        let suspendChanged = recomputeExcludedSuspend()
        if suspendChanged || box.value.keepsOtherWindowsWarm {
            await reapply()
        }
        publish()
    }

    private var didWireFloatingWindowFilter = false

    /// The filter's tracking timer calls this when the last picture-in-picture window closes.
    private func wireFloatingWindowFilterIfNeeded() async {
        guard !didWireFloatingWindowFilter else { return }
        didWireFloatingWindowFilter = true
        await (windowFilter as? any ExcludedWindowFilter)?.setOnFloatingWindowsChanged { [weak self] in
            Task { await self?.reapply() }
        }
    }

    /// The app-side NSWorkspace bridge reports the frontmost app's bundle id here (nil if none /
    /// unresolvable). The engine owns the membership check so suspend-while-excluded is unit-testable
    /// (resolves contract open-Q3). Suspends warmth while an excluded app is frontmost — independent of
    /// hold-to-reveal, so the two compose. Change-gated.
    ///
    /// `onDisplays` (additive) refines suspend to a MULTI-MONITOR setup: it is the set of
    /// `CGDirectDisplayID`s the frontmost app's on-screen windows occupy, computed permission-free by
    /// the app-side bridge (`CGWindowListCopyWindowInfo` bounds + owner PID — no Screen Recording, no
    /// Accessibility). When the frontmost app is excluded, only THOSE displays go true-colour and the
    /// rest stay warm. `nil` (the default, and the legacy behaviour) means "all displays" — so a caller
    /// that can't or doesn't compute the set, and every existing test, suspends everywhere as before.
    public func setFrontmostApp(
        _ bundleID: String?,
        onDisplays displayIDs: Set<CGDirectDisplayID>? = nil,
        fullScreenDisplays: Set<CGDirectDisplayID> = []
    ) async {
        // The screenshot tool takes focus for a moment. Dropping the filter then would
        // warm the window the user is about to capture, and the panel would be the capture.
        guard bundleID != "com.apple.screencaptureui" else { return }
        let fullScreenBefore = effectiveFullScreenIDs()
        box.frontmostBundleID = bundleID
        box.frontmostDisplayIDs = displayIDs
        box.fullScreenDisplayIDs = fullScreenDisplays
        let exclusionChanged = recomputeExcludedSuspend()
        let fullScreenChanged = fullScreenBefore != effectiveFullScreenIDs()
        let flagsChanged = refreshPublishedPauseFlags()
        guard exclusionChanged || fullScreenChanged || flagsChanged else { return }
        if exclusionChanged || fullScreenChanged {
            await reapply()
        }
        publish()
    }

    /// Recompute whether (and where) the current frontmost app suspends warmth. Returns true if the
    /// suspend state flipped — either the whole-app flag OR the per-display target set changed — so the
    /// caller can reapply only on change. Pure over box fields.
    private func recomputeExcludedSuspend() -> Bool {
        let excluded = box.frontmostBundleID.map { box.excludedApps.contains($0) } ?? false
        // The displays to suspend: when an excluded app is frontmost, the set it reported (nil = all
        // displays, the single-display / unresolved fallback). When nothing excluded is frontmost, no
        // display is suspended.
        let newDisplays: Set<CGDirectDisplayID>? = excluded ? box.frontmostDisplayIDs : Set()
        guard excluded != box.isExcludedAppFrontmost || newDisplays != box.suspendedDisplayIDs else {
            return false
        }
        box.isExcludedAppFrontmost = excluded
        box.suspendedDisplayIDs = newDisplays
        return true
    }

    /// Whether a given display is currently suspended by an excluded frontmost app. `nil`
    /// `suspendedDisplayIDs` means "all displays" (the whole-app / fallback path); a set means only
    /// those `CGDirectDisplayID`s. An empty set suspends nothing.
    private func isDisplaySuspendedByExclusion(_ id: DisplayIdentity) -> Bool {
        guard box.isExcludedAppFrontmost else { return false }
        guard let suspended = box.suspendedDisplayIDs else { return true }   // nil = all displays
        return suspended.contains(id.currentDisplayID)
    }

    /// Displays whose frontmost window currently covers them, or empty when the preference is off.
    private func effectiveFullScreenIDs() -> Set<CGDirectDisplayID> {
        box.pausesForFullScreen ? box.fullScreenDisplayIDs : []
    }

    private func isDisplaySuspendedByFullScreen(_ id: DisplayIdentity) -> Bool {
        effectiveFullScreenIDs().contains(id.currentDisplayID)
    }

    @discardableResult
    private func refreshPublishedPauseFlags() -> Bool {
        let active = box.pausesForFullScreen && !box.fullScreenDisplayIDs.isEmpty
        let holdsFrontApp = PausePolicy.fullScreenPauseHoldsFrontApp(
            frontAppDisplayIDs: box.frontmostDisplayIDs, heldDisplayIDs: effectiveFullScreenIDs(),
            onlineDisplayIDs: Set(box.value.displays.map { $0.id.currentDisplayID }))
        let changed = box.value.timedPause != box.timedPause
            || box.value.pausesForFullScreen != box.pausesForFullScreen
            || box.value.isFullScreenPauseActive != active
            || box.value.isFrontAppFullScreenPaused != holdsFrontApp
        box.value.timedPause = box.timedPause
        box.value.pausesForFullScreen = box.pausesForFullScreen
        box.value.isFullScreenPauseActive = active
        box.value.isFrontAppFullScreenPaused = holdsFrontApp
        return changed
    }

    private func clearTimedPause() {
        box.timedPause = nil
        pauseTask?.cancel()
        pauseTask = nil
        refreshPublishedPauseFlags()
    }

    private func schedulePauseExpiry() {
        pauseTask?.cancel()
        pauseTask = nil
        guard let until = box.timedPause?.until else { return }
        let delay = until.timeIntervalSinceNow
        guard delay.isFinite, delay > 0 else { return }
        let nanos = UInt64((min(delay, PausePolicy.maximumLead) * 1_000_000_000).rounded(.up))
        pauseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            await self?.expireTimedPause()
        }
    }

    private func expireTimedPause() async {
        guard !isShuttingDown else { return }
        guard box.timedPause != nil, PausePolicy.active(box.timedPause, at: Date()) == nil else { return }
        clearTimedPause()
        await reapply()
        publish()
    }

    // MARK: ── Safety ────────────────────────────────────────────────────────────

    /// Emergency "Restore Displays": neutral gamma + overlay teardown + DDC native-state
    /// restore for every known display. Surfaced as a menu command. Always available.
    public func restoreAllDisplays() async {
        let ids = box.value.displays.map(\.id)   // capture before awaits
        for id in ids {
            try? await gamma.reset(id)
            try? await overlay.reset(id)
            await resetColorFilter(id)
            await restoreHardwareAndClearDirty(id)
            if let index = box.value.displays.firstIndex(where: { $0.id == id }) {
                box.value.displays[index].appliedMethod = .off
                box.value.displays[index].lastError = pendingColorFilterError(for: id)
            }
        }
        publish()
    }

    /// Disable all private-API (DDC + Night Shift) paths and fall back to overlay-only.
    public func setPrivateAPIsEnabled(_ enabled: Bool) async {
        box.value.privateAPIsEnabled = enabled
        await reapply()
        publish()
    }

    // MARK: ── Observation ───────────────────────────────────────────────────────

    public var state: WarmthState {
        get async { box.value }
    }

    /// The UI renders from this stream. Emits on every meaningful state change.
    public func stateUpdates() -> AsyncStream<WarmthState> {
        let id = UUID()
        // Build the continuation OUTSIDE the (escaping, @Sendable) AsyncStream builder closure and
        // register it here in the actor-isolated context — mutating `continuations` inside the
        // builder closure violates Swift 6 actor isolation.
        let (stream, continuation) = AsyncStream<WarmthState>.makeStream()
        continuations[id] = continuation
        continuation.yield(box.value)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(id) }
        }
        return stream
    }

    private func removeContinuation(_ id: UUID) {
        continuations[id] = nil
    }

    // MARK: ── System observers (hotplug / wake re-baseline) ─────────────────────

    /// Start the reconfiguration + wake observers and the single coalescing loop that turns a
    /// burst of either signal into exactly one debounced re-baseline. Debouncing/re-baseline
    /// living in the engine is the contract; the observers themselves are dumb emitters.
    private func startSystemObservers() async {
        reconfigurationObserver.start()
        await wakeObserver.start()

        // Snapshot the streams before entering the detached loop (the observers are immutable).
        let reconfigEvents = reconfigurationObserver.events
        let wakeEvents = wakeObserver.events
        let window = rebaselineDebounceWindow

        rebaselineTask = Task { [weak self] in
            // A local debounce policy: coalesce events arriving within `window` of each other and
            // re-baseline once after the burst goes quiet. The arithmetic is the pure,
            // unit-tested `ReconfigurationDebounce`; here we only drive its timers.
            await withTaskGroup(of: Void.self) { group in
                // One child drains reconfiguration events, one drains wake events; both funnel
                // into the same actor-side coalescer.
                group.addTask { [weak self] in
                    for await _ in reconfigEvents {
                        await self?.coalesceRebaseline(window: window)
                    }
                }
                group.addTask { [weak self] in
                    for await _ in wakeEvents {
                        await self?.coalesceRebaseline(window: window)
                    }
                }
            }
        }
    }

    /// The pure debounce policy (timing arithmetic) for the in-flight burst. The actor below
    /// drives its timers; the policy itself is unit-tested headlessly in `ReconfigurationDebounce`.
    private lazy var rebaselineDebounce = ReconfigurationDebounce(window: rebaselineDebounceWindow)
    /// Seconds elapsed since the engine's clock epoch — the monotonic domain the debounce policy
    /// records against.
    private func nowSeconds() -> Double {
        ProcessInfo.processInfo.systemUptime
    }

    /// Record a reconfiguration/wake event and ensure exactly one debounced re-baseline fires for
    /// the burst. Re-entrant-safe on the actor: overlapping events extend the burst's quiet window
    /// (via `ReconfigurationDebounce`) rather than scheduling a second re-baseline.
    private func coalesceRebaseline(window: TimeInterval) async {
        // `record` returns true only when this event STARTS a new burst; subsequent events while a
        // fire is pending merely push the deadline out and return false, so only one waiter runs.
        guard rebaselineDebounce.record(at: nowSeconds()) else { return }

        // Drain the burst: sleep for the remaining quiet window, re-checking after each nap since
        // late events extend it.
        while let remaining = rebaselineDebounce.remainingDelay(at: nowSeconds()), remaining > 0 {
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            if Task.isCancelled { rebaselineDebounce.consumeFire(); return }
        }

        rebaselineDebounce.consumeFire()
        guard !Task.isCancelled else { return }
        await rebaselineDisplays()
        publish()
    }

    // MARK: ── Internals ─────────────────────────────────────────────────────────

    /// The currently connected displays — the injected fixed list in test mode, else a live read
    /// of the CoreGraphics registry.
    private func currentDisplays() -> [DisplayIdentity] {
        injectedDisplays ?? registry.currentDisplays()
    }

    /// Re-read the connected displays, rebuild their baseline rows, recover any prior-run stale
    /// state for a display that just (re)appeared, then re-apply. The hotplug/wake path.
    private func rebaselineDisplays() async {
        await rebuildDisplayRows(for: currentDisplays())
        await recoverStaleDisplays()
        await reassertDisplayWarmth()
        scheduleCatchUpReasserts()
    }

    /// Resend current warmth after display/session changes. Warm displays are rewritten without a
    /// neutral reset first; neutral gamma displays are reset once more.
    private func reassertDisplayWarmth() async {
        let before = box.value
        gammaNeutralKeysAreStale = true
        await reapply()
        if box.value != before { publish() }
    }

    /// Fire a short re-assert burst at ~1/3/6/12s after launch / wake / reconfiguration. Live mode only
    /// (hermetic tests drive reapply explicitly). Re-applying the same warmth is imperceptible; the point
    /// is to re-assert a panel macOS reset (built-in True Tone / ambient) or one that enumerated late,
    /// rather than waiting for the next 60s ramp tick.
    private func scheduleCatchUpReasserts() {
        guard injectedDisplays == nil else { return }
        catchUpTask?.cancel()
        catchUpTask = Task { [weak self] in
            for interval in [1.0, 2.0, 3.0, 6.0] {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                await self?.reassertDisplayWarmth()
            }
        }
    }

    /// (Re)build the `DisplayState` rows for `identities` WITHOUT applying — so launch-time recovery
    /// can restore native state before any warm write. Preserves per-display settings across the
    /// rebuild by stable identity.
    private func rebuildDisplayRows(for identities: [DisplayIdentity]) async {
        for removed in box.value.displays where !identities.contains(removed.id) {
            await resetColorFilter(removed.id)
            try? await windowFilter.reset(removed.id)
        }
        var rows: [DisplayState] = []
        rows.reserveCapacity(identities.count)

        for identity in identities {
            let hardwareCap = await ddc.classify(identity)
            let gammaCap = await gamma.classify(identity)
            let colorFilterCap = await colorFilter.classify(identity)
            let overlayCap = await overlay.classify(identity)

            let caps = DisplayCapabilities(
                identity: identity,
                hardware: mapToDDCCaps(hardwareCap),
                gamma: gammaCap,
                overlay: overlayCap,
                recommendedMethod: recommend(overlay: overlayCap, gamma: gammaCap, colorFilter: colorFilterCap, privateAPIsEnabled: box.value.privateAPIsEnabled),
                colorFilter: colorFilterCap
            )

            // Preserve per-display settings across re-baseline: the live row if present, else the
            // settings retained by stable identity (so an unplug→replug keeps the user's choices).
            let previous = box.value.displays.first(where: { $0.id == identity })
            let remembered = rememberedSettings[identity.persistentKey]
            rows.append(
                DisplayState(
                    id: identity,
                    name: identity.edid?.displayName ?? "Display",
                    appliedMethod: previous?.appliedMethod ?? caps.recommendedMethod,
                    capabilities: caps,
                    warmth: previous?.warmth ?? remembered?.warmth ?? .off,
                    warmthOverridden: previous?.warmthOverridden ?? remembered?.warmthOverridden ?? false,
                    isHardwareDDCEnabled: previous?.isHardwareDDCEnabled ?? remembered?.isHardwareDDCEnabled ?? false,
                    preferredMethod: previous?.preferredMethod ?? remembered?.preferredMethod,
                    lastError: previous?.lastError
                )
            )
        }

        // Prefer the OS-localized display name ("Built-in Display", "LG UltraFine") over the generic
        // EDID/"Display" fallback, so rows match System Settings. Real-display path only: tests inject
        // identities (and assert on their names), and `NSScreen` is meaningless headless. `NSScreen`
        // is main-actor isolated, so this awaits a single hop to the main actor.
        if injectedDisplays == nil {
            let ids = rows.map { $0.id.currentDisplayID }
            let localizedNames = await DisplayNaming.localizedNames(for: ids)
            for index in rows.indices {
                if let name = localizedNames[rows[index].id.currentDisplayID] {
                    rows[index].name = name
                }
            }
        }

        box.value.displays = rows
    }

    /// Restore any currently-connected display that a PRIOR run left warmed (DDC gain / gamma) to
    /// native, BEFORE this run applies anything (invariant 7). Each recovered key is drained
    /// from `staleKeys` so an in-session warm of the same display is never mistaken for stale.
    private func recoverStaleDisplays() async {
        guard !staleKeys.isEmpty else { return }
        // Capture the stale IDs by value before any await (no live index across suspension).
        let staleIDs = box.value.displays.map(\.id).filter { staleKeys.contains($0.persistentKey) }
        for id in staleIDs {
            await restoreHardwareAndClearDirty(id)   // DDC restore from snapshot; keep dirty if it fails
            try? await gamma.reset(id)                // gamma reset is global/idempotent
            await resetColorFilter(id)
            if let index = box.value.displays.firstIndex(where: { $0.id == id }) {
                box.value.displays[index].appliedMethod = .off
            }
            staleKeys.remove(id.persistentKey)
        }
    }

    /// Test seam: drive a hotplug/wake reconfiguration with an explicit display set.
    /// Updates the injected list, rebuilds rows (debounce-free), recovers any reappearing stale
    /// display, and re-applies — the headless equivalent of the reconfiguration callback firing.
    func simulateReconfiguration(present displays: [DisplayIdentity]) async {
        injectedDisplays = displays
        await rebaselineDisplays()
        publish()
    }

    #if DEBUG
    var shutdownHasStartedForTesting: Bool { isShuttingDown }

    /// Test seam for the live minute ticker.
    func simulateRampTick() async {
        await tickRamp()
    }

    func simulateCatchUpReassert() async {
        await reassertDisplayWarmth()
    }

    /// Test seam: pin the instant, place and calendar the schedule resolves against, so the solar
    /// path (which hermetic tests otherwise skip) can be driven deterministically.
    func setScheduleContextForTesting(date: Date, coordinate: TimeZoneCoordinates.Coordinate, calendar: Calendar) {
        box.testScheduleContext = TestScheduleContext(date: date, coordinate: coordinate, calendar: calendar)
    }
    #endif

    // MARK: ── Sunset ramp ticker ───────────────────────────────────────────────

    /// Spawn the low-frequency loop that re-evaluates the schedule so the Sunset ramp advances.
    private func startRampTicker() {
        let interval = rampTickInterval
        rampTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                await self?.tickRamp()
            }
        }
    }

    /// One ramp tick: re-apply so the solar-ramped warmth moves, publishing only when the observable
    /// state actually changed. The per-minute applied-warmth nudges aren't reflected in `WarmthState`
    /// (so a mid-ramp tick is a silent backend update); activation edges flip `isScheduleActiveNow`
    /// and do publish. Static Always-on/Off schedules do not need time-based re-evaluation.
    private func tickRamp() async {
        let pausePending = box.timedPause != nil
        guard box.value.isEnabled || pausePending else { return }
        // Manual mode has no sunset tick, so an active pause still needs this backstop if the
        // dedicated expiry task is lost across sleep.
        if !pausePending {
            switch box.value.scheduleMode {
            case .followSystemNightShift, .solar, .custom:
                break
            case .alwaysOn, .off:
                return
            }
        }
        let before = box.value
        await reapply()
        if box.value != before { publish() }
    }

    /// Resolve the schedule + master enable + reveal and push the target to each display via
    /// its applied layer. Minimal for this scaffold — full layer selection is a later milestone.
    private func reapply() async {
        guard !isShuttingDown else { return }
        let previous = applyTask
        let task = Task { [weak self] in
            await previous?.value
            await self?.applyCurrentState()
        }
        applyTask = task
        await task.value
    }

    private func applyCurrentState() async {
        guard !isShuttingDown else { return }
        if gammaNeutralKeysAreStale {
            gammaNeutralKeys.removeAll()
            gammaNeutralKeysAreStale = false
        }
        let privateOn = box.value.privateAPIsEnabled

        // The Night Shift follower is "available" only when private APIs are on AND it reports a
        // value; otherwise hand the resolver `nil` so it degrades (to the evening fallback)
        // instead of reading a false "inactive" and never warming.
        let nightShift: Bool?
        if privateOn, case let .supported(active) = nightShiftFollower.currentlyActive {
            nightShift = active
        } else {
            nightShift = nil
        }

        // Real sunset from the system timezone — zero permission (default). Resolved
        // fresh each pass so it tracks travel / DST. Live mode only: hermetic tests pass nil so the
        // fixed-window degrade stays deterministic (the solar ramp is unit-tested in WarmthCore).
        let testContext = box.testScheduleContext
        let solarCoordinate: TimeZoneCoordinates.Coordinate? = testContext?.coordinate
            ?? (injectedDisplays == nil ? (box.userCoordinate ?? TimeZoneCoordinates.current()) : nil)

        let decision = ScheduleResolver.resolveWithDegrade(
            mode: box.value.scheduleMode,
            at: testContext?.date ?? Date(),
            calendar: testContext?.calendar ?? .current,
            configuredWarmth: box.value.globalWarmth,
            nightShift: nightShift,
            privateAPIsEnabled: privateOn,
            fallback: configuration.fallbackSchedule,
            solarCoordinate: solarCoordinate,
            warmestPoint: box.value.warmestPoint,
            lateNight: box.lateNight
        )
        box.value.isScheduleActiveNow = decision.isActiveNow
        // Publish the warmth actually being applied (the ramped target) so the popover can show a
        // live, locked Sunset readout: `.off` (neutral) by day, ramping to `globalWarmth` by night.
        box.value.resolvedWarmth = decision.target
        // Only the late-night stage resolves a Kelvin of its own; nil keeps the usual curve.
        box.value.resolvedKelvin = decision.isActiveNow ? decision.kelvin : nil

        // Global gates. Timed pause is global, like reveal. Exclusion and fullscreen are per display,
        // so a covered or excluded window leaves the other monitors warm.
        if box.timedPause != nil, PausePolicy.active(box.timedPause, at: Date()) == nil {
            clearTimedPause()
        }
        refreshPublishedPauseFlags()
        let engineOn = box.value.isEnabled && decision.isActiveNow && !box.value.isRevealing && box.timedPause == nil
        let warmestPoint = box.value.warmestPoint

        // Resolve the LAYER fresh from capability + opt-in + override + kill switch (never read
        // back `appliedMethod`, which is only the badge). LayerResolver never returns `.off`, so
        // a display can always resume warming after it has gone neutral.
        func resolvedLayer(_ display: DisplayState) -> DisplayMethod {
            LayerResolver.resolveLayer(
                capabilities: display.capabilities,
                isHardwareDDCEnabled: display.isHardwareDDCEnabled,
                override: display.preferredMethod,
                privateAPIsEnabled: privateOn
            )
        }
        // Snapshot the work set by VALUE before any await. The engine is an actor, so each await is
        // a reentrancy point where a reconfiguration / Night Shift / UI message can replace
        // `box.value.displays` (different count/order). Never hold a live index across an await:
        // compute against the captured `DisplayState`, then write the result back by RE-LOCATING the
        // row via stable identity (skipping it if the display vanished mid-pass).
        let snapshot = box.value.displays
        // A display uses its OWN warmth only when overridden ("Custom warmth"); otherwise it
        // follows the global/schedule target. (Replaces the old max-boost model.)
        func displayWarmth(_ display: DisplayState) -> WarmthLevel {
            display.warmthOverridden ? display.warmth : decision.target
        }
        // Experimental: an excluded app in front keeps only its own windows neutral. Hardware
        // control changes too slowly to hand over on every switch, so it keeps the old pause.
        // With no warmth to apply, take the normal layer so teardown removes any panel.
        // Decided before ordering: handing gamma over to the window filter resets every display's
        // table, so that display must run before any warm gamma write.
        var collectedWindowOnly: Set<DisplayIdentity> = []
        if box.value.keepsOtherWindowsWarm {
            await wireFloatingWindowFilterIfNeeded()
            let floatingDisplays = await (windowFilter as? any ExcludedWindowFilter)?
                .displaysWithExcludedFloatingWindows() ?? []
            for display in snapshot {
                let layer = resolvedLayer(display)
                let excludedHere = isDisplaySuspendedByExclusion(display.id)
                let floatingHere = floatingDisplays.contains(display.id.currentDisplayID)
                let fullScreenHere = isDisplaySuspendedByFullScreen(display.id)
                // A floating window keeps only that display on the window filter. It does not
                // suspend the display. Full-screen pause and hardware still take the whole display.
                if engineOn, (excludedHere || floatingHere), !fullScreenHere, layer != .hardware,
                   displayWarmth(display) != .off,
                   case .supported = await windowFilter.classify(display.id) {
                    collectedWindowOnly.insert(display.id)
                }
            }
        }
        let windowOnlyIDs = collectedWindowOnly
        // A display that follows the schedule takes the schedule's own Kelvin when it resolved one
        // (the late-night stage). A display with its own warmth stays pinned to it.
        func effectiveKelvin(_ display: DisplayState, _ warmth: WarmthLevel) -> Kelvin {
            (display.warmthOverridden ? nil : decision.kelvin) ?? warmth.kelvin(warmestPoint: warmestPoint)
        }
        func effectiveWarmth(_ display: DisplayState) -> WarmthLevel {
            let displayOn = engineOn
                && !isDisplaySuspendedByExclusion(display.id)
                && !isDisplaySuspendedByFullScreen(display.id)
            return (displayOn || windowOnlyIDs.contains(display.id)) ? displayWarmth(display) : .off
        }
        // The gamma reset restores EVERY display's table, not one. Displays that will reset gamma
        // go first, so each warm display's ramp is written after the last reset of the pass and an
        // excluded or full-screen display cannot turn its neighbours neutral.
        func resetsGamma(_ display: DisplayState) -> Bool {
            let layer = resolvedLayer(display)
            let target: DisplayMethod = windowOnlyIDs.contains(display.id) ? .windowFilter : layer
            if display.appliedMethod == .gamma && target != .gamma { return true }
            return layer == .gamma && effectiveWarmth(display) == .off
                && !gammaNeutralKeys.contains(display.id.persistentKey)
        }

        for display in snapshot.filter(resetsGamma) + snapshot.filter({ !resetsGamma($0) }) {
            let id = display.id
            let key = id.persistentKey
            let layer = resolvedLayer(display)
            let targetLayer: DisplayMethod = windowOnlyIDs.contains(id) ? .windowFilter : layer
            let effective = effectiveWarmth(display)

            // Clean up a layer we are LEAVING this pass (user disabled DDC, capability changed) so a
            // display can't stay warm on two layers at once.
            guard await tearDownPreviousLayer(display.appliedMethod, leavingFor: targetLayer, id: id) else {
                if let index = box.value.displays.firstIndex(where: { $0.id == id }) {
                    box.value.displays[index].appliedMethod = .off
                    box.value.displays[index].lastError = pendingColorFilterError(for: id)
                }
                continue
            }

            let appliedMethod: DisplayMethod
            let lastError: EngineErrorSummary?
            if effective == .off {
                if layer == .hardware {
                    await restoreHardwareAndClearDirty(id)
                } else if layer == .colorFilter {
                    await resetColorFilter(id)
                } else if layer == .gamma {
                    if !gammaNeutralKeys.contains(key) {
                        do {
                            try await gamma.reset(id)
                            gammaNeutralKeys.insert(key)
                        } catch {}
                    }
                } else {
                    try? await backend(for: layer)?.reset(id)
                }
                appliedMethod = .off
                lastError = pendingColorFilterError(for: id)
            } else if targetLayer == .windowFilter {
                let kelvin = effectiveKelvin(display, effective)
                do {
                    try await windowFilter.apply(kelvin, to: id)
                    appliedMethod = .windowFilter
                    lastError = nil
                } catch {
                    // Fall back to the established whole-display pause, never a warm excluded window.
                    try? await windowFilter.reset(id)
                    appliedMethod = .off
                    lastError = EngineErrorSummary(
                        method: .windowFilter,
                        reason: .privateSymbolUnavailable,
                        message: "Couldn't keep other windows warm; this display is paused instead."
                    )
                }
            } else {
                let kelvin = effectiveKelvin(display, effective)
                if layer == .hardware {
                    // Write-ahead the dirty flag BEFORE the DDC write: a crash mid-write is then
                    // recoverable on the next launch (the panel does not restore itself).
                    do {
                        try await snapshotStore.setDirty(true, for: key)
                        try await ddc.apply(kelvin, to: id)
                        appliedMethod = .hardware
                        lastError = nil
                    } catch {
                        // DDC failed/verify-mismatch → fall back to the overlay floor and NEVER claim
                        // the Hardware badge (invariant 1 + honest badges). The dirty flag stays
                        // set so a possibly-partial write is restored on reset/relaunch.
                        logger.notice("DDC apply failed; falling back to overlay: \(String(describing: error))")
                        try? await overlay.apply(kelvin, to: id)
                        appliedMethod = .overlay
                        lastError = EngineErrorSummary(
                            method: .hardware,
                            reason: .ddcProbeFailed,
                            message: "Hardware DDC unavailable; using overlay."
                        )
                    }
                } else if layer == .colorFilter {
                    do {
                        var generation = colorFilterFailureGeneration
                        try await colorFilter.apply(kelvin, to: id)
                        if generation != colorFilterFailureGeneration {
                            // An old helper's callback can arrive while its replacement starts.
                            // Confirm once with the current generation, without a neutral reset.
                            generation = colorFilterFailureGeneration
                            try await colorFilter.apply(kelvin, to: id)
                        }
                        guard generation == colorFilterFailureGeneration else { throw CancellationError() }
                        colorFilterRecoveryPending = false
                        appliedMethod = .colorFilter
                        lastError = nil
                    } catch {
                        await resetColorFilter(id)
                        appliedMethod = .off
                        lastError = EngineErrorSummary(
                            method: .colorFilter,
                            reason: .privateSymbolUnavailable,
                            message: colorFilterFailureMessage
                        )
                    }
                } else {
                    // Forget "neutral" before the write, so a failed or interrupted write still
                    // gets a real reset the next time this display goes off.
                    if layer == .gamma { gammaNeutralKeys.remove(key) }
                    try? await backend(for: layer)?.apply(kelvin, to: id)
                    appliedMethod = layer
                    lastError = nil
                }
            }

            // Re-locate the row AFTER the awaits — it may have moved or vanished during a
            // concurrent reconfiguration.
            if let index = box.value.displays.firstIndex(where: { $0.id == id }) {
                box.value.displays[index].appliedMethod = appliedMethod
                box.value.displays[index].lastError = lastError
            }
        }
    }

    /// Restore a display's native DDC gain and clear its dirty flag ONLY if the restore fully
    /// verified. A partial/failed restore keeps `dirty = true` so launch-time recovery retries —
    /// mirroring the apply branch, so the "always recoverable" invariant (invariant 7) holds
    /// even when a single channel never reads back to native.
    private func restoreHardwareAndClearDirty(_ id: DisplayIdentity) async {
        do {
            try await ddc.reset(id)
            do {
                try await snapshotStore.setDirty(false, for: id.persistentKey)
            } catch {
                logger.notice("DDC restore verified but dirty flag could not be cleared; keeping dirty for recovery: \(String(describing: error))")
            }
        } catch {
            logger.notice("DDC restore did not fully verify; keeping dirty for recovery: \(String(describing: error))")
        }
    }

    /// Reset a layer the display is leaving so warmth never stacks across layers. Only acts when
    /// the previously-applied method differs from the layer we're switching to.
    private func tearDownPreviousLayer(
        _ previous: DisplayMethod, leavingFor layer: DisplayMethod, id: DisplayIdentity
    ) async -> Bool {
        if (previous == .colorFilter && previous != layer) || pendingColorFilterError(for: id) != nil {
            guard await resetColorFilter(id) else { return false }
        }
        guard previous != layer else { return true }
        switch previous {
        case .hardware:
            await restoreHardwareAndClearDirty(id)
        case .gamma:
            try? await gamma.reset(id)
        case .colorFilter:
            break // Already verified above; never stack another layer after a failed restore.
        case .windowFilter:
            try? await windowFilter.reset(id)
        case .overlay:
            try? await overlay.reset(id)
        case .off:
            break
        }
        return true
    }

    private func pendingColorFilterError(for id: DisplayIdentity) -> EngineErrorSummary? {
        guard colorFilterRecoveryPending, id.transport == .builtIn else { return nil }
        return EngineErrorSummary(method: .colorFilter, reason: .privateSymbolUnavailable,
                                  message: colorFilterFailureMessage)
    }

    @discardableResult
    private func resetColorFilter(_ id: DisplayIdentity) async -> Bool {
        let generation = colorFilterFailureGeneration
        do {
            try await colorFilter.reset(id)
            // A new unverified helper failure during this await must remain pending.
            if id.transport == .builtIn, generation == colorFilterFailureGeneration {
                colorFilterRecoveryPending = false
            }
            return pendingColorFilterError(for: id) == nil
        } catch {
            if id.transport == .builtIn { colorFilterRecoveryPending = true }
            if let index = box.value.displays.firstIndex(where: { $0.id == id }) {
                box.value.displays[index].appliedMethod = .off
                box.value.displays[index].lastError = pendingColorFilterError(for: id)
            }
            return false
        }
    }

    private func backend(for method: DisplayMethod) -> (any WarmthBackend)? {
        switch method {
        case .overlay:  overlay
        case .gamma:    gamma
        case .colorFilter: colorFilter
        case .windowFilter: windowFilter
        case .hardware: ddc
        case .off:      nil
        }
    }

    private func recommend(
        overlay: Capability<Void>,
        gamma: Capability<Void>,
        colorFilter: Capability<Void>,
        privateAPIsEnabled: Bool
    ) -> DisplayMethod {
        // The recommended *default* badge mirrors LayerResolver's automatic resolution BEFORE any
        // DDC opt-in or user override: ANY display recommends gamma — the universal true white-point
        // warm path — where supported (built-in or external); everything else defaults to the
        // overlay floor. DDC is opt-in, so the hardware tier is deliberately excluded here — it only
        // becomes the badge once the user enables it for a display.
        if privateAPIsEnabled, case .supported = gamma {
            return .gamma
        }
        if privateAPIsEnabled, case .supported = colorFilter {
            return .colorFilter
        }
        if case .supported = overlay { return .overlay }
        return .off
    }

    private func mapToDDCCaps(_ cap: Capability<Void>) -> Capability<DDCColorCaps> {
        switch cap {
        case .supported:                 return .supported(DDCColorCaps(supportsRGBGain: true))
        case let .unsupported(reason):   return .unsupported(reason: reason)
        case let .unknown(reason):       return .unknown(reason: reason)
        }
    }

    // MARK: Publishing

    private func publish() {
        let snapshot = box.value
        for continuation in continuations.values {
            continuation.yield(snapshot)
        }
    }

    private func finishContinuations() {
        for continuation in continuations.values {
            continuation.finish()
        }
        continuations.removeAll()
    }
}

/// A fixed instant, place and calendar for the schedule, injected by tests.
struct TestScheduleContext {
    let date: Date
    let coordinate: TimeZoneCoordinates.Coordinate
    let calendar: Calendar
}

// MARK: - WarmthStateBox (engine-private mutable container)

/// Bundles the observable `WarmthState` with engine-private fields that aren't part of the
/// published surface (the warmest-point and the excluded-app set).
private struct WarmthStateBox {
    var value: WarmthState
    var excludedApps: Set<String> = []
    var userCoordinate: TimeZoneCoordinates.Coordinate? = nil
    /// The opt-in late-night stage of Sunset mode. Nil = off.
    var lateNight: LateNightStage? = nil
    /// Set only by tests, to resolve the schedule against a fixed instant and place.
    var testScheduleContext: TestScheduleContext? = nil
    /// The frontmost app's bundle id reported by the app-side `FrontmostAppMonitor` (nil = none /
    /// unresolvable). Engine-private — not part of the published surface.
    var frontmostBundleID: String? = nil
    /// The `CGDirectDisplayID`s the frontmost app's on-screen windows occupy, computed permission-free
    /// by the app-side bridge. `nil` = "all displays" (single-display / unresolved fallback).
    /// Consulted for an excluded app's suspend and for the published `isFrontAppFullScreenPaused`.
    /// Engine-private.
    var frontmostDisplayIDs: Set<CGDirectDisplayID>? = nil
    /// Derived: whether `frontmostBundleID` is in `excludedApps`. When true the engine suspends warmth
    /// on the excluded app's display(s) (`suspendedDisplayIDs`), independent of (and composing with)
    /// hold-to-reveal.
    var isExcludedAppFrontmost: Bool = false
    /// Derived: the `CGDirectDisplayID`s to suspend while an excluded app is frontmost. `nil` = all
    /// displays (whole-app suspend / single-display fallback, == legacy behaviour); a set = only those
    /// monitors. Empty set suspends nothing. Engine-private.
    var suspendedDisplayIDs: Set<CGDirectDisplayID>? = nil
    /// Displays the frontmost window covers. Empty means "not fullscreen" — never "suspend everything".
    /// A missing window list must not drop warmth.
    var fullScreenDisplayIDs: Set<CGDirectDisplayID> = []
    var timedPause: TimedPause?
    var pausesForFullScreen: Bool = false
}

// MARK: - NoopBackend (test-support neutral layer)

/// A neutral `WarmthBackend` that fills an absent layer in `WarmthEngine.test(...)`. Overlay is the
/// universal floor so it classifies as supported; other methods classify as not-yet-probed. Apply
/// and reset are no-ops. Internal — never wired in production.
struct NoopBackend: WarmthBackend {
    let method: DisplayMethod
    func classify(_ identity: DisplayIdentity) async -> Capability<Void> {
        method == .overlay ? .supported(()) : .unsupported(reason: .notYetProbed)
    }
    func apply(_ kelvin: Kelvin, to identity: DisplayIdentity) async throws {}
    func reset(_ identity: DisplayIdentity) async throws {}
}

// MARK: - Store-safe adapter seams

package protocol WarmthSnapshotStore: Sendable {
    func setDirty(_ dirty: Bool, for key: String) async throws
    func dirtyKeys() async throws -> Set<String>
}

package actor NoopWarmthSnapshotStore: WarmthSnapshotStore {
    package init() {}
    package func setDirty(_ dirty: Bool, for key: String) {}
    package func dirtyKeys() -> Set<String> { [] }
}

package protocol NightShiftStateFollowing: Sendable {
    var currentlyActive: Capability<Bool> { get }
    func start(onChange: (@Sendable () -> Void)?)
    func stop()
}

package final class NoopNightShiftFollower: NightShiftStateFollowing {
    package init() {}
    package var currentlyActive: Capability<Bool> { .unknown(reason: .privateSymbolUnavailable) }
    package func start(onChange: (@Sendable () -> Void)? = nil) {}
    package func stop() {}
}
