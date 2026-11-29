import AppKit
import ServiceManagement

// Proper settings window. Separate from the in-shader "Tune" panel so it can
// be opened from the menu bar even when the main window is hidden.
final class SettingsController: NSObject, NSWindowDelegate {

    // Callbacks — AppDelegate wires these up to persist to UserDefaults and
    // reconfigure the idle monitor / menu-bar item.
    var onAutoScreensaverToggled: ((Bool) -> Void)?
    var onTimeoutMinutesChanged: ((Double) -> Void)?
    var onShowInMenuBarToggled: ((Bool) -> Void)?
    var onHotCornerChanged: ((Int) -> Void)?
    var onFrameRateChanged: ((Int) -> Void)?
    var onIdleThrottleToggled: ((Bool) -> Void)?
    var onResolutionChanged: ((Int) -> Void)?
    var onSaverChoiceChanged: ((Int) -> Void)?
    var onScheduleChanged: ((SaverSchedule) -> Void)?

    // Login items and the bundled screensaver only exist for the packaged
    // .app, not under `swift run`.
    private static let isPackagedApp = Bundle.main.bundleURL.pathExtension == "app"
    private static let bundledBlackSaver: URL? = {
        let u = Bundle.main.builtInPlugInsURL?.appendingPathComponent("Ooid Black.saver")
        return u.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }()

    // Frame-rate options. 30 is the GPU-friendly default; 60 is standard
    // smooth; 120 unlocks ProMotion for users who want maximum fluidity.
    static let frameRateOptions: [Int] = [30, 60, 120]

    // Render resolution: a multiplier on each shader's renderScale, which is
    // tuned to ~0.24 ms/frame on a 16" MBP. The view caps the result at the
    // display's own pixels, so High already reaches native for most shaders
    // and costs at most 16× the Battery saver budget for the heaviest ones;
    // Display renders every shader at native whatever it costs.
    static let resolutionOptions: [(name: String, scale: CGFloat)] = [
        ("Battery saver", 1), ("Balanced", 2), ("High", 4), ("Display (native)", .infinity),
    ]
    static let defaultResolution = 2

    private var window: NSWindow?

    // Controls
    private let autoEnableCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let timeoutSlider = NSSlider(value: 5, minValue: 1, maxValue: 30, target: nil, action: nil)
    private let timeoutValue  = NSTextField(labelWithString: "5 min")
    private let showInMenuBarCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let hotCornerPopup = NSPopUpButton(title: "", target: nil, action: nil)
    private let frameRatePopup = NSPopUpButton(title: "", target: nil, action: nil)
    private let idleThrottleCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let resolutionPopup = NSPopUpButton(title: "", target: nil, action: nil)
    private let saverPopup = NSPopUpButton(title: "", target: nil, action: nil)
    private let scheduleStartPicker = NSDatePicker()
    private let scheduleEndPicker = NSDatePicker()
    private var scheduleViews: [NSView] = []
    private let openAtLoginCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let openAtLoginNote = NSTextField(wrappingLabelWithString: "")
    private var placed = false

    func show(autoEnabled: Bool, minutes: Double, showInMenuBar: Bool, hotCorner: Int,
              frameRate: Int, idleThrottle: Bool, resolution: Int,
              saverChoice: Int, schedule: SaverSchedule) {
        buildWindowIfNeeded()
        autoEnableCheckbox.state = autoEnabled ? .on : .off
        timeoutSlider.doubleValue = minutes
        timeoutValue.stringValue = "\(Int(round(minutes))) min"
        showInMenuBarCheckbox.state = showInMenuBar ? .on : .off
        hotCornerPopup.selectItem(at: hotCorner)
        selectFrameRate(frameRate)
        idleThrottleCheckbox.state = idleThrottle ? .on : .off
        resolutionPopup.selectItem(at: resolution)
        scheduleStartPicker.dateValue = Self.date(atMinute: schedule.start)
        scheduleEndPicker.dateValue = Self.date(atMinute: schedule.end)
        refreshEnabledStates()
        refreshOpenAtLogin()
        showSaverChoice(saverChoice)  // last: it fits the window to the filled-in rows

        guard let window = window else { return }
        if !placed { window.center(); placed = true }  // once; after that it stays where the user put it
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // Also called when the menu changes the choice, to keep an open window in sync.
    func showSaverChoice(_ choice: Int) {
        guard let w = window, let content = w.contentView else { return }
        saverPopup.selectItem(at: choice)
        for v in scheduleViews { v.isHidden = choice != 2 }
        // Fit the window's height to the rows now shown, keeping its top edge
        // in place, but lift it rather than let the bottom slip under the Dock.
        // ponytail: a screen shorter than the window still clips its bottom;
        // split Settings into tabs if that ever matters.
        let size = NSSize(width: content.frame.width, height: content.fittingSize.height)
        var frame = w.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: w.frame.minX, y: w.frame.maxY - frame.height)
        if let visible = (w.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        w.setFrame(frame, display: true)
    }

    private static func date(atMinute m: Int) -> Date {
        Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date())!
    }
    private static func minute(of picker: NSDatePicker) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: picker.dateValue)
        return c.hour! * 60 + c.minute!
    }

    // The login item's state lives in macOS (the user can change it in System
    // Settings), so read it back every time instead of storing a copy.
    private func refreshOpenAtLogin() {
        guard Self.isPackagedApp else { return }
        let status = SMAppService.mainApp.status
        openAtLoginCheckbox.state = status == .enabled || status == .requiresApproval ? .on : .off
        openAtLoginNote.stringValue = status == .requiresApproval
            ? "Allow Ooid in System Settings → General → Login Items to finish turning this on."
            : "Ooid starts quietly at login, with no window, so the screensaver is ready."
    }
    func windowDidBecomeKey(_ notification: Notification) { refreshOpenAtLogin() }

    private func selectFrameRate(_ fps: Int) {
        let idx = Self.frameRateOptions.firstIndex(of: fps) ?? 0
        frameRatePopup.selectItem(at: idx)
    }

    private func buildWindowIfNeeded() {
        guard window == nil else { return }

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 260),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        w.title = "Settings"
        w.isReleasedWhenClosed = false
        w.delegate = self

        // ---- Screensaver section ----
        let ssHeader = sectionHeader("Screensaver")

        autoEnableCheckbox.title = "Start screensaver automatically when idle"
        autoEnableCheckbox.target = self
        autoEnableCheckbox.action = #selector(autoEnableChanged(_:))

        let timeoutLabel = rowLabel("Timeout")

        timeoutValue.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timeoutValue.alignment = .right

        timeoutSlider.isContinuous = true
        timeoutSlider.allowsTickMarkValuesOnly = true
        timeoutSlider.numberOfTickMarks = 30
        timeoutSlider.target = self
        timeoutSlider.action = #selector(timeoutSliderChanged(_:))
        timeoutSlider.translatesAutoresizingMaskIntoConstraints = false
        timeoutSlider.widthAnchor.constraint(equalToConstant: 280).isActive = true

        let timeoutHeader = NSStackView(views: [timeoutLabel, timeoutValue])
        timeoutHeader.orientation = .horizontal
        timeoutHeader.distribution = .equalSpacing
        timeoutHeader.translatesAutoresizingMaskIntoConstraints = false
        timeoutHeader.widthAnchor.constraint(equalToConstant: 280).isActive = true

        let timeoutRow = NSStackView(views: [timeoutHeader, timeoutSlider])
        timeoutRow.orientation = .vertical
        timeoutRow.alignment = .leading
        timeoutRow.spacing = 4

        let note = noteLabel("Won't start while another app is keeping the display awake (video playback, presentations).")

        // Hot-corner picker — shove the cursor into a corner to trigger
        // the screensaver instantly (dwell ~350 ms, auto-re-arms on leave).
        let hotCornerLabel = rowLabel("Hot corner")
        hotCornerPopup.removeAllItems()
        hotCornerPopup.addItems(withTitles: ["None", "Top-Left", "Top-Right", "Bottom-Left", "Bottom-Right"])
        hotCornerPopup.target = self
        hotCornerPopup.action = #selector(hotCornerChanged(_:))
        hotCornerPopup.translatesAutoresizingMaskIntoConstraints = false
        hotCornerPopup.widthAnchor.constraint(equalToConstant: 170).isActive = true

        let hotCornerRow = NSStackView(views: [hotCornerLabel, hotCornerPopup])
        hotCornerRow.orientation = .horizontal
        hotCornerRow.spacing = 10
        hotCornerRow.alignment = .firstBaseline

        // Which screensaver the idle timer and hot corner start. Same choice
        // as the Screensaver menu, which also has the timed swaps.
        let saverLabel = rowLabel("Use")
        saverPopup.removeAllItems()
        saverPopup.addItems(withTitles: ["Ooid", "macOS", "On a schedule"])
        saverPopup.target = self
        saverPopup.action = #selector(saverChoiceChanged(_:))
        saverPopup.translatesAutoresizingMaskIntoConstraints = false
        saverPopup.widthAnchor.constraint(equalToConstant: 170).isActive = true
        let saverRow = NSStackView(views: [saverLabel, saverPopup])
        saverRow.orientation = .horizontal
        saverRow.spacing = 10
        saverRow.alignment = .firstBaseline
        let saverNote = noteLabel("The timer in System Settings → Lock Screen still starts the macOS screensaver on its own. Ooid's screensaver doesn't lock the Mac; the macOS one follows your Lock Screen password setting.")

        for p in [scheduleStartPicker, scheduleEndPicker] {
            p.datePickerStyle = .textFieldAndStepper
            p.datePickerElements = .hourMinute
            p.target = self
            p.action = #selector(scheduleChanged(_:))
        }
        let scheduleRow = NSStackView(views: [rowLabel("macOS from"), scheduleStartPicker,
                                              rowLabel("to"), scheduleEndPicker])
        scheduleRow.orientation = .horizontal
        scheduleRow.spacing = 8
        scheduleRow.alignment = .firstBaseline
        let scheduleNote = noteLabel("Ooid runs the rest of the day. If its screensaver is on when the macOS time starts, it hands over.")
        scheduleViews = [scheduleRow, scheduleNote]

        let blackButton = NSButton(title: "Install Ooid Black…", target: self, action: #selector(installBlackSaver(_:)))
        let blackNote = noteLabel("A plain black macOS screensaver that uses no GPU. Ooid adds it to your screen savers and opens System Settings, where you pick it in \(Self.screenSaverSettings.name).")
        blackButton.isHidden = Self.bundledBlackSaver == nil
        blackNote.isHidden = blackButton.isHidden

        let screensaver = NSStackView(views: [ssHeader, autoEnableCheckbox, timeoutRow, hotCornerRow, note,
                                              saverRow, saverNote, scheduleRow, scheduleNote, blackButton, blackNote])
        screensaver.orientation = .vertical
        screensaver.alignment = .leading
        screensaver.spacing = 10

        // ---- General section ----
        let generalHeader = sectionHeader("General")

        showInMenuBarCheckbox.title = "Show in menu bar"
        showInMenuBarCheckbox.target = self
        showInMenuBarCheckbox.action = #selector(showInMenuBarChanged(_:))

        let menuBarNote = noteLabel("When enabled, closing the window hides the dock icon instead of quitting — the app stays running and accessible from the menu bar.")

        // Frame-rate popup. 30 is the GPU-minimising default; users with
        // ProMotion displays or a preference for smoother motion can raise
        // it here. Idle rate (when nothing's interacting) stays at 15 fps
        // regardless — the GPU only spins fast when something's moving.
        let frameRateLabel = rowLabel("Frame rate")
        frameRatePopup.removeAllItems()
        frameRatePopup.addItems(withTitles: Self.frameRateOptions.map { "\($0) fps" })
        frameRatePopup.target = self
        frameRatePopup.action = #selector(frameRateChanged(_:))
        frameRatePopup.translatesAutoresizingMaskIntoConstraints = false
        frameRatePopup.widthAnchor.constraint(equalToConstant: 120).isActive = true

        let frameRateRow = NSStackView(views: [frameRateLabel, frameRatePopup])
        frameRateRow.orientation = .horizontal
        frameRateRow.spacing = 10
        frameRateRow.alignment = .firstBaseline

        let frameRateNote = noteLabel("Higher rates look smoother but use more GPU.")

        let resolutionLabel = rowLabel("Resolution")
        resolutionPopup.removeAllItems()
        resolutionPopup.addItems(withTitles: Self.resolutionOptions.map(\.name))
        resolutionPopup.target = self
        resolutionPopup.action = #selector(resolutionChanged(_:))
        resolutionPopup.translatesAutoresizingMaskIntoConstraints = false
        resolutionPopup.widthAnchor.constraint(equalToConstant: 170).isActive = true

        let resolutionRow = NSStackView(views: [resolutionLabel, resolutionPopup])
        resolutionRow.orientation = .horizontal
        resolutionRow.spacing = 10
        resolutionRow.alignment = .firstBaseline

        let resolutionNote = noteLabel("Sharper looks better but uses more GPU. High draws most shaders at your display's resolution; Display draws every one at it, including the heaviest. - and = step through these while Ooid is in front.")

        idleThrottleCheckbox.title = "Reduce to 15 fps when idle"
        idleThrottleCheckbox.target = self
        idleThrottleCheckbox.action = #selector(idleThrottleChanged(_:))

        let idleThrottleNote = noteLabel("Saves GPU when the shader is animating on its own. Turn off for perfectly steady motion at the chosen frame rate.")

        openAtLoginCheckbox.title = "Open at login"
        openAtLoginCheckbox.target = self
        openAtLoginCheckbox.action = #selector(openAtLoginChanged(_:))
        styleNote(openAtLoginNote)
        openAtLoginCheckbox.isHidden = !Self.isPackagedApp
        openAtLoginNote.isHidden = !Self.isPackagedApp

        let general = NSStackView(views: [generalHeader, openAtLoginCheckbox, openAtLoginNote,
                                          showInMenuBarCheckbox, menuBarNote,
                                          frameRateRow, frameRateNote,
                                          resolutionRow, resolutionNote,
                                          idleThrottleCheckbox, idleThrottleNote])
        general.orientation = .vertical
        general.alignment = .leading
        general.spacing = 10

        // ---- Root layout ----
        let root = NSStackView(views: [screensaver, divider(), general])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 18
        root.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 22, right: 24)
        root.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        w.contentView = content
        window = w
    }

    private func sectionHeader(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        return label
    }
    private func rowLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        return label
    }
    private func noteLabel(_ text: String) -> NSTextField {
        let note = NSTextField(wrappingLabelWithString: text)
        styleNote(note)
        return note
    }
    private func styleNote(_ note: NSTextField) {
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .tertiaryLabelColor
        note.maximumNumberOfLines = 3
        note.preferredMaxLayoutWidth = 380
    }
    private func divider() -> NSView {
        let v = NSBox()
        v.boxType = .separator
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 412).isActive = true
        return v
    }

    private func refreshEnabledStates() {
        let on = autoEnableCheckbox.state == .on
        timeoutSlider.isEnabled = on
        timeoutValue.textColor = on ? .labelColor : .tertiaryLabelColor
    }

    @objc private func autoEnableChanged(_ sender: NSButton) {
        refreshEnabledStates()
        onAutoScreensaverToggled?(sender.state == .on)
    }
    @objc private func timeoutSliderChanged(_ sender: NSSlider) {
        let m = round(sender.doubleValue)
        timeoutValue.stringValue = "\(Int(m)) min"
        onTimeoutMinutesChanged?(m)
    }
    @objc private func showInMenuBarChanged(_ sender: NSButton) {
        onShowInMenuBarToggled?(sender.state == .on)
    }
    @objc private func hotCornerChanged(_ sender: NSPopUpButton) {
        onHotCornerChanged?(sender.indexOfSelectedItem)
    }
    @objc private func frameRateChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard idx >= 0 && idx < Self.frameRateOptions.count else { return }
        onFrameRateChanged?(Self.frameRateOptions[idx])
    }
    @objc private func resolutionChanged(_ sender: NSPopUpButton) {
        onResolutionChanged?(sender.indexOfSelectedItem)
    }
    @objc private func idleThrottleChanged(_ sender: NSButton) {
        onIdleThrottleToggled?(sender.state == .on)
    }
    @objc private func saverChoiceChanged(_ sender: NSPopUpButton) {
        onSaverChoiceChanged?(sender.indexOfSelectedItem)
    }
    @objc private func scheduleChanged(_ sender: NSDatePicker) {
        onScheduleChanged?(SaverSchedule(start: Self.minute(of: scheduleStartPicker),
                                         end: Self.minute(of: scheduleEndPicker)))
    }
    @objc private func openAtLoginChanged(_ sender: NSButton) {
        do {
            if sender.state == .on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            showError(error)
        }
        refreshOpenAtLogin()
    }

    // Where System Settings keeps the screensaver picker: its own pane up to
    // macOS 15, a sheet in Wallpaper since macOS 26.
    private static let screenSaverSettings: (name: String, url: String) =
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
            ? ("Wallpaper → Screen Saver", "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension")
            : ("Screen Saver", "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension")

    // Copies Ooid Black into ~/Library/Screen Savers, replacing an older copy,
    // and opens the screensaver settings. Picking it there is up to the user:
    // since Sonoma the choice lives in a private wallpaper store.
    // ponytail: an installed copy isn't refreshed when Ooid updates; compare
    // CFBundleVersion at launch if Ooid Black ever changes.
    @objc private func installBlackSaver(_ sender: Any?) {
        guard let source = Self.bundledBlackSaver else { return }
        let fm = FileManager.default
        do {
            let dir = try fm.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                .appendingPathComponent("Screen Savers")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = dir.appendingPathComponent(source.lastPathComponent)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: source, to: target)
        } catch {
            showError(error)
            return
        }
        NSWorkspace.shared.open(URL(string: Self.screenSaverSettings.url)!)
    }

    private func showError(_ error: Error) {
        guard let window = window else { return }
        NSAlert(error: error).beginSheetModal(for: window)
    }
}
