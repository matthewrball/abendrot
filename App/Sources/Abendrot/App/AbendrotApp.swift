import SwiftUI
import AppKit
import Combine
import WarmthKit
#if !APP_STORE
import WarmthKitPrivate
#endif

@main
enum AbendrotEntry {
    @MainActor static func main() {
        #if !APP_STORE
        if let status = NativeColorFilterHelper.runIfRequested() { exit(status) }
        #endif
        AbendrotApp.main()
    }
}

// MARK: - AbendrotApp
//
// The app entry. An `LSUIElement` agent app (set in Info.plist via project.yml): no
// Dock icon, no Cmd-Tab. The whole UI hangs off an AppKit status item with the
// sunset-arc template glyph. Settings open as a programmatic glass window
// (`SettingsWindowController`), NOT a SwiftUI `Window` scene (see that file's note).
//
// Lifecycle: `AppModel.start()` boots the engine + reveal hotkey; `shutdown()`
// neutral-resets every display on quit.
struct AbendrotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private var model: AppModel { appDelegate.model }

    init() {
        #if !APP_STORE
        _ = UpdateManager.shared
        #endif
    }

    var body: some Scene {
        WindowGroup {
            // WindowGroup is only the cross-version scene anchor. The host closes immediately;
            // the actual UI is the AppKit status-item popover and the existing settings windows.
            Color.clear
                .frame(width: 1, height: 1)
                .background(SettingsHostWindowDismisser())
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Abendrot") {
                    AboutWindowController.show(model: model)
                }
            }
            #if !APP_STORE
            CommandGroup(after: .appInfo) {
                CheckForUpdatesView()
            }
            #endif
        }
    }
}

// MARK: - SettingsLauncher
//
// Bridges SwiftUI's `Settings` scene (and the `openSettings` action used from the
// popover footer) to the programmatic glass `SettingsWindowController`.
private struct SettingsLauncher: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .background(SettingsHostWindowDismisser())
            .onAppear {
                SettingsWindowController.show(model: model)
            }
    }
}

// The SwiftUI `Settings` scene exists only so ⌘, resolves; it hosts the 1×1 launcher above that opens
// the real glass window. Without this, that invisible host window LINGERS after the glass window closes,
// so a second ⌘, finds it already open and `onAppear` never re-fires → Settings won't reopen. Closing the
// host right after it appears makes each ⌘, recreate it and re-trigger the launch. (The popover gear calls
// `SettingsWindowController.show` directly and doesn't go through this scene at all.)
private struct SettingsHostWindowDismisser: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in view?.window?.close() }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - AppDelegate

/// Owns app-level lifecycle the SwiftUI `App` can't express directly: engine start on
/// launch, neutral-reset on quit, and the menu-bar-only activation policy.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // The delegate owns the model for the full app lifetime. Reading a StateObject
    // in App.init creates a temporary instance before SwiftUI installs its storage.
    let model = AppModel()
    private var legacyStatusItem: NSStatusItem?
    private var legacyPopover: NSPopover?
    private var modelChanges: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        // Marketing/dev screenshot harness: if ABENDROT_SHOTS=<dir> is set, render every product screen to
        // PNGs and exit BEFORE any engine / menu-bar / login-item setup runs. No-op for normal launches.
        MainActor.assumeIsolated { ScreenshotHarness.runIfRequested() }
        #endif
        // Start as a menu-bar-only agent; windows raise it via AppActivationPolicy.
        NSApp.setActivationPolicy(.accessory)
        modelChanges = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.syncLegacyMenuBar() }
        }
        installLegacyMenuBar()
        Task { @MainActor in
            model.start()
        }
    }

    private func installLegacyMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = model.isWarmingActive ? MenuBarGlyph.active() : MenuBarGlyph.template()
        item.button?.target = self
        item.button?.action = #selector(toggleLegacyPopover)
        legacyStatusItem = item

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 330, height: 520)
        popover.contentViewController = NSHostingController(rootView: PopoverView(model: model))
        legacyPopover = popover
        SettingsWindowController.closeMenuBarPopover = { [weak popover] in
            guard let popover, popover.isShown else { return false }
            popover.close()
            return true
        }
        syncLegacyMenuBar()
    }

    @objc private func toggleLegacyPopover() {
        guard let button = legacyStatusItem?.button, let popover = legacyPopover else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.becomeKey()
        }
    }

    private func syncLegacyMenuBar() {
        legacyStatusItem?.isVisible = model.showInMenuBar
        legacyStatusItem?.button?.image = model.isWarmingActive ? MenuBarGlyph.active() : MenuBarGlyph.template()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows: Bool
    ) -> Bool {
        if hasVisibleWindows { return true }
        if UserDefaults.standard.object(forKey: AppModel.hasCompletedOnboardingKey) == nil {
            OnboardingWindowController.show(model: model)
        } else {
            SettingsWindowController.show(model: model)
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Neutral-reset every display before exit.
        // The reset runs on the main actor, so we can't block the main thread waiting
        // for it (a DispatchSemaphore.wait here would deadlock the very Task it awaits).
        // Instead defer termination with .terminateLater, run the async shutdown, then
        // tell AppKit it's safe to exit. The displays are neutral-reset before the
        // process exits, without blocking the main thread.
        Task { @MainActor in
            await model.shutdown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

// MARK: - Screenshot harness (marketing / dev)
//
// Launch with ABENDROT_SHOTS=<dir> to render every product screen — the popover, each Settings
// tab, and each onboarding step — to PNGs via ImageRenderer, then exit. Hooked at the very top of
// `applicationDidFinishLaunching`, so it runs BEFORE the engine / menu bar / login item. Uses the
// side-effect-free `AppModel(previewState:)` (the same path #Previews use) and forces the
// Reduce-Transparency SOLID ember fallback so the glass surfaces render opaque — ImageRenderer
// can't capture the live `NSVisualEffectView` material. Dressed onto the brand backdrop downstream.
#if DEBUG
@MainActor
enum ScreenshotHarness {
    static func runIfRequested() {
        guard let dir = ProcessInfo.processInfo.environment["ABENDROT_SHOTS"], !dir.isEmpty else { return }
        let colorScheme: ColorScheme = ProcessInfo.processInfo.environment["ABENDROT_SHOTS_APPEARANCE"] == "light"
            ? .light
            : .dark
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        NSApp.activate(ignoringOtherApps: true)
        shot("popover", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: AppModel(previewState: MockWarmthState.warming))
        }
        for cozy in [false, true] {
            var state = MockWarmthState.warming
            state.scheduleMode = .alwaysOn
            state.warmestPoint = cozy ? .warmestSupported : .everydayWarmest
            state.globalWarmth = WarmthLevel(strength: cozy ? 1 : 0.6)
            shot(cozy ? "popover-manual-cozy" : "popover-manual", width: 330,
                 colorScheme: colorScheme, into: out) {
                PopoverView(model: AppModel(previewState: state))
            }
        }
        let pauseModel = AppModel(previewState: MockWarmthState.warming)
        pauseModel.frontAppBundleID = "com.apple.Preview"
        pauseModel.frontAppIsLive = true
        pauseModel.previewSunrise = Date(timeIntervalSinceNow: 8 * 3600)
        shot("popover-pause", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: pauseModel)
        }
        let appPauseModel = AppModel(previewState: MockWarmthState.warming)
        appPauseModel.frontAppBundleID = "com.apple.Preview"
        appPauseModel.frontAppIsLive = true
        appPauseModel.excludedApps = ["com.apple.Preview"]
        shot("popover-app-paused", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: appPauseModel)
        }
        // The full-screen pause holds the display the app in front is on (#40).
        var fullScreen = MockWarmthState.warming
        fullScreen.pausesForFullScreen = true
        fullScreen.isFullScreenPauseActive = true
        fullScreen.isFrontAppFullScreenPaused = true
        for index in fullScreen.displays.indices { fullScreen.displays[index].appliedMethod = .off }
        let fullScreenModel = AppModel(previewState: fullScreen)
        fullScreenModel.frontAppBundleID = "com.apple.iCal"
        fullScreenModel.frontAppIsLive = true
        shot("popover-app-full-screen", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: fullScreenModel)
        }
        // Another app fills a different display: the app in front stays "Warm here" (#40).
        var otherFullScreen = MockWarmthState.warming
        otherFullScreen.pausesForFullScreen = true
        otherFullScreen.isFullScreenPauseActive = true
        otherFullScreen.isFrontAppFullScreenPaused = false
        let otherFullScreenModel = AppModel(previewState: otherFullScreen)
        otherFullScreenModel.frontAppBundleID = "com.apple.iCal"
        otherFullScreenModel.frontAppIsLive = true
        shot("popover-app-other-full-screen", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: otherFullScreenModel)
        }
        // A paused app in front with every screen neutral: the header says so too (#40).
        var allNeutral = MockWarmthState.warming
        for index in allNeutral.displays.indices { allNeutral.displays[index].appliedMethod = .off }
        let appNeutralModel = AppModel(previewState: allNeutral)
        appNeutralModel.frontAppBundleID = "com.apple.Preview"
        appNeutralModel.frontAppIsLive = true
        appNeutralModel.excludedApps = ["com.apple.Preview"]
        shot("popover-app-paused-neutral", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: appNeutralModel)
        }
        // Manual: warm, a paused app holding every screen neutral, and a timed pause. All three keep
        // the same height, so a Pause or Resume click moves nothing below the readout (#40).
        for variant in ["warm", "app-paused-neutral", "paused"] {
            var manual = MockWarmthState.warming
            manual.scheduleMode = .alwaysOn
            manual.globalWarmth = WarmthLevel(strength: 0.6)
            if variant == "app-paused-neutral" {
                for index in manual.displays.indices { manual.displays[index].appliedMethod = .off }
            }
            if variant == "paused" {
                manual.timedPause = TimedPause(until: Date(timeIntervalSinceNow: 3600), kind: .oneHour)
            }
            let manualModel = AppModel(previewState: manual)
            manualModel.frontAppBundleID = "com.apple.Preview"
            manualModel.frontAppIsLive = true
            if variant == "app-paused-neutral" { manualModel.excludedApps = ["com.apple.Preview"] }
            shot("popover-manual-\(variant)", width: 330, colorScheme: colorScheme, into: out) {
                PopoverView(model: manualModel)
            }
        }
        // A long reason shrinks, then truncates, so the readout keeps its height (#40). An app with no
        // resolvable name shows its bundle ID.
        let longName = "org.mozilla.firefoxdeveloperedition"
        let longModel = AppModel(previewState: allNeutral)
        longModel.frontAppBundleID = longName
        longModel.frontAppIsLive = true
        longModel.excludedApps = [longName]
        shot("popover-app-paused-neutral-long", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: longModel)
        }
        // Sunset by day with a timed pause: the line under the readout describes the mode only,
        // since the pause can run past tonight's sunset.
        var dayPause = MockWarmthState.warming
        dayPause.isScheduleActiveNow = false
        dayPause.timedPause = TimedPause(until: Date(timeIntervalSinceNow: 16 * 3600), kind: .untilSunrise)
        let dayPauseModel = AppModel(previewState: dayPause)
        dayPauseModel.frontAppBundleID = "com.apple.Preview"
        dayPauseModel.frontAppIsLive = true
        shot("popover-paused-day", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: dayPauseModel)
        }
        // A timed pause while the full-screen pause holds the app's screen: the row says full screen,
        // since the screen stays neutral after the timed pause ends (#40).
        var pausedFullScreen = fullScreen
        pausedFullScreen.timedPause = TimedPause(until: Date(timeIntervalSinceNow: 3600), kind: .oneHour)
        let pausedFullScreenModel = AppModel(previewState: pausedFullScreen)
        pausedFullScreenModel.frontAppBundleID = "com.apple.iCal"
        pausedFullScreenModel.frontAppIsLive = true
        shot("popover-paused-full-screen", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: pausedFullScreenModel)
        }
        // Full screen switched off: the popover row keeps its height (#40).
        var fullScreenOff = MockWarmthState.warming
        fullScreenOff.pausesForFullScreen = false
        let fullScreenOffModel = AppModel(previewState: fullScreenOff)
        fullScreenOffModel.frontAppBundleID = "com.apple.Preview"
        fullScreenOffModel.frontAppIsLive = true
        shot("popover-full-screen-off", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: fullScreenOffModel)
        }
        // Settings is a compact window, the same size on every tab (#35). Shots render each tab at
        // its natural height, never less than the 442 points below the title bar: a taller shot
        // scrolls in the window.
        let manyApps = ["com.apple.Preview", "com.apple.finder", "com.apple.Safari", "com.apple.Notes",
                        "com.apple.iCal", "com.apple.TextEdit"]
        for (name, apps, keepWarm) in [("settings-pause-apps", Array(manyApps.prefix(4)), false),
                                       ("settings-pause-apps-scroll", manyApps, false),
                                       ("settings-pause-keep-warm", Array(manyApps.prefix(4)), true)] {
            var pauseState = MockWarmthState.warming
            pauseState.keepsOtherWindowsWarm = keepWarm
            let pauseTabModel = AppModel(previewState: pauseState)
            pauseTabModel.settingsTab = .pause
            pauseTabModel.excludedApps = Set(apps)
            shot(name, width: SettingsView.contentSize.width, colorScheme: colorScheme, into: out) {
                SettingsView(model: pauseTabModel, scrolls: false)
            }
        }
        // Warmth in Manual, with warmth off, and with Cozy on (its note opens under the row).
        for variant in ["manual", "off", "cozy"] {
            var warmthState = MockWarmthState.warming
            if variant == "manual" { warmthState.scheduleMode = .alwaysOn }
            if variant == "off" { warmthState.isEnabled = false }
            if variant == "cozy" { warmthState.warmestPoint = .warmestSupported }
            let warmthModel = AppModel(previewState: warmthState)
            warmthModel.settingsTab = .warmth
            shot("settings-warmth-\(variant)", width: SettingsView.contentSize.width, colorScheme: colorScheme, into: out) {
                SettingsView(model: warmthModel, scrolls: false)
            }
        }
        // Two displays fit; three scroll inside the detail column.
        var twoDisplays = MockWarmthState.warming
        twoDisplays.displays = Array(twoDisplays.displays.prefix(2))
        let twoDisplaysModel = AppModel(previewState: twoDisplays)
        twoDisplaysModel.settingsTab = .displays
        shot("settings-displays-two", width: SettingsView.contentSize.width, colorScheme: colorScheme, into: out) {
            SettingsView(model: twoDisplaysModel, scrolls: false)
        }
        var paused = MockWarmthState.warming
        paused.timedPause = TimedPause(until: Date(timeIntervalSinceNow: 3600), kind: .oneHour)
        let pausedModel = AppModel(previewState: paused)
        pausedModel.frontAppBundleID = "com.apple.Preview"
        pausedModel.frontAppIsLive = true
        shot("popover-paused", width: 330, colorScheme: colorScheme, into: out) {
            PopoverView(model: pausedModel)
        }
        for tab in SettingsTab.allCases {
            let model = AppModel(previewState: MockWarmthState.warming)
            model.settingsTab = tab
            shot("settings-\(tab.rawValue)", width: SettingsView.contentSize.width, colorScheme: colorScheme, into: out) {
                SettingsView(model: model, scrolls: false)
            }
        }
        // The late-night stage on Warmth: an ordinary night, then the nights that bend the strip.
        // Places, dates and clocks are fixed so the shots do not depend on where or when they are taken.
        func evening(_ month: Int, _ day: Int) -> Date {
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(identifier: "UTC")!
            return utc.date(from: DateComponents(year: 2026, month: month, day: day, hour: 20))!
        }
        let berlin = (latitude: 52.52, longitude: 13.40, zone: "Europe/Berlin")
        let oslo = (latitude: 59.91, longitude: 10.75, zone: "Europe/Oslo")
        let tromso = (latitude: 69.65, longitude: 18.96, zone: "Europe/Oslo")
        let dhaka = (latitude: 23.81, longitude: 90.41, zone: "Asia/Dhaka")
        let nights: [(name: String, place: (latitude: Double, longitude: Double, zone: String), clock: String,
                      at: Date, bedtime: Int, strength: Double, cozy: Bool)] = [
            ("berlin-winter", berlin, berlin.zone, evening(11, 19), 23 * 60, 1, false),
            ("berlin-cozy-1am", berlin, berlin.zone, evening(11, 19), 60, 1, true),
            ("berlin-no-deeper", berlin, berlin.zone, evening(11, 19), 23 * 60, 0.4, false),
            ("berlin-from-san-francisco", berlin, "America/Los_Angeles", evening(11, 19), 23 * 60, 1, false),
            // Half a world from the Mac's clock: bedtime lands at the strip's left edge.
            ("dhaka-from-san-francisco", dhaka, "America/Los_Angeles", evening(11, 19), 22 * 60, 1, false),
            ("oslo-midsummer", oslo, oslo.zone, evening(6, 21), 22 * 60, 1, false),
            ("tromso-polar-night", tromso, tromso.zone, evening(12, 21), 23 * 60, 1, false),
            ("tromso-midnight-sun", tromso, tromso.zone, evening(6, 21), 23 * 60, 1, false),
        ]
        for night in nights {
            let model = AppModel(previewState: MockWarmthState.warming)
            model.userCoordinate = .init(latitude: night.place.latitude, longitude: night.place.longitude)
            model.previewNight = (night.at, TimeZone(identifier: night.clock)!)
            model.previewLateNight(bedtimeMinutes: night.bedtime, strength: night.strength, cozy: night.cozy)
            model.settingsTab = .warmth
            shot("settings-warmth-latenight-\(night.name)", width: SettingsView.contentSize.width,
                 colorScheme: colorScheme, into: out) {
                SettingsView(model: model, scrolls: false)
            }
        }
        // The ease length at both ends of its range: the ordinary night, then a midsummer night
        // whose sunset falls inside the two-hour ease, so the ease starts at sunset instead.
        // Then the nights whose ease ends after bedtime: a bedtime before sunset, and one seen
        // from a clock half a world away. The handle carries no Kelvin there; "Eased" does.
        for (name, place, clock, month, day, bedtime, ease) in [
            ("berlin-ease-15", berlin, berlin.zone, 11, 19, 23 * 60, 15),
            ("berlin-ease-120", berlin, berlin.zone, 11, 19, 23 * 60, 120),
            ("berlin-midsummer-ease-15", berlin, berlin.zone, 6, 21, 23 * 60, 15),
            ("berlin-midsummer-ease-120", berlin, berlin.zone, 6, 21, 23 * 60, 120),
            ("oslo-bedtime-before-sunset-ease-15", oslo, oslo.zone, 6, 21, 22 * 60, 15),
            ("oslo-bedtime-before-sunset-ease-120", oslo, oslo.zone, 6, 21, 22 * 60, 120),
            ("oslo-late-sunset-ease-120", oslo, oslo.zone, 6, 21, 23 * 60, 120),
            ("dhaka-from-san-francisco-3am-ease-15", dhaka, "America/Los_Angeles", 11, 19, 3 * 60, 15),
            ("dhaka-from-san-francisco-3am-ease-120", dhaka, "America/Los_Angeles", 11, 19, 3 * 60, 120),
        ] {
            let model = AppModel(previewState: MockWarmthState.warming)
            model.userCoordinate = .init(latitude: place.latitude, longitude: place.longitude)
            model.previewNight = (evening(month, day), TimeZone(identifier: clock)!)
            model.previewLateNight(bedtimeMinutes: bedtime, easeMinutes: ease)
            model.settingsTab = .warmth
            shot("settings-warmth-latenight-\(name)", width: SettingsView.contentSize.width,
                 colorScheme: colorScheme, into: out) {
                SettingsView(model: model, scrolls: false)
            }
        }
        for (name, step, scheduleOption) in [("welcome", OnboardingStep.welcome, ScheduleModeOption.followSunset),
                                             ("schedule", .schedule, .followSunset),
                                             ("schedule-alwayson", .schedule, .alwaysOn),
                                             ("warmth", .warmth, .followSunset),
                                             ("allset", .allSet, .followSunset)] {
            shot("onboarding-\(name)", width: 320, colorScheme: colorScheme, into: out) {
                OnboardingView(model: AppModel(previewState: MockWarmthState.warming),
                               onFinish: {}, initialStep: step, initialScheduleOption: scheduleOption)
            }
        }
        FileHandle.standardError.write(Data("[shots] done -> \(dir)\n".utf8))
        exit(0)
    }

    private static func shot<V: View>(_ name: String, width: CGFloat, colorScheme: ColorScheme, into dir: URL,
                                      @ViewBuilder _ make: () -> V) {
        let root = make()
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.colorScheme, colorScheme)
            // Uniform window rounding for the product-shot series — continuous corners at the popover's
            // own radius (Theme.Radius.card = 22), so every screen reads as one macOS window. The light
            // rim border + shadow are added downstream in compose_shots.py.
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        let hosting = NSHostingView(rootView: AnyView(root))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        guard size.width > 1, size.height > 1 else {
            FileHandle.standardError.write(Data("[shots] FAILED \(name): zero size\n".utf8)); return
        }
        hosting.frame = NSRect(origin: .zero, size: size)

        // Host in a REAL on-screen window (bottom-left of the main display, so it adopts the 2x backing
        // scale) — native controls (NSSwitch, search fields) only lay out and DRAW inside a live window.
        // ImageRenderer renders those as broken placeholders; AppKit's cacheDisplay draws them for real.
        let origin = NSScreen.main?.frame.origin ?? .zero
        let window = NSWindow(contentRect: NSRect(origin: origin, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.orderFrontRegardless()
        // Don't let a text field (e.g. the city autocomplete) grab focus and pop its dropdown open over
        // the content — product shots want every field at rest.
        window.makeFirstResponder(nil)

        // Let SwiftUI commit the hosting tree + its native subviews AND let any on-appear animations
        // (the rolling blue-light %, the slider settling) finish before capturing — else they're caught mid-roll.
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        window.makeFirstResponder(nil)
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            FileHandle.standardError.write(Data("[shots] FAILED \(name): no rep\n".utf8)); window.orderOut(nil); return
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        window.orderOut(nil)
        if let data = rep.representation(using: NSBitmapImageRep.FileType.png, properties: [:]) {
            try? data.write(to: dir.appendingPathComponent("\(name).png"))
            FileHandle.standardError.write(Data("[shots] \(name): \(rep.pixelsWide)x\(rep.pixelsHigh)\n".utf8))
        }
    }
}
#endif
