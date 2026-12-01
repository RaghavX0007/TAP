// The menu-bar app: status icon, menu, settings, and what happens on each knock.
// Everything here runs on the main thread.

import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let debug: Bool
    private let recorder: SampleRecorder?
    private let store = SettingsStore()
    private var settings: AppSettings
    private var engine: KnockEngine!

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lastLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var gestureMenus: [KnockGesture: NSMenu] = [:]
    private var sensitivityMenus: [KnockPlace: NSMenu] = [:]
    private var pauseItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var accessibilityItem: NSMenuItem!

    private var sensorProblem: String?
    private var skippedAction: KnockAction?
    private var retryTimer: Timer?
    private var flashRestore: DispatchWorkItem?
    private let idleIcon = StatusIcon.image(flash: false)
    private let flashIcon = StatusIcon.image(flash: true)

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init(debug: Bool, recorder: SampleRecorder? = nil) {
        self.debug = debug
        self.recorder = recorder
        settings = store.load()
        super.init()
    }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        engine = KnockEngine(
            sensitivity: settings.sensitivities,
            debugLog: debug ? { AppLog.write("detector: " + $0) } : nil
        )
        engine.recorder = recorder
        engine.onGesture = { [weak self] gesture in self?.handle(gesture) }
        engine.onProblemChange = { [weak self] problem in
            guard let self else { return }
            AppLog.write(problem.map { "sensor: unavailable: \($0)" } ?? "sensor: data flowing again")
            sensorProblem = problem
            refresh()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = idleIcon
        statusItem.button?.toolTip = "mac-knock"
        buildMenu()
        statusItem.menu = menu

        AppLog.write("mac-knock started; settings \(store.url.path)"
            + (FileManager.default.fileExists(atPath: store.url.path) ? "" : " (not saved yet, using defaults)"))
        if settings.enabled { startSensor() }
        refreshLoginItem()
        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        retryTimer?.invalidate()
        engine?.stop()
        if let recorder {
            let rows = recorder.close()
            AppLog.write("record: saved \(rows) samples to \(recorder.url.path)")
        }
    }

    // MARK: - Sensor

    private func startSensor() {
        retryTimer?.invalidate()
        retryTimer = nil
        do {
            try engine.start()
            sensorProblem = nil
            AppLog.write("sensor: started")
        } catch {
            sensorProblem = "\(error)"
            AppLog.write("sensor: couldn't start (\(error)); trying again in 10 s")
            retryTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.settings.enabled, !self.engine.isRunning else { return }
                    self.startSensor()
                    self.refresh()
                }
            }
        }
    }

    private func stopSensor() {
        retryTimer?.invalidate()
        retryTimer = nil
        engine.stop()
        sensorProblem = nil
        AppLog.write("sensor: stopped")
    }

    // MARK: - Knocks

    private func handle(_ gesture: KnockGesture) {
        let action = settings.action(for: gesture)
        let outcome: String
        var skipped = true
        if !settings.enabled {
            outcome = "skipped (paused)"
        } else if action == .none {
            outcome = "skipped (no action chosen)"
        } else if ActionRunner.needsAccessibility(action) && !Permissions.accessibilityGranted {
            outcome = "skipped (needs Accessibility permission)"
            skippedAction = action
        } else {
            ActionRunner.perform(action)
            outcome = "performed"
            skipped = false
        }
        AppLog.write("knock: \(gesture.title) -> \(action.title): \(outcome)")

        let note = skipped && action != .none ? " (skipped)" : ""
        lastLine.title = "Last: \(gesture.title) → \(action.title)\(note) at \(Self.clock.string(from: Date()))"
        lastLine.isHidden = false
        flash()
        refresh()
    }

    private func flash() {
        statusItem.button?.image = flashIcon
        flashRestore?.cancel()
        let restore = DispatchWorkItem { [weak self] in
            guard let self else { return }
            statusItem.button?.image = idleIcon
        }
        flashRestore = restore
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: restore)
    }

    // MARK: - Menu

    private func buildMenu() {
        menu.autoenablesItems = false
        menu.delegate = self

        statusLine.isEnabled = false
        lastLine.isEnabled = false
        lastLine.isHidden = true
        menu.addItem(statusLine)
        menu.addItem(lastLine)
        menu.addItem(.separator())

        // One section per place, each with a submenu per pattern. An action item's tag is
        // its gesture's index in KnockGesture.all.
        for place in KnockPlace.allCases {
            menu.addItem(.sectionHeader(title: place.title))
            for pattern in KnockPattern.allCases {
                let gesture = KnockGesture(pattern: pattern, place: place)
                guard let index = KnockGesture.all.firstIndex(of: gesture) else { continue }
                let sub = NSMenu()
                sub.autoenablesItems = false
                // Screenshot variants sit in their own "Screenshot ▸" submenu, placed where the first one falls.
                var shots: NSMenu?
                for action in KnockAction.allCases {
                    let item = NSMenuItem(title: action.isScreenshot ? action.screenshotMenuTitle : action.title,
                                          action: #selector(chooseAction(_:)), keyEquivalent: "")
                    item.target = self
                    item.tag = index
                    item.representedObject = action.rawValue
                    if action.isScreenshot {
                        if shots == nil {
                            let m = NSMenu()
                            m.autoenablesItems = false
                            let parentItem = NSMenuItem(title: "Screenshot", action: nil, keyEquivalent: "")
                            parentItem.submenu = m
                            sub.addItem(parentItem)
                            shots = m
                        }
                        shots?.addItem(item)
                    } else {
                        sub.addItem(item)
                    }
                    if action == .none { sub.addItem(.separator()) }
                }
                let parent = NSMenuItem(title: pattern.title, action: nil, keyEquivalent: "")
                parent.submenu = sub
                gestureMenus[gesture] = sub
                menu.addItem(parent)
            }

            // This place's sensitivity. A level item's tag is its place's index in KnockPlace.allCases.
            guard let placeIndex = KnockPlace.allCases.firstIndex(of: place) else { continue }
            let levels = NSMenu()
            levels.autoenablesItems = false
            for level in Sensitivity.allCases {
                let item = NSMenuItem(title: level.title, action: #selector(chooseSensitivity(_:)), keyEquivalent: "")
                item.target = self
                item.tag = placeIndex
                item.representedObject = level.rawValue
                levels.addItem(item)
            }
            let levelsParent = NSMenuItem(title: "Sensitivity", action: nil, keyEquivalent: "")
            levelsParent.submenu = levels
            sensitivityMenus[place] = levels
            menu.addItem(levelsParent)

            if place == .lid {
                menu.addItem(hintItem("Knock near the top of the lid"))
            }
        }
        menu.addItem(.separator())

        pauseItem = NSMenuItem(title: "Pause knock detection", action: #selector(togglePause(_:)), keyEquivalent: "")
        pauseItem.target = self
        menu.addItem(pauseItem)

        loginItem = NSMenuItem(title: "Start at login", action: #selector(toggleStartAtLogin(_:)), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)

        accessibilityItem = NSMenuItem(title: "Allow keyboard actions…", action: #selector(allowKeyboardActions(_:)), keyEquivalent: "")
        accessibilityItem.target = self
        menu.addItem(accessibilityItem)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit mac-knock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.keyEquivalentModifierMask = .command
        quit.target = NSApp
        menu.addItem(quit)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        refreshLoginItem()
        refresh()
    }

    /// Brings every menu item and the icon in line with the current state. Cheap; call freely.
    private func refresh() {
        let accessibilityGranted = Permissions.accessibilityGranted
        let needsAccessibility = KnockGesture.all.contains {
            ActionRunner.needsAccessibility(settings.action(for: $0))
        }
        if accessibilityGranted || !needsAccessibility { skippedAction = nil }

        if !settings.enabled {
            statusLine.title = "Paused"
        } else if let problem = sensorProblem {
            statusLine.title = "Motion sensor unavailable: \(problem)"
        } else if let skipped = skippedAction {
            statusLine.title = "Listening for knocks (\(skipped.title) skipped: needs permission)"
        } else {
            statusLine.title = "Listening for knocks"
        }

        for (gesture, sub) in gestureMenus {
            let current = settings.action(for: gesture).rawValue
            for item in sub.items where !item.isSeparatorItem {
                if let nested = item.submenu {
                    // "Screenshot ▸": tick the chosen variant, and the parent when one of them is chosen.
                    var any = false
                    for child in nested.items where !child.isSeparatorItem {
                        let on = (child.representedObject as? String) == current
                        child.state = on ? .on : .off
                        any = any || on
                    }
                    item.state = any ? .on : .off
                } else {
                    item.state = (item.representedObject as? String) == current ? .on : .off
                }
            }
        }
        for (place, levels) in sensitivityMenus {
            let current = settings.sensitivity(for: place).rawValue
            for item in levels.items {
                item.state = (item.representedObject as? String) == current ? .on : .off
            }
        }
        pauseItem.state = settings.enabled ? .off : .on
        accessibilityItem.isHidden = !(needsAccessibility && !accessibilityGranted)

        statusItem.button?.appearsDisabled = !settings.enabled || sensorProblem != nil
    }

    /// Asks the system for the login-item state (an IPC call), so only on menu open and after a change.
    private func refreshLoginItem() {
        switch SMAppService.mainApp.status {
        case .enabled:
            loginItem.state = .on
            loginItem.title = "Start at login"
        case .requiresApproval:
            loginItem.state = .mixed
            loginItem.title = "Start at login (approve in System Settings)"
        default:
            loginItem.state = .off
            loginItem.title = "Start at login"
        }
    }

    // MARK: - Menu actions

    @objc private func chooseAction(_ sender: NSMenuItem) {
        guard KnockGesture.all.indices.contains(sender.tag),
              let raw = sender.representedObject as? String,
              let action = KnockAction(rawValue: raw) else { return }
        let gesture = KnockGesture.all[sender.tag]
        settings.setAction(action, for: gesture)
        store.save(settings)
        AppLog.write("settings: \(gesture.title) -> \(action.title)")
        refresh()
    }

    /// A small, greyed-out explanatory line.
    private func hintItem(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        return item
    }

    @objc private func chooseSensitivity(_ sender: NSMenuItem) {
        guard KnockPlace.allCases.indices.contains(sender.tag),
              let raw = sender.representedObject as? String,
              let level = Sensitivity(rawValue: raw) else { return }
        let place = KnockPlace.allCases[sender.tag]
        settings.setSensitivity(level, for: place)
        engine.setSensitivity(level, for: place)
        store.save(settings)
        AppLog.write("settings: sensitivity \(place.title.lowercased()): \(level.title)")
        refresh()
    }

    @objc private func togglePause(_ sender: NSMenuItem) {
        settings.enabled.toggle()
        store.save(settings)
        if settings.enabled { startSensor() } else { stopSensor() }
        refresh()
    }

    @objc private func toggleStartAtLogin(_ sender: NSMenuItem) {
        let service = SMAppService.mainApp
        let turnOn = service.status != .enabled && service.status != .requiresApproval
        do {
            if turnOn { try service.register() } else { try service.unregister() }
            settings.startAtLogin = turnOn
            store.save(settings)
            AppLog.write("start at login: \(turnOn ? "on" : "off")")
            if turnOn && service.status == .requiresApproval {
                showAlert(
                    title: "Approve mac-knock in System Settings",
                    message: "macOS wants you to allow mac-knock to start at login. In System Settings, go to General > Login Items & Extensions and switch mac-knock on.",
                    offerLoginItemsSettings: true
                )
            }
        } catch {
            AppLog.write("start at login: couldn't turn \(turnOn ? "on" : "off"): \(error)")
            showAlert(
                title: "Couldn't turn \(turnOn ? "on" : "off") Start at login",
                message: error.localizedDescription,
                offerLoginItemsSettings: false
            )
        }
        refreshLoginItem()
    }

    @objc private func allowKeyboardActions(_ sender: NSMenuItem) {
        Permissions.requestAccessibility()
    }

    private func showAlert(title: String, message: String, offerLoginItemsSettings: Bool) {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if offerLoginItemsSettings { alert.addButton(withTitle: "Open System Settings") }
        if alert.runModal() == .alertSecondButtonReturn {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

/// The menu-bar icon: an abstract SF Symbol (a dot inside a dotted ring, like a ripple),
/// drawn as a template so it follows the menu bar's colour. The filled variant is the knock flash.
enum StatusIcon {
    static func image(flash: Bool) -> NSImage {
        let name = flash ? "circle.dotted.circle.fill" : "circle.dotted.circle"
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: "mac-knock")?
            .withSymbolConfiguration(config) {
            symbol.isTemplate = true
            return symbol
        }
        // Fallback if the symbol is ever missing: a ring, filled for the flash.
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2))
            ring.lineWidth = 1.5
            NSColor.black.set()
            if flash { ring.fill() } else { ring.stroke() }
            return true
        }
        image.isTemplate = true
        return image
    }
}
