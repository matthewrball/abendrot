import SwiftUI
import AppKit
import WarmthKit

/// Settings → Pause: when Abendrot shows true color instead of warmth. The full-screen switch,
/// the Paused apps list, and (direct download only) keeping the rest of a screen warm around a
/// paused app. The popover's Full screen switch and its app row edit the same settings, and its
/// "Paused apps" row deep-links here through `excludedAppsFocusRequest`.
struct PauseTab: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TabHeader(title: "Pause", subtitle: "When Abendrot shows true color instead of warmth.")

            SettingsCard {
                SettingsRow(
                    systemImage: "arrow.up.left.and.arrow.down.right",
                    title: "In full screen",
                    subtitle: "A screen shows true color while an app fills it."
                ) {
                    SettingsSwitch(
                        isOn: Binding(get: { model.state.pausesForFullScreen },
                                      set: { model.setPausesForFullScreen($0) }),
                        label: "Pause in full screen"
                    )
                }
            }

            SettingsGroup(footnote: explanation) {
                HStack(spacing: 6) {
                    SectionLabel("Paused apps")
                    Text("\(model.excludedApps.count)")
                        .font(Theme.Typography.ui(10.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Theme.Color.textMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .accessibilityLabel(model.excludedApps.count == 1 ? "1 app" : "\(model.excludedApps.count) apps")
                }
            } content: {
                PausedAppsCard(model: model)
                    .focusCue(model.excludedAppsFocusRequest) { request in
                        if model.excludedAppsFocusRequest == request { model.excludedAppsFocusRequest = nil }
                    }
            }

            #if !APP_STORE
            SettingsCard {
                SettingsRow(
                    title: "Keep other windows warm",
                    subtitle: "Only a paused app's windows show true color. The rest of its screen stays warm, except screens using hardware control.",
                    badge: "Experimental"
                ) {
                    SettingsSwitch(
                        isOn: Binding(get: { model.state.keepsOtherWindowsWarm },
                                      set: { model.setKeepsOtherWindowsWarm($0) }),
                        label: "Keep other windows warm"
                    )
                }
            }
            #endif
        }
    }

    private var explanation: String {
        #if APP_STORE
        "While one of these apps is in front, its screen shows true color. Other screens stay warm. Abendrot can't show true color in just one window."
        #else
        model.state.keepsOtherWindowsWarm
            ? "While one of these apps is in front, only its windows show true color."
            : "While one of these apps is in front, its screen shows true color. Other screens stay warm."
        #endif
    }
}

// MARK: - Paused apps

/// While one of these apps is in front, Abendrot pauses warmth on the display that app is using.
/// Four rows show before the list scrolls, so Add app stays in view.
private struct PausedAppsCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        SettingsCard {
            if model.excludedApps.isEmpty {
                Text("None yet. Abendrot stays warm in every app.")
                    .font(Theme.Typography.ui(12))
                    .foregroundStyle(Theme.Color.textFaint)
                    .padding(12)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(sortedIDs.enumerated()), id: \.element) { index, bundleID in
                            if index > 0 { CardDivider() }
                            PausedAppRow(bundleID: bundleID) {
                                model.removeExcludedApp(bundleID)
                            }
                        }
                    }
                }
                // Four rows and their three dividers.
                .frame(maxHeight: 4 * PausedAppRow.height + 3 * 0.5)
            }
            CardDivider()

            Button(action: addApp) {
                HStack(spacing: 8) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Add app…")
                        .font(Theme.Typography.ui(12, weight: .semibold))
                    Spacer()
                }
                .foregroundStyle(Theme.Color.accentText)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// Sorted by the name people see, not the bundle id.
    private var sortedIDs: [String] {
        model.excludedApps
            .map { (id: $0, name: AppIdentity.name(for: $0)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map(\.id)
    }

    /// Pick an application bundle and add its bundle id to the paused apps. In the App Store
    /// build, the Powerbox grants this one selection read-only access through the user-selected-file
    /// entitlement; the direct build remains unsandboxed.
    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url,
              let id = Bundle(url: url)?.bundleIdentifier else { return }
        model.addExcludedApp(id)
    }
}

/// One paused app: its icon and name (the bundle id when the app can't be found), and a remove button.
private struct PausedAppRow: View {
    static let height: CGFloat = 32
    let bundleID: String
    let onRemove: () -> Void
    @State private var hovered = false

    var body: some View {
        let name = AppIdentity.name(for: bundleID)
        HStack(spacing: 10) {
            if let icon = AppIdentity.icon(for: bundleID) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 18, height: 18)
            } else {
                Image(systemName: "app.dashed")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.Color.textFaint)
                    .frame(width: 18, height: 18)
            }
            Text(name)
                .font(Theme.Typography.ui(12))
                .foregroundStyle(Theme.Color.textPrimary)
                .lineLimit(1)
            Spacer()
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(hovered ? Theme.Color.textPrimary : Theme.Color.textMuted)
                    .frame(width: 22, height: 22)
                    .background(Color.white.opacity(hovered ? 0.1 : 0), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .accessibilityLabel("Remove \(name) from paused apps")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: Self.height)
    }
}
