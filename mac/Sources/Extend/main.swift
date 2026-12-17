import AppKit
import ExtendCore
import ExtendKit
import ServiceManagement

// Extend: a menu bar app that turns a USB-connected Android tablet into a
// second display. All the work happens in ExtendKit's DeviceController; this
// file is the menu.

private enum Preference {
    static let scaling = "scaling"
    static let bitrate = "bitsPerSecond"
}

private struct Quality {
    let title: String
    let bitsPerSecond: Int

    static let all = [
        Quality(title: "Lighter (8 Mbps)", bitsPerSecond: 8_000_000),
        Quality(title: "Balanced (16 Mbps)", bitsPerSecond: 16_000_000),
        Quality(title: "Sharper (30 Mbps)", bitsPerSecond: 30_000_000),
    ]
}

private enum SettingsPane {
    static let screenRecording = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    static let accessibility = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    static let displays = "x-apple.systempreferences:com.apple.Displays-Settings.extension"

    static func open(_ pane: String) {
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var controller: DeviceController!
    private var state: ControllerState = .waitingForDevice
    private var stats: SessionStats?
    private let statsItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        statsItem.isEnabled = false

        var configuration = SessionConfiguration()
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: Preference.scaling), let scaling = ScalingMode(rawValue: raw) {
            configuration.scaling = scaling
        }
        let savedBitrate = defaults.integer(forKey: Preference.bitrate)
        if Quality.all.contains(where: { $0.bitsPerSecond == savedBitrate }) {
            configuration.bitsPerSecond = savedBitrate
        }

        // First launch: these show the system prompts. Screen Recording takes
        // effect after the app is reopened; the menu says so when it applies.
        if !Permissions.canCaptureScreen { Permissions.requestScreenCapture() }
        if !Permissions.canPostEvents { Permissions.requestPostEvents() }

        let bundledAPK = Self.locateAPK()
        controller = DeviceController(
            configuration: configuration, apkURL: bundledAPK.url, apkVersionCode: bundledAPK.versionCode)
        controller.onStateChange = { [weak self] newState in
            DispatchQueue.main.async {
                self?.state = newState
                if case .streaming = newState {} else { self?.stats = nil }
                self?.refresh()
            }
        }
        // Visible in Console.app (filter on "Mac2Tab") and on stderr when run from a terminal.
        controller.onLog = { line in NSLog("Mac2Tab %@", line) }
        controller.onStats = { [weak self] newStats in
            DispatchQueue.main.async {
                self?.stats = newStats
                self?.refreshStats()
            }
        }
        refresh()
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.stop()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild(menu)
    }

    // MARK: - Presentation

    private func refresh() {
        let streaming: Bool
        if case .streaming = state { streaming = true } else { streaming = false }
        let symbol = streaming ? "rectangle.fill.on.rectangle.fill" : "rectangle.on.rectangle"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Mac2Tab")
        image?.isTemplate = true
        statusItem.button?.image = image
        if image == nil { statusItem.button?.title = "Mac2Tab" }
        statusItem.button?.toolTip = "Mac2Tab: " + describeState().headline
        if let menu = statusItem.menu { rebuild(menu) }
    }

    private func refreshStats() {
        statsItem.title = statsLine() ?? ""
        statsItem.isHidden = statsItem.title.isEmpty
    }

    private func statsLine() -> String? {
        guard case .streaming = state, let stats else { return nil }
        var parts = [
            String(format: "%.0f fps", stats.framesPerSecond),
            String(format: "%.1f Mbps", stats.megabitsPerSecond),
        ]
        if let roundTrip = stats.roundTripMillis { parts.append(String(format: "%.0f ms round trip", roundTrip)) }
        if stats.framesDropped > 0 { parts.append("\(stats.framesDropped) dropped") }
        return parts.joined(separator: "  ·  ")
    }

    private struct StateText {
        var headline: String
        var hint: String? = nil
        var actionTitle: String? = nil
        var action: Selector? = nil
    }

    private func describeState() -> StateText {
        switch state {
        case .adbMissing:
            return StateText(
                headline: "adb is not installed",
                hint: "Run in Terminal: brew install android-platform-tools")
        case .waitingForDevice:
            return StateText(
                headline: "No tablet connected",
                hint: "Plug the tablet in over USB with USB debugging turned on.")
        case .unauthorized:
            return StateText(
                headline: "Tablet needs to trust this Mac",
                hint: "Unlock the tablet and accept \"Allow USB debugging?\".")
        case .deviceNotReady(_, let deviceState):
            return StateText(headline: "Tablet is \(deviceState)", hint: "Unplug it and plug it back in.")
        case .needsScreenRecording:
            return StateText(
                headline: "Screen Recording permission needed",
                hint: "Allow Mac2Tab, then quit and reopen it.",
                actionTitle: "Open Screen Recording Settings…",
                action: #selector(openScreenRecordingSettings))
        case .preparing(_, let step):
            return StateText(headline: step + "…")
        case .connecting:
            return StateText(headline: "Connecting to the tablet…")
        case .waitingForTabletApp:
            return StateText(
                headline: "Tablet connected",
                hint: "Open the Mac2Tab app on the tablet to start.",
                actionTitle: "Open It for Me",
                action: #selector(reconnect))
        case .streaming(_, let summary):
            return StateText(headline: "Extending: " + summary)
        case .paused:
            return StateText(headline: "Paused")
        case .failed(let message):
            return StateText(headline: "Something went wrong", hint: message)
        }
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        let text = describeState()

        menu.addItem(disabled(text.headline))
        if let hint = text.hint {
            for line in Self.wrap(hint, width: 54) { menu.addItem(disabled(line)) }
        }
        statsItem.title = statsLine() ?? ""
        statsItem.isHidden = statsItem.title.isEmpty
        menu.addItem(statsItem)
        if let title = text.actionTitle, let action = text.action {
            menu.addItem(item(title, action))
        }

        var streaming = false
        if case .streaming = state { streaming = true }
        if streaming, !Permissions.canPostEvents {
            menu.addItem(.separator())
            menu.addItem(disabled("Touch control is off"))
            menu.addItem(item("Allow Touch Control in Accessibility…", #selector(openAccessibilitySettings)))
        }

        menu.addItem(.separator())
        let paused = controller.isPaused
        menu.addItem(item(paused ? "Resume" : "Pause", #selector(togglePause)))
        menu.addItem(item("Reconnect", #selector(reconnect)))
        menu.addItem(item("Arrange Displays…", #selector(openDisplaySettings)))

        menu.addItem(.separator())
        let configuration = controller.currentConfiguration
        let resolution = NSMenu()
        for (title, mode) in [
            ("Automatic", ScalingMode.auto),
            ("Sharpest (2 tablet pixels per point)", .retina),
            ("Most Space (1 tablet pixel per point)", .native),
        ] {
            let entry = item(title, #selector(chooseScaling(_:)))
            entry.representedObject = mode.rawValue
            entry.state = configuration.scaling == mode ? .on : .off
            resolution.addItem(entry)
        }
        let resolutionItem = NSMenuItem(title: "Resolution", action: nil, keyEquivalent: "")
        resolutionItem.submenu = resolution
        menu.addItem(resolutionItem)

        let quality = NSMenu()
        for option in Quality.all {
            let entry = item(option.title, #selector(chooseQuality(_:)))
            entry.tag = option.bitsPerSecond
            entry.state = configuration.bitsPerSecond == option.bitsPerSecond ? .on : .off
            quality.addItem(entry)
        }
        let qualityItem = NSMenuItem(title: "Quality", action: nil, keyEquivalent: "")
        qualityItem.submenu = quality
        menu.addItem(qualityItem)

        menu.addItem(.separator())
        menu.addItem(item("Reinstall Tablet App", #selector(reinstall)))
        let login = item("Open at Login", #selector(toggleLoginItem))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Mac2Tab", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.isEnabled = false
        return entry
    }

    /// Menus do not wrap text, so long hints are split into lines.
    private static func wrap(_ text: String, width: Int) -> [String] {
        var lines: [String] = []
        var current = ""
        for word in text.split(separator: " ") {
            if !current.isEmpty, current.count + 1 + word.count > width {
                lines.append(current)
                current = String(word)
            } else {
                current += (current.isEmpty ? "" : " ") + word
            }
        }
        if !current.isEmpty { lines.append(current) }
        return Array(lines.prefix(6))
    }

    // MARK: - Actions

    @objc private func togglePause() {
        controller.setPaused(!controller.isPaused)
    }

    @objc private func reconnect() {
        controller.reconnect()
    }

    @objc private func reinstall() {
        controller.reconnect(reinstall: true)
    }

    @objc private func chooseScaling(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = ScalingMode(rawValue: raw) else { return }
        UserDefaults.standard.set(raw, forKey: Preference.scaling)
        controller.update { $0.scaling = mode }
    }

    @objc private func chooseQuality(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: Preference.bitrate)
        controller.update { $0.bitsPerSecond = sender.tag }
    }

    @objc private func openScreenRecordingSettings() {
        SettingsPane.open(SettingsPane.screenRecording)
    }

    @objc private func openAccessibilitySettings() {
        Permissions.requestPostEvents()
        SettingsPane.open(SettingsPane.accessibility)
    }

    @objc private func openDisplaySettings() {
        SettingsPane.open(SettingsPane.displays)
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change Open at Login"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    // MARK: - Tablet app

    /// The tablet APK ships inside the app bundle. `EXTEND_APK` overrides it for development.
    private static func locateAPK() -> (url: URL?, versionCode: Int?) {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["EXTEND_APK"], FileManager.default.fileExists(atPath: override) {
            return (URL(fileURLWithPath: override), environment["EXTEND_APK_VERSION"].flatMap(Int.init))
        }
        let url = Bundle.main.url(forResource: "extend-tablet", withExtension: "apk")
        let version = Bundle.main.object(forInfoDictionaryKey: "ExtendTabletVersionCode")
        let versionCode = (version as? Int) ?? (version as? String).flatMap(Int.init)
        return (url, versionCode)
    }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
