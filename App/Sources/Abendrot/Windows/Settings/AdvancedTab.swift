import SwiftUI
import AppKit
import WarmthKit

// MARK: - Advanced

/// Settings → Advanced: the Reveal True Color shortcut and the emergency restore. Rarely changed,
/// so it stays short.
struct AdvancedTab: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TabHeader(title: "Advanced", subtitle: "The reveal shortcut and troubleshooting.")

            SettingsGroup("Reveal True Color", footnote: revealFootnote) {
                SettingsCard {
                    SettingsRow(systemImage: "keyboard", title: "Keyboard shortcut", subtitle: "Click to record — default ⌥⌘T") {
                        RevealShortcutRecorder()
                    }
                    CardDivider()
                    SettingsRow(title: "Behavior") {
                        BrandSegmentedControl(
                            options: RevealMode.allCases,
                            selection: Binding(get: { model.revealMode }, set: { model.setRevealMode($0) }),
                            label: { $0 == .hold ? "Hold" : "Toggle" }
                        )
                        .frame(width: 170)
                    }
                }
            }

            SettingsGroup("Troubleshooting") {
                RestoreCard(model: model)
            }
        }
    }

    private var revealFootnote: String {
        model.revealMode == .hold
            ? "Hold the shortcut to reveal true color; release to ease warmth back."
            : "Press the shortcut to turn warmth off, and again to bring it back."
    }
}

// MARK: - Troubleshooting

/// The emergency reset. It turns warmth off and forcefully restores every display layer (gamma,
/// overlay, color filter and hardware), which turning warmth off alone does not. It stays available
/// while warmth is off, because that is when stuck colors are noticed.
private struct RestoreCard: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirming = false

    private var multiple: Bool { model.state.displays.count > 1 }

    var body: some View {
        SettingsCard {
            if confirming {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(confirmTitle)
                            .font(Theme.Typography.ui(13, weight: .semibold))
                            .foregroundStyle(Theme.Color.textPrimary)
                        Text("Use this if colors stay tinted after a crash or display change.")
                            .font(Theme.Typography.ui(12))
                            .foregroundStyle(Theme.Color.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("Cancel") { setConfirming(false) }
                        .buttonStyle(.liquidGlass)
                        .keyboardShortcut(.cancelAction)
                    Button("Restore", role: .destructive) {
                        model.setEnabled(false)
                        model.restoreAllDisplays()
                        setConfirming(false)
                    }
                    .buttonStyle(.liquidGlass)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .transition(.opacity)
            } else {
                SettingsRow(
                    systemImage: "arrow.counterclockwise",
                    title: multiple ? "Restore displays to True Color" : "Restore display to True Color",
                    // The confirm step says it turns warmth off.
                    subtitle: "Emergency reset if your screen stays tinted."
                ) {
                    Button("Restore…") { setConfirming(true) }
                        .buttonStyle(.liquidGlass)
                }
                .transition(.opacity)
            }
        }
    }

    private var confirmTitle: String {
        let target = multiple ? "your displays" : "your display"
        return model.state.isEnabled ? "Turn warmth off and reset \(target)?" : "Reset \(target)?"
    }

    private func setConfirming(_ value: Bool) {
        withAnimation(Theme.Motion.warm(reduceMotion: reduceMotion)) { confirming = value }
    }
}
