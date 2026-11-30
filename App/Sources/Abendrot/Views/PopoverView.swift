import SwiftUI
import AppKit
import WarmthKit

// MARK: - PopoverView
//
// The everyday menu-bar surface. Left-click shows the simple
// controls; ⌥-click / right-click expands the SAME glass to the advanced power rows
// (the "liquid expansion" — the popover grows, it does not open a new window).
//
// Simple view (while warming): the global warmth slider, then the schedule Mode control —
// both reveal/hide with the master toggle. Per-display "Override" rows now live in the
// advanced (⌥-click) expansion, not here. The app-level "can only tint" banner stays at the
// top of the simple view.
//
// Renders entirely from `AppModel.state` (a contract `WarmthState`). All mutations go
// back through `AppModel` → `WarmthEngine`.
struct PopoverView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            DividerLine().padding(.vertical, 14)

            // Upfront honesty: if the whole Mac can't truly warm anything, say so.
            if allDisplaysTintOnly {
                IncompatibilityNotice()
                    .padding(.bottom, 16)
            }

            masterToggle
                // When collapsed, zero bottom padding so the lone toggle sits centered between the
                // header and footer dividers (each contributes 14pt) instead of bottom-heavy.
                .padding(.bottom, model.state.isEnabled ? 16 : 0)

            // The warmth readout + the schedule Mode control are only meaningful while warming is on
            // the master toggle owns on/off — so they hide and re-reveal together with a soft
            // scale-fade. (Per-display "Override" rows live in the Advanced section now.)
            if model.state.isEnabled {
                let locked = model.isWarmthLockedInSunset
                let paused = model.state.timedPause != nil
                let hold = paused ? nil : model.standingHold
                let neutral = paused || hold != nil
                let readoutKelvin = locked ? model.liveKelvin : model.globalKelvin
                VStack(alignment: .leading, spacing: 0) {
                    // While paused, or while the app in front holds every screen neutral (#40), the
                    // screen is neutral. Do not present the schedule's Kelvin or blue-light figure
                    // as if they were applied: the readout says why instead, in the same space, so
                    // a Pause or Resume click never moves the controls below it.
                    WarmSlider(
                        strength: locked ? sunsetLiveBinding : globalWarmthBinding,
                        model: model,
                        headerTitle: neutral ? "Neutral now" : (locked ? "Current warmth" : "Warmth"),
                        kelvin: readoutKelvin,
                        neutralReadout: neutralReadout(paused: paused, hold: hold, kelvin: readoutKelvin),
                        showsTrack: !locked,
                        cozy: isCozy
                    )
                    .zIndex(1)
                    .padding(.bottom, locked ? 0 : 7)
                    if locked {
                        sunsetLockCaption(neutral: neutral)
                            .padding(.top, 10)
                            .transition(.opacity)
                    }
                    modeSection
                        .padding(.top, 16)
                    if !locked || model.isWarmingActive || paused {
                        // Manual always offers Cozy. Sunset offers it while warming, and while a
                        // timed pause is holding the screen neutral, so the returning warmth stays editable.
                        CozyModeControl(model: model, showsSectionLabel: false, showsExplanation: false)
                            .padding(.top, 16)
                            .transition(.opacity)
                    }
                    SessionPauseControl(model: model)
                        .padding(.top, 16)
                }
                .transition(.softReveal)
                // Caption crossfades while the popover shell keeps a steady natural height.
                .animation(Theme.Motion.controlReveal(reduceMotion: reduceMotion), value: locked)
            }

            // Advanced "liquid expansion" — the glass grows to hold power rows.
            if model.isAdvancedExpanded {
                AdvancedExpansion(model: model)
                    // Match the breathing room the collapsed state has above the footer divider, so
                    // the gap above the advanced section's first divider isn't tight.
                    .padding(.top, 14)
                    .transition(.advancedExpansion)
            }

            DividerLine().padding(.vertical, 14)
            footer
        }
        .padding(20)
        .frame(width: 330)
        // Always the content's own height. Otherwise the popover can open a couple of points short and
        // SwiftUI shrinks the Mode labels to fit, then restores them after the advanced section collapses.
        .fixedSize(horizontal: false, vertical: true)
        // Big corner hit targets: the whole TOP-RIGHT corner opens Settings; the whole
        // BOTTOM-RIGHT corner toggles the advanced expansion. Overlays pinned to the card's actual
        // corners (added after `.padding(20)`, so they reach the real edges, over the padding) and they
        // keep the header/footer rows at their natural height. The visible glyphs live in `header`/
        // `footer`. The Quit ⎋ (bottom-LEFT) is deliberately NOT enlarged — an intentional, hard-to-undo
        // action we must not invite by accident.
        .overlay(alignment: .topTrailing) {
            Button { SettingsWindowController.show(model: model, tab: .general) } label: {
                Color.clear.frame(width: 96, height: 52).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(PopoverClickFocusRingSuppressed())
            .accessibilityLabel("Settings")
        }
        .overlay(alignment: .bottomTrailing) {
            Button {
                withAnimation(Theme.Motion.warm(reduceMotion: reduceMotion)) {
                    model.toggleAdvanced()
                }
            } label: {
                Color.clear.frame(width: 104, height: 56).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isAdvancedExpanded ? "Collapse advanced" : "Show advanced")
        }
        .animation(Theme.Motion.warm(reduceMotion: reduceMotion), value: model.isAdvancedExpanded)
        .animation(Theme.Motion.controlReveal(reduceMotion: reduceMotion), value: model.state.isEnabled)
        .glassSurface(.popover)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            AppIconView()
                .frame(width: 22, height: 22)
            Text("Abendrot")
                .font(Theme.Typography.serif(15))
                .foregroundStyle(Theme.Color.textPrimary)
            Spacer()
            // Settings indicator (top-right). The whole top-right CORNER is the hit target — an overlay
            // on the card (see `body`) that reaches the card edges and opens Settings DIRECTLY via
            // `SettingsWindowController` (not SwiftUI `openSettings()`, which routes through a hidden 1×1
            // scene window that lingers and breaks reopen). This is just the visual glyph.
            Image(systemName: "gearshape")
                .foregroundStyle(Theme.Color.textMuted)
                .accessibilityHidden(true)
        }
    }

    // MARK: Master toggle

    private var masterToggle: some View {
        HStack {
            // Singular when there's a single screen (no external monitors), plural otherwise.
            Text(model.state.displays.count == 1 ? "Warm my display" : "Warm my displays")
                .font(Theme.Typography.ui(13, weight: .semibold))
                .foregroundStyle(Theme.Color.textPrimary)
            Spacer()
            WarmthPowerSwitch(
                isOn: enabledBinding,
                accessibilityLabel: model.state.displays.count == 1 ? "Warm my display" : "Warm my displays"
            )
        }
    }

    // MARK: Schedule mode

    /// The global schedule Mode, shown in the simple view directly under the warmth slider. Reveals
    /// and hides with the master toggle (it lives inside the `isEnabled` `.softReveal` group).
    /// Defaults to Sunset until the user picks here. Per-display "Override" rows live in the advanced
    /// (⌥-click) expansion now, not in the simple view.
    /// Manual returns to a fixed Kelvin. Sunset does not: a one-hour pause ends wherever the ramp
    /// is then, and a sunrise pause ends after the morning ramp, so warmth returns at the next sunset.
    private func pausedReturnCaption(kelvin: Kelvin) -> String {
        if model.state.scheduleMode == .alwaysOn {
            return "Returns to \(kelvin.displayValue.formatted())K when the pause ends."
        }
        if model.state.scheduleMode == .followSystemNightShift {
            if model.state.timedPause?.kind == .untilSunrise {
                return "Warmth returns at sunset."
            }
            return "Warmth follows your schedule when the pause ends."
        }
        return "Warmth stays off when the pause ends."
    }

    private func neutralReadout(
        paused: Bool, hold: PausePolicy.StandingHold?, kelvin: Kelvin
    ) -> WarmSlider.NeutralReadout? {
        if paused { return .init(headline: "True color", caption: pausedReturnCaption(kelvin: kelvin)) }
        if let hold { return .init(headline: "True color", caption: standingHoldCaption(hold)) }
        // Warm: the Kelvin readout itself.
        return nil
    }

    /// Says why every screen is neutral. It names the cause, not when warmth returns: leaving the
    /// app may not end a full-screen pause that another window holds.
    private func standingHoldCaption(_ hold: PausePolicy.StandingHold) -> String {
        switch hold {
        case .appInFront:
            guard let id = model.frontAppBundleID else { return "Paused while this app is in front." }
            return "Paused while \(AppIdentity.name(for: id)) is in front."
        case .fullScreen:
            return "Paused in full screen."
        }
    }

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Mode")
            ModeControl(
                selection: Binding(
                    get: { ScheduleModeOption(model.state.scheduleMode) },
                    set: { model.setScheduleMode($0.toScheduleMode()) }
                ),
                compact: true
            )
        }
    }

    /// Cozy mode on when the warmest point dips below the everyday 1900K ceiling — drives the slider's
    /// fireball thumb / "Warmest" label / 99% reading so the slider agrees with the Cozy card below it.
    private var isCozy: Bool { model.state.warmestPoint.value < Kelvin.everydayWarmest.value }

    // MARK: Incompatibility ("can only be tinted") detection

    /// True when there is ≥1 display and EVERY connected display can only be tinted — the whole
    /// Mac/OS can't truly warm anything, so we say so up front with a banner. The per-display
    /// tint-only test (`model.isTintOnly`) is shared with the moved per-display rows in the advanced
    /// expansion (DRY — single source of truth on `AppModel`).
    private var allDisplaysTintOnly: Bool {
        let displays = model.state.displays
        return !displays.isEmpty && displays.allSatisfy(model.isTintOnly)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            // Quit — the ⎋ (escape) glyph, not a power symbol (which reads like an on/off switch and
            // gets confused with warming on/off). Routes through NSApp.terminate →
            // applicationShouldTerminate, which neutral-resets every display before exit (contract
            //). LSUIElement agents have no app menu, so this is the Quit affordance; ⌘Q also works.
            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "escape")
                    .foregroundStyle(Theme.Color.textMuted)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("q", modifiers: .command)
            .help("Quit Abendrot")
            .accessibilityLabel("Quit Abendrot")

            Spacer()

            // Subtle reveal hint — only while warming is on (reveal does nothing when off).
            if model.state.isEnabled {
                Text("Reveal True Color: ⌥⌘T (\(model.revealMode.rawValue.capitalized))")
                    .font(Theme.Typography.ui(10.5))
                    .foregroundStyle(Theme.Color.textFaint)
            }

            Spacer()

            // Advanced disclosure indicator (bottom-right). The whole bottom-right CORNER is the hit
            // target — an overlay on the card (see `body`); this is just the visual chevron, rotating
            // 180° when open.
            Image(systemName: "chevron.down")
                .rotationEffect(.degrees(model.isAdvancedExpanded ? 180 : 0))
                .foregroundStyle(Theme.Color.textMuted)
                .accessibilityHidden(true)
        }
    }

    // MARK: Bindings (view ↔ AppModel intents)

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { model.state.isEnabled },
            set: { model.setEnabled($0) }
        )
    }

    private var globalWarmthBinding: Binding<Double> {
        Binding(get: { model.state.globalWarmth.strength }, set: { model.setGlobalWarmth($0) })
    }

    /// Read-only binding for the locked Sunset slider — tracks the warmth being applied right now
    /// (the time-of-day ramp). The setter is a no-op: warmth isn't hand-set from the popover in Sunset.
    private var sunsetLiveBinding: Binding<Double> {
        Binding(get: { model.state.resolvedWarmth.strength }, set: { _ in })
    }

    /// With the evening at zero and a late-night stage on, the first warmth comes before bedtime.
    private var sunsetNeutralCaption: String {
        model.lateNightEnabled && model.eveningKelvin >= .neutral
            ? "Neutral now. Warmth eases in before bedtime."
            : "Neutral now. Warmth eases in around sunset."
    }

    /// Explains the locked slider and links to the editable maximum (Settings → General). While the
    /// screen is neutral the readout says when warmth returns, so this line only describes the mode:
    /// a pause can span tonight's sunset.
    private func sunsetLockCaption(neutral: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(model.state.isScheduleActiveNow || neutral
                 ? ScheduleModeOption.followSunset.subtitle
                 : sunsetNeutralCaption)
                .font(Theme.Typography.ui(11))
                .foregroundStyle(Theme.Color.textFaint)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                model.maximumWarmthFocusRequest = UUID()
                SettingsWindowController.show(model: model, tab: .general)
            } label: {
                HStack(spacing: 3) {
                    Text("Adjust your maximum in Settings")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .font(Theme.Typography.ui(11, weight: .medium))
                .foregroundStyle(Theme.Color.accentText)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Settings to adjust your maximum warmth")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Advanced expansion transition

private extension AnyTransition {
    /// The glass "grows": new rows fade in with a short drop. Not `.move(edge: .top)`: that started
    /// the rows a full section height up, drawn over the app and full-screen rows above them.
    /// 6 pt stays inside the section's own 14 pt top padding.
    static var advancedExpansion: AnyTransition {
        .asymmetric(
            insertion: .opacity.combined(with: .offset(y: -6)),
            removal: .opacity
        )
    }

    /// A soft, premium appear/disappear: a gentle scale-from-top + fade, used for the warmth group
    /// (slider + per-display rows) dropping in/out when warming toggles.
    static var softReveal: AnyTransition {
        .modifier(active: SoftRevealModifier(visible: false), identity: SoftRevealModifier(visible: true))
    }
}

/// The active/identity states `softReveal` interpolates between: a small scale-from-top + fade.
/// Deliberately NO blur — animating blur radius per frame over the slider + display rows is the main
/// source of jank; opacity + a light transform is GPU-cheap and reads as a smooth drop-down.
private struct SoftRevealModifier: ViewModifier {
    let visible: Bool
    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1 : 0)
            .scaleEffect(visible ? 1 : 0.98, anchor: .top)
    }
}

/// NSPopover does not tab-traverse; a click focus ring on this hit target is stray chrome.
private struct PopoverClickFocusRingSuppressed: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.focusEffectDisabled()
        } else {
            content
        }
    }
}

// MARK: - IncompatibilityNotice

/// Explains Abendrot's fallback when no connected display has a supported standard warming path.
/// Capability classification describes Abendrot's current support, not the Mac's physical limits.
private struct IncompatibilityNotice: View {
    @State private var showWhy = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let ink = Theme.Color.inkOnAccent
    private let summary = "Abendrot uses Screen tint here"
    private let explanation = "Abendrot’s other warming methods are unavailable or unverified for this setup. Screen tint adds a warm overlay to your displays."

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .font(Theme.Typography.ui(12))
                    .foregroundStyle(ink)
                VStack(alignment: .leading, spacing: 6) {
                    Text(summary)
                        .font(Theme.Typography.ui(11, weight: .semibold))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .help(explanation)
                    HStack(spacing: 6) {
                        Text(SystemInfo.summary)
                            .font(Theme.Typography.ui(10, weight: .medium))
                            .foregroundStyle(ink.opacity(0.75))
                        Spacer()
                        Button {
                            // Single animation source: the container's `.animation(value: showWhy)`
                            // below drives the reveal; an explicit withAnimation here would compound it.
                            showWhy.toggle()
                        } label: {
                            Text(showWhy ? "Hide" : "Why?")
                                .font(Theme.Typography.ui(10, weight: .semibold))
                                .foregroundStyle(ink)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showWhy ? "Hide explanation" : "Why does Abendrot use Screen tint?")
                    }
                }
            }

            if showWhy {
                Text(whyExplanation)
                    .font(Theme.Typography.ui(10.5))
                    .foregroundStyle(ink.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Color.accentHi, in: RoundedRectangle(cornerRadius: Theme.Radius.control - 1, style: .continuous))
        .animation(Theme.Motion.controlReveal(reduceMotion: reduceMotion), value: showWhy)
    }

    private var whyExplanation: String {
        #if APP_STORE
        "Abendrot’s compatibility checks select Screen tint when its other warming methods are unavailable or unverified for this setup. This describes Abendrot’s current support. macOS Night Shift may still be available."
        #else
        "Abendrot’s compatibility checks select Screen tint when its other warming methods are unavailable or unverified for this setup. This describes Abendrot’s current support. macOS Night Shift may still be available. External displays that support Hardware control offer another warming method in Settings → Displays."
        #endif
    }
}

// MARK: - Previews

#Preview("Simple — warming") {
    PopoverView(model: AppModel(previewState: MockWarmthState.warming))
        .padding(40)
        .background(Theme.Color.groundPlum)
}

#Preview("Simple — idle (fresh install)") {
    PopoverView(model: AppModel(previewState: MockWarmthState.idleSingleDisplay))
        .padding(40)
        .background(Theme.Color.groundPlum)
}
