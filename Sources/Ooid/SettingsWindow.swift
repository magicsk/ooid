import AppKit
import ServiceManagement
import SwiftUI

// What the Settings window shows. AppDelegate fills it in before showing the
// window, and again when the menu or a shortcut changes a value behind it;
// the form's own edits go out through SettingsController's callbacks.
final class SettingsModel: ObservableObject {
    @Published var idleMinutes = 0      // 0 = never
    @Published var savedIdleMinutes = 5 // the delay Never keeps for later
    @Published var hotCorner = 0
    @Published var saverChoice = 0      // 0 = Ooid, 1 = macOS, 2 = on a schedule
    @Published var schedule = SaverSchedule.default
    @Published var frameRate = 30
    @Published var resolution = SettingsController.defaultResolution
    @Published var idleThrottle = true
    @Published var showInMenuBar = false
    @Published var loginStatus = SMAppService.Status.notRegistered
}

// The Settings window. Separate from the in-shader Tune panel so it can be
// opened from the menu bar even when the main window is hidden.
final class SettingsController: NSObject, NSWindowDelegate {

    // AppDelegate wires these up to persist to UserDefaults and reconfigure
    // the idle monitor, renderer and menu bar item.
    var onIdleMinutesChanged: ((Int) -> Void)?
    var onHotCornerChanged: ((Int) -> Void)?
    var onSaverChoiceChanged: ((Int) -> Void)?
    var onScheduleChanged: ((SaverSchedule) -> Void)?
    var onFrameRateChanged: ((Int) -> Void)?
    var onResolutionChanged: ((Int) -> Void)?
    var onIdleThrottleToggled: ((Bool) -> Void)?
    var onShowInMenuBarToggled: ((Bool) -> Void)?

    let model = SettingsModel()

    // Login items and the bundled screensaver only exist for the packaged
    // .app, not under `swift run`.
    static let isPackagedApp = Bundle.main.bundleURL.pathExtension == "app"
    static let bundledBlackSaver: URL? = {
        let u = Bundle.main.builtInPlugInsURL?.appendingPathComponent("Ooid Black.saver")
        return u.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }()

    static let idleMinuteOptions = [1, 2, 5, 10, 15, 20, 30]
    static let hotCornerNames = ["None", "Top Left", "Top Right", "Bottom Left", "Bottom Right"]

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

    // Where System Settings keeps the screensaver picker: its own pane up to
    // macOS 15, a sheet in Wallpaper since macOS 26.
    static let screenSaverSettings: (name: String, url: String) =
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
            ? ("Wallpaper → Screen Saver", "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension")
            : ("Screen Saver", "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension")

    private var window: NSWindow?

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(model: model, controller: self))
            host.sizingOptions = .preferredContentSize  // the window takes the form's height
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable]
            w.title = "Settings"
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.setContentSize(host.view.fittingSize)  // the form's size arrives a run-loop turn late
            w.center()  // once; after that it stays where the user put it
            window = w
        }
        refreshOpenAtLogin()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(nil)  // no time field in edit mode until clicked
        NSApp.activate(ignoringOtherApps: true)
    }

    // The login item's state lives in macOS (the user can change it in System
    // Settings), so read it back every time instead of storing a copy.
    private func refreshOpenAtLogin() {
        if Self.isPackagedApp { model.loginStatus = SMAppService.mainApp.status }
    }
    func windowDidBecomeKey(_ notification: Notification) { refreshOpenAtLogin() }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            showError(error)
        }
        refreshOpenAtLogin()
    }

    // Copies Ooid Black into ~/Library/Screen Savers, replacing an older copy,
    // and opens the screensaver settings. Picking it there is up to the user:
    // since Sonoma the choice lives in a private wallpaper store.
    // ponytail: an installed copy isn't refreshed when Ooid updates; compare
    // CFBundleVersion at launch if Ooid Black ever changes.
    func installBlackSaver() {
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

// The form itself, laid out like System Settings.
private struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    let controller: SettingsController

    var body: some View {
        Form {
            Section {
                Picker("Start when idle", selection: bind(\.idleMinutes) {
                    if $0 > 0 { model.savedIdleMinutes = $0 }
                    controller.onIdleMinutesChanged?($0)
                }) {
                    Text("Never").tag(0)
                    // A delay the old 1–30 slider saved stays selectable.
                    ForEach(Set(SettingsController.idleMinuteOptions + [model.savedIdleMinutes]).sorted(),
                            id: \.self) { m in
                        Text("After \(m) minute\(m == 1 ? "" : "s")").tag(m)
                    }
                }
                Picker("Hot corner", selection: bind(\.hotCorner) { controller.onHotCornerChanged?($0) }) {
                    ForEach(SettingsController.hotCornerNames.indices, id: \.self) {
                        Text(SettingsController.hotCornerNames[$0]).tag($0)
                    }
                }
            } header: {
                Text("Screensaver")
            } footer: {
                note("The idle timer waits while a video or presentation keeps the display awake.")
            }

            Section {
                Picker("Screensaver", selection: bind(\.saverChoice) { controller.onSaverChoiceChanged?($0) }) {
                    Text("Ooid").tag(0)
                    Text("macOS").tag(1)
                    Text("On a Schedule").tag(2)
                }
                timeRow("Switch to macOS at", \.start)
                timeRow("Switch back to Ooid at", \.end)
                if SettingsController.bundledBlackSaver != nil {
                    LabeledContent {
                        Button("Install…") { controller.installBlackSaver() }
                    } label: {
                        Text("Ooid Black")
                        Text("A black macOS screensaver that uses no GPU.")
                    }
                }
            } header: {
                Text("Ooid or macOS")
            } footer: {
                note("Ooid's screensaver doesn't lock your Mac. The macOS one follows your Lock Screen settings, and its own timer there still starts it.")
            }

            Section {
                Picker("Frame rate", selection: bind(\.frameRate) { controller.onFrameRateChanged?($0) }) {
                    ForEach(SettingsController.frameRateOptions, id: \.self) { Text("\($0) fps").tag($0) }
                }
                Picker("Resolution", selection: bind(\.resolution) { controller.onResolutionChanged?($0) }) {
                    ForEach(SettingsController.resolutionOptions.indices, id: \.self) {
                        Text(SettingsController.resolutionOptions[$0].name).tag($0)
                    }
                }
                Toggle("Reduce to 15 fps when idle", isOn: bind(\.idleThrottle) { controller.onIdleThrottleToggled?($0) })
            } header: {
                Text("Rendering")
            } footer: {
                note("Higher settings look smoother and sharper but use more GPU. Press -\u{2060}\u{00A0}and\u{00A0}= in the Ooid window to step the resolution.")
            }

            Section {
                if SettingsController.isPackagedApp {
                    Toggle(isOn: Binding(get: { [.enabled, .requiresApproval].contains(model.loginStatus) },
                                         set: { controller.setOpenAtLogin($0) })) {
                        Text("Open at login")
                        if model.loginStatus == .requiresApproval {
                            Text("Allow Ooid in System Settings → General → Login Items to finish turning this on.")
                        }
                    }
                }
                Toggle("Show in menu bar", isOn: bind(\.showInMenuBar) { controller.onShowInMenuBarToggled?($0) })
            } header: {
                Text("General")
            } footer: {
                note("At login Ooid starts without a window. With the menu bar icon, closing the window keeps Ooid running.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        // On a screen shorter than the form, the window stops above the Dock
        // and the form scrolls. 40 pt leaves room for the title bar.
        .frame(maxHeight: (NSScreen.main?.visibleFrame.height ?? 800) - 40)
    }

    // A binding that stores the edit in the model and passes it on. Values
    // AppDelegate pushes into the model don't come back out this way.
    private func bind<T>(_ key: ReferenceWritableKeyPath<SettingsModel, T>, _ changed: @escaping (T) -> Void) -> Binding<T> {
        Binding(get: { model[keyPath: key] }, set: { model[keyPath: key] = $0; changed($0) })
    }
    // A schedule time: the label on the left, a compact time field on the
    // right (a bare DatePicker row stretches its field across the form).
    private func timeRow(_ title: String, _ key: WritableKeyPath<SaverSchedule, Int>) -> some View {
        let time = Binding(get: { SaverSchedule.date(atMinute: model.schedule[keyPath: key]) },
                           set: {
                               model.schedule[keyPath: key] = SaverSchedule.minute(of: $0)
                               controller.onScheduleChanged?(model.schedule)
                           })
        return LabeledContent(title) {
            DatePicker(title, selection: time, displayedComponents: .hourAndMinute).labelsHidden().fixedSize()
        }
    }
    // Left-aligned and in line with the row labels; a footer otherwise
    // right-aligns its lines.
    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .fixedSize(horizontal: false, vertical: true)
    }
}
