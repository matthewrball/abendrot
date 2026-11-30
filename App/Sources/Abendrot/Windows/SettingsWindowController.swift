import AppKit
import SwiftUI

// MARK: - SettingsWindowController
//
// Programmatic settings window. A SwiftUI `Window` scene
// CANNOT carry the Liquid Glass chrome because `.fullSizeContentView` must be set at
// window *creation* and SwiftUI resets it — so we host `SettingsView` in an
// `NSHostingController` inside an NSWindow we build ourselves, with the full glass
// style mask from the start.
//
// A singleton so re-opening Settings re-focuses the existing window. Uses
// `AppActivationPolicy.enter()/leave()` so this `.accessory` agent app foregrounds
// the window correctly and flips back to menu-bar-only when it closes.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {

    private static var shared: SettingsWindowController?
    /// Closes the menu-bar popover through `NSPopover`, so it posts didClose and `isShown` turns
    /// false. Set by the app delegate. Returns false when no popover was shown.
    static var closeMenuBarPopover: (() -> Bool)?
    /// First content-fit (on open) is instant; later fits (mode/tab changes) animate.
    private var hasFitContent = false

    /// Open (or re-focus) the Settings window for the given model, optionally deep-linking a tab.
    ///
    /// Two things have to happen, in order:
    /// 1. Dismiss the menu-bar popover (once a `MenuBarExtra(.window)` dropdown). Close it through
    /// `NSPopover` when there is one: closing its window directly posts no didClose and leaves it
    /// marked shown, so the next status-item click only closes it again (#40). SwiftUI only
    /// auto-dismissed the dropdown on app-deactivate / outside-click — NOT when another same-app
    /// window (Settings) becomes key.
    /// Left open it lingers behind Settings, resigns key, and its `.switch` master toggle
    /// desaturates to grey (warming is still on). We close it here, while it's still the key
    /// window at click time. (Also the desired UX: clicking the gear closes the dropdown.)
    /// 2. Open / raise Settings on the NEXT main-actor turn, so the dropdown teardown settles before
    /// we front the window; `orderFrontRegardless` in `focus()` forces it up for this `.accessory`
    /// agent app.
    static func show(model: AppModel, tab: SettingsTab? = nil, focusExcludedApps: Bool = false) {
        // Close the menu-bar popover through NSPopover. Otherwise close the key window now, while it
        // is still the dropdown, but never the Settings window itself (the re-focus path, where
        // Settings may already be the key/last-key window).
        if closeMenuBarPopover?() != true, let dropdown = NSApp.keyWindow, dropdown !== shared?.window {
            dropdown.close()
        }
        Task { @MainActor in
            // Set the tab BEFORE the early return so re-focusing an already-open window also
            // deep-links (clicking "Manage…" while Settings is open jumps it to Advanced).
            if let tab { model.settingsTab = tab }
            if focusExcludedApps { model.excludedAppsFocusRequest = UUID() }
            if let existing = shared {
                existing.focus()
                return
            }
            let controller = SettingsWindowController(model: model)
            shared = controller
            // enter() exactly once per open, paired 1:1 with the single `windowWillClose` leave().
            // Re-focusing an already-open window must NOT enter() again, or the counter strands the
            // app in `.regular` (Dock icon / Cmd-Tab) after the window closes.
            AppActivationPolicy.enter()
            controller.focus()
        }
    }

    /// Size the window once so it fits the screen, then leave it there. Later tab changes scroll
    /// the detail pane instead of moving the window.
    static func fitDetailContentHeight(_ contentHeight: CGFloat) {
        guard contentHeight > 1, let ctrl = shared, let win = ctrl.window, !ctrl.hasFitContent else { return }
        let visible = (win.screen ?? NSScreen.main)?.visibleFrame
        let margin: CGFloat = 32
        let maxHeight = max(win.minSize.height, (visible?.height ?? 720) - margin)
        var frame = win.frame
        frame.size.height = min(720, maxHeight)
        frame.size.width = min(max(frame.width, win.minSize.width), (visible?.width ?? 720) - margin)
        win.setFrame(frame, display: true, animate: false)
        win.center()
        ctrl.hasFitContent = true
    }

    private init(model: AppModel) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 824),
            // `.fullSizeContentView` MUST be present at creation for the glass chrome.
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Abendrot Settings"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // NOT movable-by-background: a draggable background steals mouse-drags from the custom
        // WarmSlider (a SwiftUI shape whose hit area reports mouseDownCanMoveWindow = true), so the
        // window moved instead of the slider thumb. The window stays draggable by its transparent
        // title-bar strip (where the traffic-light buttons live). (Settings slider-drag bug fix.)
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 700, height: 520)
        window.center()

        let hosting = NSHostingController(rootView: SettingsView(model: model))
        window.contentViewController = hosting
        // The first height preference sizes the window to the screen once. Later tabs scroll
        // instead of moving the window. See `fitDetailContentHeight`.

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // Front the window. The activation-policy `enter()` is owned by `show()` (once per open), NOT
    // here — `focus()` runs on every re-focus and must stay balanced against the single `leave()`.
    private func focus() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        // `.accessory` agent apps don't reliably foreground a window via activate() alone; this is a
        // pure z-order safety net (key status is already set by makeKeyAndOrderFront above).
        window?.orderFrontRegardless()
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        AppActivationPolicy.leave()
        Self.shared = nil
    }
}
