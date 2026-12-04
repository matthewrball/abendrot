import SwiftUI

// MARK: - Settings building blocks
//
// Grouped cards in the System Settings style, shared by the Warmth, Pause, General and Advanced
// tabs: a section label over one or more inset cards, rows of icon, title, subtitle and a
// trailing control, hairlines between rows, and an optional footnote under the group.

/// A titled group: a section label above one or more cards, with an optional footnote below.
/// An empty title draws no label, so a tab can open with a card straight under its header.
struct SettingsGroup<Label: View, Content: View>: View {
    let label: Label
    let footnote: String?
    let content: Content

    init(footnote: String? = nil, @ViewBuilder label: () -> Label, @ViewBuilder content: () -> Content) {
        self.label = label()
        self.footnote = footnote
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            label
            content
            if let footnote {
                Text(footnote)
                    .font(Theme.Typography.ui(11))
                    .foregroundStyle(Theme.Color.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
    }
}

extension SettingsGroup where Label == SettingsGroupLabel {
    init(_ title: String, footnote: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(footnote: footnote, label: { SettingsGroupLabel(title: title) }, content: content)
    }
}

/// The section label of a `SettingsGroup`; draws nothing for an empty title.
struct SettingsGroupLabel: View {
    let title: String

    var body: some View {
        if !title.isEmpty {
            SectionLabel(title)
        }
    }
}

/// An inset card that holds rows separated by hairlines. `clips: false` lets a control inside
/// draw outside the card (the Location field's suggestion list opens above its row).
struct SettingsCard<Content: View>: View {
    var clips = true
    let content: Content

    init(clips: Bool = true, @ViewBuilder content: () -> Content) {
        self.clips = clips
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        clipped(VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.045), in: shape), to: shape)
            .overlay(shape.strokeBorder(Theme.Color.lineStrong, lineWidth: 0.5))
    }

    @ViewBuilder
    private func clipped<V: View>(_ view: V, to shape: RoundedRectangle) -> some View {
        if clips {
            view.clipShape(shape)
        } else {
            view
        }
    }
}

struct CardDivider: View {
    var body: some View {
        Rectangle().fill(Theme.Color.line).frame(height: 0.5)
    }
}

/// A leading icon tile, a title and optional subtitle, and a trailing control. With no icon the
/// title starts at the card's edge.
struct SettingsRow<Trailing: View>: View {
    let systemImage: String?
    let lit: Bool
    let title: String
    let subtitle: String?
    let badge: String?
    let trailing: Trailing

    init(systemImage: String? = nil, lit: Bool = false, title: String, subtitle: String? = nil,
         badge: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.systemImage = systemImage
        self.lit = lit
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            if systemImage != nil {
                IconTile(systemImage: systemImage, lit: lit)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(Theme.Typography.ui(12.5, weight: .semibold))
                        .foregroundStyle(Theme.Color.textPrimary)
                    if let badge {
                        SettingsBadge(text: badge)
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(Theme.Typography.ui(11.5))
                        .foregroundStyle(Theme.Color.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 10)
            trailing
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(minHeight: 38)
        // Never squeezed below its text: a tall neighbour (the late-night strip) cannot take the
        // height a wrapped subtitle needs.
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A small capsule beside a row title ("Experimental").
struct SettingsBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.Typography.ui(10, weight: .semibold))
            .foregroundStyle(Theme.Color.textMuted)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Color.white.opacity(0.08), in: Capsule())
    }
}

/// The 22-point icon tile at the start of a row.
struct IconTile: View {
    let systemImage: String?
    var lit = false

    var body: some View {
        ZStack {
            if let systemImage {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(lit ? AnyShapeStyle(Theme.Gradient.sunset) : AnyShapeStyle(Color.white.opacity(0.08)))
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(lit ? Theme.Color.inkOnAccent : Theme.Color.textMuted)
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

struct SettingsSwitch: View {
    @Binding var isOn: Bool
    let label: String

    var body: some View {
        Toggle("", isOn: $isOn)
            .toggleStyle(.switch)
            .tint(Theme.Color.accent)
            .labelsHidden()
            .accessibilityLabel(label)
    }
}

/// The one-shot glow a deep link puts around the control it opened Settings for (the popover's
/// "Adjust your maximum" and "Paused apps" rows). Runs once per request, then hands the request
/// back to `clear`, which drops it only if no newer request has replaced it.
struct FocusCue: ViewModifier {
    let request: UUID?
    let inset: CGFloat
    let clear: (UUID) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shows = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.control + 4, style: .continuous)
                    .fill(Theme.Color.accent.opacity(0.12))
                    .opacity(shows ? 1 : 0)
                    .padding(-inset)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.control + 4, style: .continuous)
                    .stroke(Theme.Color.accent.opacity(0.7), lineWidth: 1)
                    .shadow(color: Theme.Color.accent.opacity(0.45), radius: 12)
                    .opacity(shows ? 1 : 0)
                    .padding(-inset)
            )
            .task(id: request) {
                guard let request else { return }
                await run(request)
            }
    }

    @MainActor
    private func run(_ request: UUID) async {
        if shows {
            withAnimation(nil) { shows = false }
            await Task.yield()
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { shows = true }
        do {
            try await Task.sleep(nanoseconds: 700_000_000)
        } catch {
            return
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.42)) { shows = false }
        do {
            try await Task.sleep(nanoseconds: reduceMotion ? 0 : 420_000_000)
        } catch {
            return
        }
        clear(request)
    }
}

extension View {
    func focusCue(_ request: UUID?, inset: CGFloat = 6, clear: @escaping (UUID) -> Void) -> some View {
        modifier(FocusCue(request: request, inset: inset, clear: clear))
    }
}
