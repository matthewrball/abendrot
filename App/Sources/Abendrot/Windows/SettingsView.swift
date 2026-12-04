import AppKit
import SwiftUI

// MARK: - SettingsTab

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, warmth, pause, displays, advanced, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .warmth: return "Warmth"
        case .pause: return "Pause"
        case .displays: return "Displays"
        case .advanced: return "Advanced"
        case .about: return "About"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .warmth: return "sunset"
        case .pause: return "pause.circle"
        case .displays: return "display.2"
        case .advanced: return "slider.horizontal.3"
        case .about: return "info.circle"
        }
    }
}

// MARK: - SettingsView
//
// The Settings window body: a compact window with tabs General / Warmth / Pause / Displays /
// Advanced / About (#35). Each tab fits the window in its usual state; a longer one (the
// late-night stage switched on, three or more displays) scrolls inside the detail column while
// the window and sidebar stay put. Hosted by the programmatic `SettingsWindowController` so the
// "frosted ember" glass chrome renders (a SwiftUI `Window` scene resets `.fullSizeContentView`).
struct SettingsView: View {
    static let sidebarWidth: CGFloat = 150
    /// The view's size below the window's transparent title bar (#35). The window adds the title
    /// bar's height on top, 28 points before macOS 26 and 32 on it, for a window of about 600 x 470.
    static let contentSize = CGSize(width: 600, height: 442)

    @ObservedObject var model: AppModel
    /// Screenshot harness only: render the detail column without its ScrollView so the shot shows
    /// the tab's natural height, which is how the harness proves a tab fits the window.
    var scrolls: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedTab: SettingsTab?
    /// True after a click moves focus. Cleared on a key-driven focus change so the
    /// quiet stroke is keyboard-only and a click cannot leave a ring behind.
    @State private var suppressFocusChrome = false

    private var visibleTabs: [SettingsTab] {
        SettingsTab.allCases.filter { tab in
            if tab == .displays {
                if model.state.displays.count > 1 { return true }
                if let singleDisplay = model.state.displays.first {
                    return model.isTintOnly(singleDisplay) || singleDisplay.lastError?.method == .colorFilter
                }
                return false
            }
            return true
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                VStack(spacing: 2) {
                    ForEach(visibleTabs) { tab in
                        SettingsSidebarButton(
                            tab: tab,
                            titleText: tab == .displays && model.state.displays.count == 1 ? "Display" : tab.title,
                            isSelected: model.settingsTab == tab,
                            reduceMotion: reduceMotion,
                            showsKeyboardFocus: focusedTab == tab && !suppressFocusChrome,
                            focusedTab: $focusedTab
                        ) {
                            if NSApp.currentEvent?.type != .keyDown {
                                suppressFocusChrome = true
                            }
                            focusedTab = tab
                            withAnimation(Theme.Motion.controlReveal(reduceMotion: reduceMotion)) {
                                model.settingsTab = tab
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 10)

                Spacer(minLength: 12)
                // Hide the sidebar branding on About (it duplicates the About-page header). Animate
                // offset+opacity on an always-present view rather than a conditional transition, so the
                // slide-OUT (entering About) is exactly as smooth as the slide-IN (leaving) — a SwiftUI
                // removal transition snapped instead of sliding . Stays in the layout (offset
                // off-screen + faded) so nothing reflows.
                SidebarBranding()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(model.settingsTab == .about ? 0 : 1)
                    .offset(x: model.settingsTab == .about ? -200 : 0)
                    .accessibilityHidden(model.settingsTab == .about)   // off-screen: leave the focus order
                    .animation(Theme.Motion.controlReveal(reduceMotion: reduceMotion), value: model.settingsTab)
            }
            .frame(width: Self.sidebarWidth)
            .frame(maxHeight: .infinity)

            Divider()

            if scrolls {
                ScrollView { detailColumn }
                    // A fresh scroll position per tab, so a deep link never opens part-way down.
                    .id(model.settingsTab)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                detailColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(minWidth: Self.contentSize.width, minHeight: Self.contentSize.height)
        .background(FrostBackground())
        .onChange(of: focusedTab) { _ in
            if NSApp.currentEvent?.type == .keyDown {
                suppressFocusChrome = false
            }
        }
    }

    private var detailColumn: some View {
        tabBody
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var tabBody: some View {
        switch model.settingsTab {
        case .general: GeneralTab(model: model)
        case .warmth: WarmthTab(model: model)
        case .pause: PauseTab(model: model)
        case .displays: DisplaysTab(model: model)
        case .advanced: AdvancedTab(model: model)
        case .about: AboutTab()
        }
    }
}

// MARK: - Sidebar row

private struct SettingsSidebarButton: View {
    let tab: SettingsTab
    let titleText: String
    let isSelected: Bool
    let reduceMotion: Bool
    let showsKeyboardFocus: Bool
    var focusedTab: FocusState<SettingsTab?>.Binding
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Label {
                Text(titleText)
                    .font(Theme.Typography.ui(12.5, weight: .semibold))
                    .lineLimit(1)
                    .allowsTightening(true)
                    .minimumScaleFactor(0.9)
                    .fixedSize(horizontal: true, vertical: false)
            } icon: {
                Image(systemName: tab.icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 22)
            }
            .labelStyle(.titleAndIcon)
            .foregroundStyle(isSelected ? Theme.Color.inkOnAccent : Theme.Color.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .padding(.horizontal, 8)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .focused(focusedTab, equals: tab)
        .modifier(SidebarFocusEffectDisabled())
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(backgroundFill)
        )
        .onHover { isHovered = $0 }
        .animation(Theme.Motion.controlReveal(reduceMotion: reduceMotion), value: isSelected)
        .animation(Theme.Motion.controlReveal(reduceMotion: reduceMotion), value: isHovered)
        .overlay {
            if showsKeyboardFocus {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.Color.lineStrong, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var backgroundFill: Color {
        if isSelected { return Theme.Color.accent }
        if isHovered { return Theme.Color.textPrimary.opacity(0.08) }
        return .clear
    }
}

/// System focus ring is the purple rectangle. Hide it on macOS 14+ without dropping the row
/// from the key view loop; the lineStrong stroke is the keyboard indicator.
private struct SidebarFocusEffectDisabled: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.focusEffectDisabled()
        } else {
            content
        }
    }
}

// MARK: - Tab header

// Internal (not private) so the per-tab files share it.
struct TabHeader: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(Theme.Typography.ui(15, weight: .semibold))
                .foregroundStyle(Theme.Color.textPrimary)
            Text(subtitle)
                .font(Theme.Typography.ui(11.5))
                .foregroundStyle(Theme.Color.textMuted)
        }
        .padding(.bottom, 4)
    }
}

/// "Built by Matthew Ball" → matthewball.me. The name is always underlined so it reads as a link, and
/// it brightens on hover (same hue) for a clear, colour-preserving affordance. Shared by the Settings
/// sidebar footer (11) and the About page (11.5) so the two stay congruent — `fontSize` is the only
/// difference between the two placements.
struct BylineLink: View {
    var fontSize: CGFloat = 11
    @State private var hovering = false
    var body: some View {
        Link(destination: URL(string: "https://matthewball.me/")!) {
            (Text("Built by ") + Text("Matthew Ball").underline())
                .font(Theme.Typography.ui(fontSize))
                .foregroundStyle(Theme.Color.textMuted)
                .opacity(hovering ? 1 : 0.85)
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct SidebarBranding: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            AppIconView()
                .frame(width: 24, height: 24)
            Text("Abendrot")
                .font(Theme.Typography.serif(13))
                .foregroundStyle(Theme.Color.textPrimary)
            BylineLink(fontSize: 10.5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
        .overlay(alignment: .top) {
            DividerLine()
        }
    }
}

// MARK: - Preview

#Preview("Settings") {
    SettingsView(model: AppModel(previewState: MockWarmthState.warming))
}
