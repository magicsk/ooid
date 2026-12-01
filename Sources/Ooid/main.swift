import AppKit
import Metal
import MetalKit
import IOKit
import IOKit.pwr_mgt
import Sparkle

// Borderless windows don't accept keyboard focus by default. This subclass
// lets the window still own keyboard focus in wallpaper mode.
final class AppWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: AppWindow!
    private var metalView: MetalContentView!
    private var overlay: OverlayView!
    private var renderer: Renderer!
    private var overlayTimer: Timer?
    private let settingsController = SettingsController()
    private var statusItem: NSStatusItem?
    // Only the packaged .app has the Info.plist keys Sparkle needs; under
    // `swift run` it would show a startup error instead.
    private let updater: SPUStandardUpdaterController? = Bundle.main.bundleURL.pathExtension == "app"
        ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        : nil
    // Track whether the window was hidden (menu-bar mode) when we entered a
    // fullscreen mode — so we know to re-hide it on exit.
    private var shouldRehideOnModeExit = false

    // Mode state — wallpaper (behind apps) and screensaver (above everything)
    // are mutually exclusive. We snapshot the window's normal-mode state on
    // entry so restoring is a single assignment back.
    private enum PresentationMode { case normal, wallpaper, screensaver }
    private var mode: PresentationMode = .normal {
        didSet { updateOverlayTimer(); updateIdleMonitor() }
    }
    private var savedFrame: NSRect = .zero
    private var savedStyleMask: NSWindow.StyleMask = []
    private var savedLevel: NSWindow.Level = .normal
    private var savedCollectionBehavior: NSWindow.CollectionBehavior = []

    // Auto-screensaver settings — persisted via UserDefaults so the app
    // behaves like a real screensaver replacement across launches.
    private struct Defaults {
        static let autoScreensaverEnabled = "autoScreensaverEnabled"
        static let autoScreensaverMinutes = "autoScreensaverMinutes"
        static let mouseEffectsEnabled    = "mouseEffectsEnabled"
        static let showInMenuBar          = "showInMenuBar"
        static let hotCorner              = "hotCorner"
        static let maxFrameRate           = "maxFrameRate"
        static let resolution             = "resolution"
        static let idleThrottleEnabled    = "idleThrottleEnabled"
        static let useSystemSaver         = "useSystemSaver"
        static let saverSwapUntil         = "saverSwapUntil"
        static let saverSwapToSystem      = "saverSwapToSystem"
        static let saverScheduleEnabled   = "saverScheduleEnabled"
        static let saverScheduleStart     = "saverScheduleStart"
        static let saverScheduleEnd       = "saverScheduleEnd"
        static let shaderOptions          = "shaderOptions"
        static let shaderColors           = "shaderColors"
        static let shader                 = "shader"
        static let collection             = "collection"
    }

    // The user's changes to the default collection, [fragment function: in
    // the list], so a scene they never touched follows the default.
    private var collectionChanges: [String: Bool] {
        get { UserDefaults.standard.dictionary(forKey: Defaults.collection) as? [String: Bool] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.collection) }
    }
    private func inCollection(_ i: Int) -> Bool {
        let fn = ShaderCatalog.entries[i].fragmentFunction
        return collectionChanges[fn] ?? ShaderCatalog.defaultCollection.contains(fn)
    }
    private func applyCollection() {
        renderer.collection = ShaderCatalog.entries.indices.filter(inCollection)
        overlay.setCollection(renderer.collection)
        refreshOverlay(index: renderer.currentShaderIndex)
    }

    // Slider and palette tweaks, keyed by fragment function so they survive
    // catalog reordering: [fn: [x, y, z, w]] and [fn: [r, g, b] × 3].
    private func saveShaderSettings() {
        let fn = ShaderCatalog.entries.map(\.fragmentFunction)
        var opts: [String: [Double]] = [:], cols: [String: [Double]] = [:]
        for (i, v) in renderer.optionValues { opts[fn[i]] = [v.x, v.y, v.z, v.w].map(Double.init) }
        for (i, c) in renderer.colorValues {
            cols[fn[i]] = [c.0, c.1, c.2].flatMap { [$0.x, $0.y, $0.z].map(Double.init) }
        }
        UserDefaults.standard.set(opts, forKey: Defaults.shaderOptions)
        UserDefaults.standard.set(cols, forKey: Defaults.shaderColors)
    }
    private func restoreShaderSettings() {
        let opts = UserDefaults.standard.dictionary(forKey: Defaults.shaderOptions) as? [String: [Double]] ?? [:]
        let cols = UserDefaults.standard.dictionary(forKey: Defaults.shaderColors) as? [String: [Double]] ?? [:]
        for (i, e) in ShaderCatalog.entries.enumerated() {
            if let v = opts[e.fragmentFunction], v.count == 4 {
                renderer.optionValues[i] = SIMD4<Float>(v.map(Float.init))
            }
            if let v = cols[e.fragmentFunction]?.map(Float.init), v.count == 9 {
                renderer.colorValues[i] = (SIMD4(v[0], v[1], v[2], 1), SIMD4(v[3], v[4], v[5], 1),
                                           SIMD4(v[6], v[7], v[8], 1))
            }
        }
    }

    // Hot-corner enum. 0 = disabled, 1–4 = the four corners. Persisted as Int.
    enum HotCorner: Int {
        case none = 0
        case topLeft = 1
        case topRight = 2
        case bottomLeft = 3
        case bottomRight = 4
    }
    private var autoScreensaverEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Defaults.autoScreensaverEnabled) }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.autoScreensaverEnabled) }
    }
    private var autoScreensaverMinutes: Double {
        get {
            let v = UserDefaults.standard.double(forKey: Defaults.autoScreensaverMinutes)
            return v > 0 ? v : 5.0
        }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.autoScreensaverMinutes) }
    }
    private var showInMenuBar: Bool {
        get { UserDefaults.standard.bool(forKey: Defaults.showInMenuBar) }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.showInMenuBar) }
    }
    private var hotCorner: HotCorner {
        get { HotCorner(rawValue: UserDefaults.standard.integer(forKey: Defaults.hotCorner)) ?? .none }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Defaults.hotCorner) }
    }
    private var maxFrameRate: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: Defaults.maxFrameRate)
            // 0 means "unset" — use the default. Also guard against stale
            // values by snapping to the nearest supported option.
            let opts = SettingsController.frameRateOptions
            if opts.contains(v) { return v }
            return 30
        }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.maxFrameRate) }
    }
    private var resolution: Int {
        get {
            let v = UserDefaults.standard.object(forKey: Defaults.resolution) as? Int
            return v.map { max(0, min(SettingsController.resolutionOptions.count - 1, $0)) }
                ?? SettingsController.defaultResolution
        }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.resolution) }
    }
    private var idleThrottleEnabled: Bool {
        get {
            // Default is ON. UserDefaults.bool returns false for unset keys,
            // so check for explicit presence before trusting the value.
            if UserDefaults.standard.object(forKey: Defaults.idleThrottleEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Defaults.idleThrottleEnabled)
        }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.idleThrottleEnabled) }
    }
    // Which screensaver the idle timer and hot corner start: Ooid's or the
    // macOS one. `useSystemSaver` is the lasting choice, the schedule (when
    // on) replaces it with a daily macOS window, and a timed swap overrides
    // both until `saverSwapUntil`. All of it persists, so a swap survives a
    // restart and lapses by itself — no timer needed.
    private var useSystemSaver: Bool {
        get { UserDefaults.standard.bool(forKey: Defaults.useSystemSaver) }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.useSystemSaver) }
    }
    private var saverSwapUntil: Date? {
        get { UserDefaults.standard.object(forKey: Defaults.saverSwapUntil) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.saverSwapUntil) }
    }
    // The swap's target, so a swap that runs past a schedule boundary stays
    // put. Swaps saved before this key existed always flipped the lasting choice.
    private var saverSwapToSystem: Bool {
        get { UserDefaults.standard.object(forKey: Defaults.saverSwapToSystem) as? Bool ?? !useSystemSaver }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.saverSwapToSystem) }
    }
    private var saverScheduleEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Defaults.saverScheduleEnabled) }
        set { UserDefaults.standard.set(newValue, forKey: Defaults.saverScheduleEnabled) }
    }
    private var saverSchedule: SaverSchedule {
        get {
            let d = UserDefaults.standard
            return SaverSchedule(start: d.object(forKey: Defaults.saverScheduleStart) as? Int ?? SaverSchedule.default.start,
                                 end: d.object(forKey: Defaults.saverScheduleEnd) as? Int ?? SaverSchedule.default.end)
        }
        set {
            UserDefaults.standard.set(newValue.start, forKey: Defaults.saverScheduleStart)
            UserDefaults.standard.set(newValue.end, forKey: Defaults.saverScheduleEnd)
        }
    }
    // What the schedule or the lasting choice picks at `date`, ignoring a swap.
    private func plannedSystemSaver(at date: Date) -> Bool {
        saverScheduleEnabled ? saverSchedule.contains(date) : useSystemSaver
    }
    private var activeSwapEnd: Date? { saverSwapUntil.flatMap { $0 > Date() ? $0 : nil } }
    private var systemSaverActive: Bool {
        activeSwapEnd != nil ? saverSwapToSystem : plannedSystemSaver(at: Date())
    }
    // When the active screensaver next changes: the swap's end, unless the
    // schedule picks the same one then, else the next schedule boundary.
    private func nextSaverChange() -> Date? {
        func boundary(after d: Date) -> Date? { saverScheduleEnabled ? saverSchedule.nextBoundary(after: d) : nil }
        guard let end = activeSwapEnd else { return boundary(after: Date()) }
        return plannedSystemSaver(at: end) == saverSwapToSystem ? boundary(after: end) : end
    }
    // 0 = Ooid, 1 = macOS, 2 = on the schedule; how Settings and the menu pick.
    private var saverChoice: Int { saverScheduleEnabled ? 2 : (useSystemSaver ? 1 : 0) }
    private func setSaverChoice(_ choice: Int) {
        if choice < 2 { useSystemSaver = choice == 1 }
        saverScheduleEnabled = choice == 2
        saverSwapUntil = nil
        settingsController.model.saverChoice = choice
    }
    private static let swapHours = [1, 2, 4, 8]
    private static let systemSaverEngine = URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app")
    // The macOS screensaver doesn't change `mode`, so the idle check needs
    // its own once-per-idle-stretch latch.
    private var idleFired = false
    private var idleRetryAt: CFTimeInterval = 0
    // The last seen systemSaverActive, so a hand-over fires only on the flip.
    private var lastSystemSaverActive = false
    private var idleCheckTimer: Timer?
    // Hot-corner dwell tracking. `hotCornerEnteredAt` timestamps when the
    // cursor first entered the active corner; after `hotCornerDwell` seconds
    // the screensaver fires. `hotCornerArmed` prevents re-triggering while
    // the cursor is still in the corner — user must leave and re-enter.
    private var hotCornerEnteredAt: CFTimeInterval?
    private var hotCornerArmed: Bool = true
    private let hotCornerDwell: CFTimeInterval = 0.35
    private let hotCornerThreshold: CGFloat = 3.0


    func applicationDidFinishLaunching(_ note: Notification) {
        // Opened as a login item: the launch event says so, and only while
        // it's being handled, so read it first.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let launchedAtLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        // Ooid's windows aren't documents; keep tab items out of View and Window.
        NSWindow.allowsAutomaticWindowTabbing = false

        // Prefer the default system GPU — on Apple silicon this is the unified integrated GPU
        // which has near-zero copy cost for uniforms. On discrete Macs it's the best available.
        guard let device = MTLCreateSystemDefaultDevice() else {
            NSApp.presentError(NSError(domain: "Ooid", code: 1,
                                       userInfo: [NSLocalizedDescriptionKey: "Metal is not supported on this Mac."]))
            NSApp.terminate(nil); return
        }

        // Dock / App Switcher icon. On macOS 26+ (Tahoe) NSImage reads the
        // native `.icon` package and the system applies its live material /
        // glass / parallax treatment. On older systems that returns nil, so
        // we fall back to a pre-Tahoe 1024² PNG (rounded corners + shadow
        // baked in) bundled alongside it.
        var appIcon: NSImage?
        if let iconURL = AppResources.url(forResource: "AppIcon", withExtension: "icon")
            ?? AppResources.url(forResource: "wallpaper", withExtension: "icon") {
            appIcon = NSImage(contentsOf: iconURL)
        }
        if appIcon == nil,
           let pngURL = AppResources.url(forResource: "AppIcon", withExtension: "png") {
            appIcon = NSImage(contentsOf: pngURL)
        }
        if let icon = appIcon { NSApp.applicationIconImage = icon }

        do {
            renderer = try Renderer(device: device)
        } catch {
            NSApp.presentError(error)
            NSApp.terminate(nil); return
        }

        let screen = NSScreen.main ?? NSScreen.screens.first
        let size = screen?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let rect = NSRect(x: 0, y: 0, width: min(size.width, 1400), height: min(size.height, 900))

        window = AppWindow(contentRect: rect,
                           styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        window.title = "Ooid"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(calibratedRed: 9/255, green: 9/255, blue: 10/255, alpha: 1)
        window.center()

        // Content: Metal view fills the content, overlay sits on top.
        let contentRect = NSRect(origin: .zero, size: rect.size)
        let content = NSView(frame: contentRect)
        content.autoresizingMask = [.width, .height]
        content.wantsLayer = true
        content.layer?.backgroundColor = window.backgroundColor?.cgColor

        metalView = MetalContentView(renderer: renderer, frame: contentRect)
        metalView.autoresizingMask = [.width, .height]
        content.addSubview(metalView)

        overlay = OverlayView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: content.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        overlay.onSelect = { [weak self] idx in self?.renderer.selectShader(idx) }
        overlay.onToggleWallpaper   = { [weak self] in self?.toggleWallpaperMode() }
        overlay.onToggleScreensaver = { [weak self] in self?.toggleScreensaverMode() }
        overlay.onOptionChanged = { [weak self] slot, value in
            guard let self = self else { return }
            self.renderer.setOption(shaderIndex: self.renderer.currentShaderIndex, slot: slot, value: value)
            self.saveShaderSettings()
        }
        overlay.onMouseEffectsToggled = { [weak self] enabled in
            guard let self = self else { return }
            self.renderer.mouseEffectsEnabled = enabled
            UserDefaults.standard.set(enabled, forKey: Defaults.mouseEffectsEnabled)
        }
        overlay.onOpenSettings = { [weak self] in self?.openSettings() }
        overlay.onColorChanged = { [weak self] slot, value in
            guard let self = self else { return }
            self.renderer.setColor(shaderIndex: self.renderer.currentShaderIndex, slot: slot, value: value)
            self.saveShaderSettings()
        }
        overlay.onColorPresetApplied = { [weak self] cs in
            guard let self = self else { return }
            self.renderer.setColorSet(shaderIndex: self.renderer.currentShaderIndex, cs)
            self.saveShaderSettings()
        }

        // Settings callbacks.
        settingsController.onIdleMinutesChanged = { [weak self] minutes in
            // Never keeps the last delay, so an off-list one stays in the popup.
            self?.autoScreensaverEnabled = minutes > 0
            if minutes > 0 { self?.autoScreensaverMinutes = Double(minutes) }
            self?.updateIdleMonitor()
        }
        settingsController.onShowInMenuBarToggled = { [weak self] enabled in
            self?.setShowInMenuBar(enabled)
        }
        settingsController.onHotCornerChanged = { [weak self] rawValue in
            guard let self = self else { return }
            self.hotCorner = HotCorner(rawValue: rawValue) ?? .none
            // Reset dwell state so a stale value from before the change
            // doesn't immediately trigger.
            self.hotCornerEnteredAt = nil
            self.hotCornerArmed = true
            self.updateIdleMonitor()
        }
        settingsController.onFrameRateChanged = { [weak self] fps in
            guard let self = self else { return }
            self.maxFrameRate = fps
            self.metalView.setActiveFps(fps)
        }
        settingsController.onResolutionChanged = { [weak self] i in
            guard let self = self else { return }
            self.resolution = i
            self.metalView.setResolution(i)
        }
        metalView.onResolutionStepped = { [weak self] i in
            self?.resolution = i
            self?.settingsController.model.resolution = i
        }
        settingsController.onIdleThrottleToggled = { [weak self] enabled in
            guard let self = self else { return }
            self.idleThrottleEnabled = enabled
            self.metalView.setIdleThrottleEnabled(enabled)
        }
        settingsController.onSaverChoiceChanged = { [weak self] choice in self?.setSaverChoice(choice) }
        settingsController.onScheduleChanged = { [weak self] schedule in self?.saverSchedule = schedule }
        renderer.onShaderChange = { [weak self] idx in
            guard let self = self else { return }
            UserDefaults.standard.set(ShaderCatalog.entries[idx].fragmentFunction, forKey: Defaults.shader)
            self.refreshOverlay(index: idx)
            self.metalView.onShaderChanged()
            self.overlay.applyOptionValues(
                self.renderer.optionValue(for: idx),
                mouseEffectsEnabled: self.renderer.mouseEffectsEnabled)
            self.overlay.applyColorSet(self.renderer.colorSet(for: idx))
        }
        metalView.onRequestWallpaperToggle   = { [weak self] in self?.toggleWallpaperMode() }
        metalView.onRequestScreensaverToggle = { [weak self] in self?.toggleScreensaverMode() }
        metalView.onRequestWallpaperExit = { [weak self] in
            if self?.mode == .wallpaper { self?.toggleWallpaperMode() }
        }
        metalView.onRequestScreensaverExit = { [weak self] in
            if self?.mode == .screensaver { self?.toggleScreensaverMode() }
        }

        window.contentView = content
        window.delegate = self
        window.makeFirstResponder(metalView)
        // At login, start quietly: no window, just the menu bar icon (or the
        // Dock icon without it), with the idle timer and hot corner live.
        if launchedAtLogin {
            if showInMenuBar { NSApp.setActivationPolicy(.accessory) }
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        // Restore persisted settings.
        if UserDefaults.standard.object(forKey: Defaults.mouseEffectsEnabled) != nil {
            renderer.mouseEffectsEnabled = UserDefaults.standard.bool(forKey: Defaults.mouseEffectsEnabled)
        }
        restoreShaderSettings()
        // The last shader shown, saved by fragment function so catalog changes
        // can't shift it; the flow field on first launch.
        let fns = ShaderCatalog.entries.map(\.fragmentFunction)
        renderer.selectShader(UserDefaults.standard.string(forKey: Defaults.shader).flatMap(fns.firstIndex)
                              ?? fns.firstIndex(of: "fs12_flowfield") ?? 0)
        // A scene picked before collections existed stays in the list.
        if !inCollection(renderer.currentShaderIndex) {
            collectionChanges[fns[renderer.currentShaderIndex]] = true
        }
        applyCollection()
        metalView.setActiveFps(maxFrameRate)
        metalView.setIdleThrottleEnabled(idleThrottleEnabled)
        metalView.setResolution(resolution)

        refreshOverlay(index: renderer.currentShaderIndex)
        overlay.applyOptionValues(
            renderer.optionValue(for: renderer.currentShaderIndex),
            mouseEffectsEnabled: renderer.mouseEffectsEnabled)
        overlay.applyColorSet(renderer.colorSet(for: renderer.currentShaderIndex))

        if showInMenuBar { installStatusItem() }
        updateIdleMonitor()

        updateOverlayTimer()
        installMenu()
    }

    private func refreshOverlay(index: Int) {
        overlay.render(index: index, coord: renderer.coord, intensity: renderer.intensity)
    }

    // A 10 Hz tick updates the coord/intensity readouts without pulling into
    // the render loop. It runs only while the chrome is on screen: not in
    // wallpaper or screensaver mode, nor while the window is hidden or covered.
    private func updateOverlayTimer() {
        let want = mode == .normal && window.occlusionState.contains(.visible)
        guard want != (overlayTimer != nil) else { return }
        overlayTimer?.invalidate()
        overlayTimer = nil
        guard want else { return }
        refreshOverlay(index: renderer.currentShaderIndex)
        let t = Timer(timeInterval: 1.0 / 10.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshOverlay(index: self.renderer.currentShaderIndex)
        }
        t.tolerance = 0.02
        RunLoop.main.add(t, forMode: .common)
        overlayTimer = t
    }
    func windowDidChangeOcclusionState(_ notification: Notification) { updateOverlayTimer() }

    // Wallpaper mode: drop the window onto the desktop layer (behind all
    // app windows, in front of the system wallpaper, behind desktop icons).
    // Clicks on blank desktop still reach us; clicks on icons go to Finder.
    func toggleWallpaperMode() {
        if mode == .screensaver { exitScreensaverMode() }
        if mode == .wallpaper {
            exitWallpaperMode()
        } else {
            enterWallpaperMode()
        }
    }

    // Screensaver mode: raise the window to .screenSaver level (above every-
    // thing), cover the screen, hide cursor, auto-cycle shaders. Click or
    // key press exits.
    func toggleScreensaverMode() {
        if mode == .wallpaper { exitWallpaperMode() }
        if mode == .screensaver {
            exitScreensaverMode()
        } else {
            enterScreensaverMode()
        }
    }

    private func snapshotWindowState() {
        savedFrame = window.frame
        savedStyleMask = window.styleMask
        savedLevel = window.level
        savedCollectionBehavior = window.collectionBehavior
    }
    private func restoreWindowState() {
        window.styleMask = savedStyleMask
        window.level = savedLevel
        window.collectionBehavior = savedCollectionBehavior
        window.setFrame(savedFrame, display: true)
        window.isMovable = true
        window.hasShadow = true
    }
    private func expandToScreen() {
        window.styleMask = [.borderless, .fullSizeContentView]
        if let screen = window.screen ?? NSScreen.main {
            window.setFrame(screen.frame, display: true)
        }
        window.isMovable = false
        window.hasShadow = false
    }

    private func enterWallpaperMode() {
        snapshotWindowState()
        expandToScreen()
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        overlay.setChromeHidden(true)
        metalView.setWallpaperMode(true)
        window.makeFirstResponder(metalView)
        mode = .wallpaper
    }
    private func exitWallpaperMode() {
        metalView.setWallpaperMode(false)
        overlay.setChromeHidden(false)
        restoreWindowState()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(metalView)
        mode = .normal
    }

    private func enterScreensaverMode() {
        // Normal-screensaver behavior: keep the currently chosen shader,
        // hide the cursor, and let the MetalContentView's auto-pilot drive
        // the "mouse" from the first frame.
        snapshotWindowState()
        expandToScreen()
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        overlay.setChromeHidden(true)
        metalView.setScreensaverMode(true)

        // Fade in. Start at 0 alpha, then animate to full opacity so the
        // transition from desktop → screensaver is smooth.
        window.alphaValue = 0.0
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(metalView)
        NSCursor.hide()
        mode = .screensaver

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.8
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.window.animator().alphaValue = 1.0
        }
    }
    private func exitScreensaverMode() {
        guard mode == .screensaver else { return }

        // Mark us out of screensaver mode immediately so the autopilot
        // stops driving the shader and rapid-fire exit events become
        // no-ops during the fade-out.
        mode = .normal
        metalView.setScreensaverMode(false)
        NSCursor.unhide()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.30
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.window.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            self?.finishScreensaverExit()
        })
    }
    private func finishScreensaverExit() {
        overlay.setChromeHidden(false)
        restoreWindowState()
        window.makeFirstResponder(metalView)
        window.alphaValue = 1.0

        if shouldRehideOnModeExit {
            shouldRehideOnModeExit = false
            window.orderOut(nil)
            // Without the menu bar icon the Dock icon is the only way back in.
            if showInMenuBar { NSApp.setActivationPolicy(.accessory) }
        } else {
            window.makeKeyAndOrderFront(nil)
        }
    }

    // Combined periodic check — the hand-over to the macOS screensaver, the
    // global idle timer (for auto-screensaver) and the hot-corner cursor
    // position. Every 0.3 s while a hot corner is set, fast enough for its
    // ~350 ms dwell; otherwise every 2 s, plenty for a delay in minutes. Off
    // while nothing needs it: no idle timer, no hot corner and no Ooid
    // screensaver on screen.
    private func updateIdleMonitor() {
        let want = autoScreensaverEnabled || hotCorner != .none || mode == .screensaver
        let interval: TimeInterval? = want ? (hotCorner != .none ? 0.3 : 2) : nil
        guard interval != idleCheckTimer?.timeInterval else { return }
        idleCheckTimer?.invalidate()
        idleCheckTimer = nil
        guard let interval else { return }
        lastSystemSaverActive = systemSaverActive
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.checkSaverHandOver()
            self?.checkIdle()
            self?.checkHotCorner()
        }
        timer.tolerance = interval / 6
        RunLoop.main.add(timer, forMode: .common)
        idleCheckTimer = timer
    }
    // When the macOS screensaver takes over (the schedule's window opens, or
    // a swap ends) while Ooid's is on screen, hand over to it. Only on the
    // flip, so starting Ooid's by hand inside the macOS window still works.
    private func checkSaverHandOver() {
        let system = systemSaverActive
        defer { lastSystemSaverActive = system }
        guard system, !lastSystemSaverActive, mode == .screensaver else { return }
        NSWorkspace.shared.openApplication(at: Self.systemSaverEngine,
                                           configuration: NSWorkspace.OpenConfiguration()) { [weak self] app, _ in
            // Fade Ooid's out only once the macOS one runs, so there's no
            // gap showing the desktop. If it can't start, Ooid's carries on.
            guard app != nil else { return }
            DispatchQueue.main.async { self?.exitScreensaverMode() }
        }
    }
    private func checkIdle() {
        guard autoScreensaverEnabled, mode != .screensaver else { return }
        let anyEvent = CGEventType(rawValue: ~0)!
        let idleSeconds = CGEventSource.secondsSinceLastEventType(
            .combinedSessionState, eventType: anyEvent)
        guard idleSeconds >= autoScreensaverMinutes * 60 else { idleFired = false; return }
        guard !idleFired else { return }
        // Ooid's own can't start from wallpaper mode (startAutoScreensaver),
        // so don't keep asking IOKit every tick while the wallpaper is up.
        guard systemSaverActive || mode == .normal else { return }
        // Don't fire while another process is keeping the display awake
        // (video playback, presentations, screen share, etc. — the same
        // signal the macOS screensaver uses). Asking costs an IPC round trip,
        // so through a film it's asked every 5 s, not every tick.
        guard CACurrentMediaTime() >= idleRetryAt else { return }
        if isDisplaySleepPrevented() { idleRetryAt = CACurrentMediaTime() + 5; return }
        idleFired = startAutoScreensaver()
    }

    // Idle timer and hot corner start whichever screensaver is active.
    // Returns false when nothing could start, so idle can retry later.
    @discardableResult
    private func startAutoScreensaver() -> Bool {
        if systemSaverActive {
            return NSWorkspace.shared.open(Self.systemSaverEngine)
        }
        // Ooid's own screensaver can't run from wallpaper mode (same window).
        guard mode == .normal else { return false }
        // If we're in menu-bar mode with the window hidden, bring the
        // window up so the screensaver has something to render on.
        if !window.isVisible {
            shouldRehideOnModeExit = true
            NSApp.setActivationPolicy(.regular)
            window.makeKeyAndOrderFront(nil)
        }
        enterScreensaverMode()
        return true
    }

    // Hot-corner check. Fires screensaver when the cursor dwells in the
    // user-selected corner of any attached display. Requires a short dwell
    // so passing-through doesn't trigger. Re-arms only after the cursor
    // leaves the corner.
    private func checkHotCorner() {
        guard hotCorner != .none, mode != .screensaver else {
            hotCornerEnteredAt = nil
            // Disarmed while Ooid's screensaver is up, so after it ends the
            // cursor has to leave the corner first: a key press that ended it
            // with the cursor still parked there mustn't start it again.
            // (Picking a corner in Settings or leaving it re-arms.)
            hotCornerArmed = false
            return
        }
        let mouse = NSEvent.mouseLocation
        let inCorner = NSScreen.screens.contains {
            isMouse(mouse, inCorner: hotCorner, of: $0)
        }

        if !inCorner {
            hotCornerEnteredAt = nil
            hotCornerArmed = true
            return
        }
        guard hotCornerArmed else { return }
        if hotCornerEnteredAt == nil {
            hotCornerEnteredAt = CACurrentMediaTime()
            return
        }
        if CACurrentMediaTime() - hotCornerEnteredAt! >= hotCornerDwell {
            hotCornerEnteredAt = nil
            hotCornerArmed = false  // stays unarmed until cursor leaves corner
            startAutoScreensaver()
        }
    }
    private func isMouse(_ p: NSPoint, inCorner corner: HotCorner, of screen: NSScreen) -> Bool {
        let f = screen.frame
        let t = hotCornerThreshold
        switch corner {
        case .none: return false
        case .topLeft:     return p.x <= f.minX + t && p.y >= f.maxY - t
        case .topRight:    return p.x >= f.maxX - t && p.y >= f.maxY - t
        case .bottomLeft:  return p.x <= f.minX + t && p.y <= f.minY + t
        case .bottomRight: return p.x >= f.maxX - t && p.y <= f.minY + t
        }
    }

    // Returns true if any process currently holds a PreventUserIdleDisplay-
    // Sleep assertion — e.g. a video playing in Safari / VLC / QuickTime,
    // or a Keynote presentation.
    private func isDisplaySleepPrevented() -> Bool {
        var dict: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&dict) == kIOReturnSuccess,
              let ns = dict?.takeRetainedValue() as NSDictionary?
        else { return false }
        for value in ns.allValues {
            guard let list = value as? [[String: Any]] else { continue }
            for props in list {
                guard
                    let type = props["AssertType"] as? String,
                    let level = props["AssertLevel"] as? Int, level > 0
                else { continue }
                if type == "PreventUserIdleDisplaySleep" ||
                   type == "NoDisplaySleepAssertion" {
                    return true
                }
            }
        }
        return false
    }

    // ---------------- Settings window ----------------
    private func openSettings() {
        let m = settingsController.model
        m.savedIdleMinutes = Int(autoScreensaverMinutes.rounded())
        m.idleMinutes = autoScreensaverEnabled ? m.savedIdleMinutes : 0
        m.hotCorner = hotCorner.rawValue
        m.saverChoice = saverChoice
        m.schedule = saverSchedule
        m.frameRate = maxFrameRate
        m.resolution = resolution
        m.idleThrottle = idleThrottleEnabled
        m.showInMenuBar = showInMenuBar
        settingsController.show()
    }
    @objc private func openSettingsAction(_ sender: Any?) { openSettings() }
    @objc private func checkForUpdatesAction(_ sender: Any?) { updater?.checkForUpdates(sender) }

    // ---------------- Menu bar item ----------------
    private func setShowInMenuBar(_ enabled: Bool) {
        showInMenuBar = enabled
        if enabled {
            installStatusItem()
        } else {
            removeStatusItem()
            // If the dock icon was hidden because the window was closed,
            // put it back so the user can reach the app normally.
            if !window.isVisible {
                NSApp.setActivationPolicy(.regular)
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
    private func installStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let icon = makeOoidMenuBarIcon()
            icon.isTemplate = true
            icon.accessibilityDescription = "Ooid"
            button.image = icon
        }
        let menu = NSMenu()
        menu.addItem(itemTitle: "Start Screensaver", selector: #selector(menuStartScreensaver(_:)))
        menu.addItem(itemTitle: "Wallpaper Mode", selector: #selector(menuToggleWallpaper(_:)))
        menu.addItem(makeSaverChoiceItem())
        menu.addItem(.separator())
        menu.addItem(itemTitle: "Show Window", selector: #selector(menuShowWindow(_:)))
        menu.addItem(itemTitle: "Settings…", selector: #selector(openSettingsAction(_:)), keyEquivalent: ",")
        if updater != nil {
            menu.addItem(itemTitle: "Check for Updates…", selector: #selector(checkForUpdatesAction(_:)))
        }
        menu.addItem(.separator())
        menu.addItem(itemTitle: "Quit Ooid", selector: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for i in menu.items where i.action != #selector(NSApplication.terminate(_:)) {
            i.target = self
        }
        item.menu = menu
        statusItem = item
    }
    private func removeStatusItem() {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    // Template icon for the menu bar — three ellipses rotated 60° apart
    // form an interlocking knot reminiscent of the app icon silhouette.
    // Uses lockFocus (not the draw-on-demand closure form) so the resulting
    // bitmap rep has real alpha pixels that honor `isTemplate = true`.
    // Template mode lets macOS tint it for light/dark menu bars.
    private func makeOoidMenuBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size)
        img.lockFocus()
        NSColor.black.setStroke()
        let cx = size.width  * 0.5
        let cy = size.height * 0.5
        let rx = size.width  * 0.45
        let ry = size.height * 0.22
        for angle in [0.0, 60.0, 120.0] {
            NSGraphicsContext.saveGraphicsState()
            let t = NSAffineTransform()
            t.translateX(by: cx, yBy: cy)
            t.rotate(byDegrees: CGFloat(angle))
            t.concat()
            let path = NSBezierPath(ovalIn: NSRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2))
            path.lineWidth = 1.5
            path.lineCapStyle = .round
            path.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
        img.unlockFocus()
        img.isTemplate = true
        return img
    }

    // "Screensaver" submenu: a line saying which one starts now when that's
    // timed, then the lasting choice (Ooid, macOS or on a schedule), a way to
    // the schedule's times, and swaps to the other one for a few hours.
    // menuNeedsUpdate fills in titles and checkmarks each time it opens.
    private static let saverNowTag = -1
    private func makeSaverChoiceItem() -> NSMenuItem {
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").tag = Self.saverNowTag
        let nowSeparator = NSMenuItem.separator()
        nowSeparator.tag = Self.saverNowTag
        menu.addItem(nowSeparator)
        menu.addItem(itemTitle: "Ooid", selector: #selector(saverChoiceAction(_:))).tag = 0
        menu.addItem(itemTitle: "macOS", selector: #selector(saverChoiceAction(_:))).tag = 1
        menu.addItem(itemTitle: "On a Schedule", selector: #selector(saverChoiceAction(_:))).tag = 2
        menu.addItem(itemTitle: "Edit Schedule…", selector: #selector(openSettingsAction(_:)))
        menu.addItem(.separator())
        for h in Self.swapHours {
            menu.addItem(itemTitle: "", selector: #selector(swapSaverAction(_:))).tag = h
        }
        for i in menu.items where i.action != nil { i.target = self }
        let item = NSMenuItem(title: "Screensaver", action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
    // View → Collection: every scene, checked when it's in the list, then
    // two shortcuts. validateMenuItem keeps the checkmarks current.
    private static let allScenesTag = -1, defaultCollectionTag = -2
    private func makeCollectionItem() -> NSMenuItem {
        let menu = NSMenu()
        for (i, e) in ShaderCatalog.entries.enumerated() {
            menu.addItem(itemTitle: e.shortLabel, selector: #selector(collectionAction(_:))).tag = i
        }
        menu.addItem(.separator())
        menu.addItem(itemTitle: "All Scenes", selector: #selector(collectionAction(_:))).tag = Self.allScenesTag
        menu.addItem(itemTitle: "Default Collection", selector: #selector(collectionAction(_:))).tag = Self.defaultCollectionTag
        for i in menu.items where i.action != nil { i.target = self }
        let item = NSMenuItem(title: "Collection", action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
    @objc private func collectionAction(_ sender: NSMenuItem) {
        let fns = ShaderCatalog.entries.map(\.fragmentFunction)
        switch sender.tag {
        case Self.allScenesTag: collectionChanges = Dictionary(uniqueKeysWithValues: fns.map { ($0, true) })
        case Self.defaultCollectionTag: collectionChanges = [:]
        default: collectionChanges[fns[sender.tag]] = !inCollection(sender.tag)
        }
        // A scene that just left the list hands over to the next one in it.
        let list = ShaderCatalog.entries.indices.filter(inCollection)
        let current = renderer.currentShaderIndex
        if !list.contains(current), let next = list.first(where: { $0 > current }) ?? list.first {
            renderer.selectShader(next)
        }
        applyCollection()
    }

    @objc private func saverChoiceAction(_ sender: NSMenuItem) { setSaverChoice(sender.tag) }
    @objc private func swapSaverAction(_ sender: NSMenuItem) {
        saverSwapToSystem = !plannedSystemSaver(at: Date())
        saverSwapUntil = Date().addingTimeInterval(Double(sender.tag) * 3600)
    }

    @objc private func menuStartScreensaver(_ sender: Any?) {
        bringWindowToFrontIfHidden()
        if mode != .screensaver { toggleScreensaverMode() }  // from wallpaper mode too, like S
    }
    @objc private func menuToggleWallpaper(_ sender: Any?) {
        bringWindowToFrontIfHidden()
        toggleWallpaperMode()
    }
    @objc private func menuShowWindow(_ sender: Any?) {
        bringWindowToFrontIfHidden()
    }
    private func bringWindowToFrontIfHidden() {
        if !window.isVisible {
            NSApp.setActivationPolicy(.regular)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // ---------------- NSWindowDelegate ----------------
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if showInMenuBar {
            // Hide the window, drop to accessory mode so the dock icon
            // disappears. The status-item menu remains as the only way in.
            window.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
            return false
        }
        return true
    }

    // Clicking the Dock icon, or opening Ooid again from Finder or Spotlight,
    // brings back a window that was hidden (closed in menu bar mode, or never
    // shown after a quiet start at login).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !window.isVisible, !window.isMiniaturized else { return true }
        bringWindowToFrontIfHidden()
        return false
    }

    // Closing the main window quits, unless the menu bar icon keeps Ooid
    // running (windowShouldClose hides it instead, so this isn't reached).
    // Tied to the main window, not the last window: after a quiet start at
    // login it was never shown, and closing Settings or an update alert must
    // not quit Ooid.
    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    // The standard app, View and Window menus. Items without a target go
    // to the key window or NSApp.
    private func installMenu() {
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            return item
        }
        func item(_ title: String, _ action: Selector, _ key: String = "",
                  _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = modifiers
            i.target = target
            return i
        }
        let appItems = [item("About Ooid", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))]
            + (updater != nil ? [item("Check for Updates…", #selector(checkForUpdatesAction(_:)), target: self)] : [])
            + [.separator(),
               item("Settings…", #selector(openSettingsAction(_:)), ",", target: self),
               .separator(),
               item("Hide Ooid", #selector(NSApplication.hide(_:)), "h"),
               item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
               item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
               .separator(),
               item("Quit Ooid", #selector(NSApplication.terminate(_:)), "q")]
        // AppKit retitles the full screen item to Enter or Exit Full Screen.
        let viewItems = [item("Start Screensaver", #selector(menuStartScreensaver(_:)), target: self),
                         item("Wallpaper Mode", #selector(menuToggleWallpaper(_:)), target: self),
                         makeSaverChoiceItem(),
                         makeCollectionItem(),
                         .separator(),
                         item("Toggle Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f")]
        let windowMenu = submenu("Window", [item("Close", #selector(NSWindow.performClose(_:)), "w"),
                                            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
                                            item("Zoom", #selector(NSWindow.performZoom(_:))),
                                            .separator(),
                                            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))])
        let main = NSMenu()
        main.addItem(submenu("Ooid", appItems))
        main.addItem(submenu("View", viewItems))
        main.addItem(windowMenu)
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu.submenu
    }
}

extension AppDelegate: NSMenuItemValidation, NSMenuDelegate {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(menuToggleWallpaper(_:)) { item.state = mode == .wallpaper ? .on : .off }
        if item.action == #selector(collectionAction(_:)) {
            let list = renderer.collection
            switch item.tag {
            case Self.allScenesTag: item.state = list.count == ShaderCatalog.entries.count ? .on : .off
            case Self.defaultCollectionTag:
                let fns = Set(list.map { ShaderCatalog.entries[$0].fragmentFunction })
                item.state = fns == ShaderCatalog.defaultCollection ? .on : .off
            default:
                item.state = list.contains(item.tag) ? .on : .off
                return list != [item.tag]   // the list can't go empty
            }
        }
        return true
    }

    // The Screensaver submenu, refreshed each time it opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        let change = nextSaverChange()
        for item in menu.items {
            switch item.action {
            case #selector(saverChoiceAction(_:)):
                item.state = saverChoice == item.tag ? .on : .off
                if item.tag == 2 { item.title = "On a Schedule (\(saverSchedule.summary))" }
            case #selector(swapSaverAction(_:)):
                let other = plannedSystemSaver(at: Date()) ? "Ooid" : "macOS"
                item.title = "\(other) for \(item.tag) Hour\(item.tag == 1 ? "" : "s")"
            default:
                // "Now: Ooid until 22:00", shown while a schedule or swap
                // decides which one starts.
                guard item.tag == Self.saverNowTag else { break }
                item.isHidden = change == nil
                if let change, !item.isSeparatorItem {
                    item.title = "Now: \(systemSaverActive ? "macOS" : "Ooid") until "
                        + change.formatted(date: .omitted, time: .shortened)
                }
            }
        }
    }
}

// Bootstrap: NSApplicationMain is not used because we're a pure SPM executable
// with no Info.plist. Build an NSApplication manually.
private extension NSMenu {
    @discardableResult
    func addItem(itemTitle: String, selector: Selector, keyEquivalent: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: itemTitle, action: selector, keyEquivalent: keyEquivalent)
        addItem(i)
        return i
    }
}

if CommandLine.arguments.contains("--bench") {
    let args = CommandLine.arguments
    func arg(_ k: String) -> String? { args.firstIndex(of: k).map { args[$0 + 1] } }
    do { try Bench.run(pngDir: arg("--png"), pacedFps: arg("--paced").flatMap(Double.init), only: arg("--only"),
                       quality: arg("--quality").flatMap(Double.init) ?? 1) }
    catch { print(error); exit(1) }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
