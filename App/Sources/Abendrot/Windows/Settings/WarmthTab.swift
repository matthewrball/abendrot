import SwiftUI
import WarmthKit

/// Settings → Warmth: how warm, and when. The first card is the popover's "how it warms" unit
/// (the master switch, the same warm slider, Cozy mode); the second is the schedule (Mode, then
/// Location and the late-night stage in Sunset). The schedule hides with the master switch, as in
/// the popover. In Sunset the slider edits the evening maximum; the menu bar only shows the live,
/// clock-owned warmth.
struct WarmthTab: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TabHeader(title: "Warmth", subtitle: "How warm, and when.")

            // Unclipped, like the schedule card, so neither clips the other's overlays.
            SettingsCard(clips: false) {
                SettingsRow(title: "Warm my displays") {
                    WarmthPowerSwitch(isOn: enabledBinding, accessibilityLabel: "Warm my displays")
                }
                if model.state.isEnabled {
                    CardDivider()
                    WarmSlider(
                        strength: Binding(
                            get: { model.state.globalWarmth.strength },
                            set: { model.setGlobalWarmth($0) }
                        ),
                        model: model,
                        headerTitle: isSunset ? "Maximum warmth" : "Warmth",
                        kelvin: model.globalKelvin,
                        inlineReadout: true,
                        cozy: isCozy
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .transition(.opacity)
                }
                CardDivider()
                CozyRow(model: model)
            }
            .focusCue(model.maximumWarmthFocusRequest, inset: 4) { request in
                if model.maximumWarmthFocusRequest == request { model.maximumWarmthFocusRequest = nil }
            }

            if model.state.isEnabled {
                // Unclipped: the Location field's suggestions open above its row, over the card
                // above, which is drawn first.
                SettingsCard(clips: false) {
                    SettingsRow(title: "Mode", subtitle: ScheduleModeOption(model.state.scheduleMode).subtitle) {
                        ModeControl(
                            selection: Binding(
                                get: { ScheduleModeOption(model.state.scheduleMode) },
                                set: { model.setScheduleMode($0.toScheduleMode()) }
                            ),
                            horizontal: true
                        )
                        .frame(width: 200)
                    }
                    // Location only matters for Sunset (it estimates your sunset time).
                    if isSunset {
                        CardDivider()
                        SettingsRow(title: "Location", subtitle: model.todaysSunsetReadout) {
                            CityAutocomplete(model: model, opensUpward: true, dropdownWidth: 240)
                                .frame(width: 180, alignment: .leading)
                        }
                        .zIndex(1)
                        CardDivider()
                        // Sunset's opt-in second stage sits with the sunset it extends.
                        LateNightSection(model: model)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
        .animation(Theme.Motion.controlReveal(reduceMotion: reduceMotion), value: model.state.isEnabled)
        .animation(Theme.Motion.warm(reduceMotion: reduceMotion), value: ScheduleModeOption(model.state.scheduleMode))
        .toggleStyle(.switch)
        .tint(Theme.Color.accent)
    }

    private var isSunset: Bool {
        ScheduleModeOption(model.state.scheduleMode) == .followSunset
    }

    private var isCozy: Bool {
        model.state.warmestPoint.value < Kelvin.everydayWarmest.value
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { model.state.isEnabled },
            set: { model.setEnabled($0) }
        )
    }
}

/// Cozy mode as a card row. The popover and onboarding use the compact `CozyModeControl` card.
private struct CozyRow: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Derived from the actual warmest point so the switch can never disagree with the engine.
    private var isCozy: Bool { model.state.warmestPoint.value < Kelvin.everydayWarmest.value }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(
                systemImage: isCozy ? "flame.fill" : "flame",
                lit: isCozy,
                title: "Cozy mode",
                subtitle: "The warmest setting, past 1900 K toward candlelight."
            ) {
                SettingsSwitch(isOn: Binding(get: { isCozy }, set: { model.setCozy($0) }), label: "Cozy mode")
            }
            if isCozy {
                CardDivider()
                Text(CozyModeControl.scienceNote)
                    .font(Theme.Typography.ui(11))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .transition(.opacity)
            }
        }
        .animation(Theme.Motion.warm(reduceMotion: reduceMotion), value: isCozy)
    }
}
