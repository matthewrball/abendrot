import SwiftUI
import ServiceManagement

/// Settings → General: startup, sounds, updates and the evening statistics. How warm and when
/// lives in Warmth; when Abendrot pauses lives in Pause.
struct GeneralTab: View {
    @ObservedObject var model: AppModel
    @AppStorage("launchAtLogin") private var launchAtLogin = false
    @AppStorage("softConfirmationTone") private var softTone = true
    @State private var launchAtLoginError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TabHeader(title: "General", subtitle: "Startup, sounds, updates and your evenings so far.")

            SettingsGroup("", footnote: launchAtLoginError) {
                SettingsCard {
                    SettingsRow(title: "Launch at login") {
                        SettingsSwitch(isOn: launchAtLoginBinding, label: "Launch at login")
                            .disabled(!supportsLaunchAtLogin)
                    }
                    CardDivider()
                    // Show-in-menu-bar with clear re-entry.
                    SettingsRow(title: "Show icon in menu bar") {
                        SettingsSwitch(isOn: showInMenuBarBinding, label: "Show icon in menu bar")
                    }
                    CardDivider()
                    SettingsRow(title: "Sounds") {
                        SettingsSwitch(isOn: soundsBinding, label: "Sounds")
                    }
                }
            }

            SettingsGroup("Updates") {
                SettingsCard {
                    UpdateSettingsView(model: model, showsSectionLabel: false)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                }
            }

            SettingsGroup("Your evenings") {
                EveningsCard(model: model)
            }
        }
        .toggleStyle(.switch)
        .tint(Theme.Color.accent)
        .onAppear {
            // Reflect the real login-item state, which can change outside the app
            // (System Settings → General → Login Items), so the toggle never lies.
            if #available(macOS 13.0, *) {
                launchAtLogin = SMAppService.mainApp.status == .enabled
            } else {
                launchAtLogin = false
            }
            launchAtLoginError = nil
        }
    }

    /// Register/unregister the app as a login item via ServiceManagement. Reverts the
    /// stored toggle and surfaces a message if the system call fails (e.g. the user
    /// has the item disabled in System Settings, which requires their approval).
    private func setLaunchAtLogin(_ enable: Bool) {
        launchAtLoginError = nil
        guard #available(macOS 13.0, *) else {
            launchAtLogin = false
            launchAtLoginError = "Launch at login requires macOS 13 or later."
            return
        }
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            model.playSoftToggleTone(on: enable)
        } catch {
            // Roll the toggle back to the system's actual state and explain why.
            launchAtLogin = SMAppService.mainApp.status == .enabled
            launchAtLoginError = "Couldn't \(enable ? "enable" : "disable") launch at login: \(error.localizedDescription)"
        }
    }

    private var supportsLaunchAtLogin: Bool {
        if #available(macOS 13.0, *) { return true }
        return false
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(get: { launchAtLogin }, set: { newValue in
            guard newValue != launchAtLogin else { return }
            launchAtLogin = newValue
            setLaunchAtLogin(newValue)
        })
    }

    private var showInMenuBarBinding: Binding<Bool> {
        Binding(get: { model.showInMenuBar }, set: { newValue in
            guard newValue != model.showInMenuBar else { return }
            model.showInMenuBar = newValue
            model.playSoftToggleTone(on: newValue)
        })
    }

    private var soundsBinding: Binding<Bool> {
        Binding(get: { softTone }, set: { newValue in
            guard newValue != softTone else { return }
            if !newValue { model.playSoftToggleTone(on: false) }
            softTone = newValue
            if newValue { model.playSoftToggleTone(on: true) }
        })
    }
}

/// How long Abendrot has warmed this Mac and how many sunsets it has warmed through. The total
/// ticks live while the tab is open; `AppModel` owns the accrual.
private struct EveningsCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        SettingsCard {
            HStack(alignment: .center, spacing: 18) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    HStack(alignment: .top, spacing: 18) {
                        stat("Warmed your Mac for", model.warmedDurationString)
                        stat("Warm sunsets", "\(model.warmSunsetCount)")
                    }
                }
                Spacer(minLength: 8)
                Button(role: .destructive) { model.resetStatistics() } label: {
                    Text("Reset statistics")
                }
                .buttonStyle(.liquidGlass)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(Theme.Typography.ui(11.5))
                .foregroundStyle(Theme.Color.textMuted)
            Text(value)
                .font(Theme.Typography.serif(20))
                .monospacedDigit()
                .foregroundStyle(Theme.Color.accentText)
        }
        .accessibilityElement(children: .combine)
    }
}
