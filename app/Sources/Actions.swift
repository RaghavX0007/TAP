// Actions: what a knock does, and the Accessibility permission some actions need.
//
// Public interface (agreed with the app shell):
//   ActionRunner.perform(_:)            called on the main thread, returns at once
//   ActionRunner.needsAccessibility(_:)
//   Permissions.accessibilityGranted
//   Permissions.requestAccessibility()
//
// Everything else here is internal: `ActionRunner.run(_:method:waitForSubprocess:)`
// does the work synchronously and returns a report; the action-test tool uses it
// to force a specific method.

import AppKit
import ApplicationServices
import AudioToolbox
import CoreAudio
import CoreGraphics
import Foundation

// MARK: - Methods

/// One way of carrying out an action. `auto` means "the default chain for this action".
enum ActionMethod: String, CaseIterable {
    case auto
    case mediaRemote = "mediaremote"   // private MediaRemote MRMediaRemoteSendCommand
    case mediaKey = "mediakey"         // system-defined media key event (NX_KEYTYPE_PLAY)
    case coreAudio = "coreaudio"       // CoreAudio property on the default output device
    case osascript                     // /usr/bin/osascript "set volume ..." (async subprocess)
    case keyEvent = "keyevent"         // one key down/up pair with modifier flags set
    case keyEventMods = "keymods"      // also posts the modifier keys' own down/up events
    case sacLock = "sac"               // private login.framework SACLockScreenImmediate

    var needsAccessibility: Bool {
        switch self {
        case .mediaKey, .keyEvent, .keyEventMods: return true
        case .auto, .mediaRemote, .coreAudio, .osascript, .sacLock: return false
        }
    }

    var summary: String {
        switch self {
        case .auto: return "default chain"
        case .mediaRemote: return "private MediaRemote command, no permission"
        case .mediaKey: return "media key event, needs Accessibility"
        case .coreAudio: return "CoreAudio on default output device, no permission"
        case .osascript: return "osascript set volume, no permission"
        case .keyEvent: return "keystroke with modifier flags, needs Accessibility"
        case .keyEventMods: return "keystroke plus modifier key events, needs Accessibility"
        case .sacLock: return "private SACLockScreenImmediate, no permission"
        }
    }
}

/// What happened when an action ran.
struct ActionReport {
    struct Attempt {
        var method: ActionMethod
        var ok: Bool
        var detail: String
    }
    var action: KnockAction
    var attempts: [Attempt] = []
    var success: Bool { attempts.contains { $0.ok } }

    mutating func add(_ method: ActionMethod, _ ok: Bool, _ detail: String) {
        attempts.append(Attempt(method: method, ok: ok, detail: detail))
    }

    var oneLine: String {
        let parts = attempts.map { "\($0.method.rawValue): \($0.ok ? "ok" : "failed") (\($0.detail))" }
        return "\(action.rawValue): " + (parts.isEmpty ? "nothing tried" : parts.joined(separator: "; "))
    }
}

// MARK: - ActionRunner

enum ActionRunner {
    /// Play/pause default. `.auto` = media key if Accessibility is granted, else MediaRemote.
    /// Change to `.mediaRemote` or `.mediaKey` after the live test shows which works.
    // Live test 1 Dec 2026: MediaRemote toggles play/pause on macOS 27.2.1 without any permission.
    static let playPauseDefault: ActionMethod = .mediaRemote

    /// Serial queue so actions never block the main thread and run in knock order.
    private static let queue = DispatchQueue(label: "mac-knock.actions", qos: .userInitiated)

    /// Runs the action. Called on the main thread. Must return quickly (no blocking work).
    static func perform(_ action: KnockAction) {
        if action == .none { return }
        queue.async {
            let report = run(action)
            if !report.success { log("action failed: " + report.oneLine) }
        }
    }

    /// Whether this action needs the Accessibility permission to work.
    static func needsAccessibility(_ action: KnockAction) -> Bool {
        switch action {
        case .none, .mute, .volumeUp, .volumeDown, .lockScreen:
            return false
        case .playPause:
            // .auto falls back to MediaRemote without the permission, so only a forced media key needs it.
            return playPauseDefault == .mediaKey
        case .copy, .paste, .screenshot, .screenshotArea, .screenshotWindow, .screenshotToClipboard, .screenshotAreaToClipboard, .screenshotToolbar, .nextDesktop, .previousDesktop:
            return true
        }
    }

    /// Methods that can be forced for an action (besides `.auto`), in default fallback order.
    static func methods(for action: KnockAction) -> [ActionMethod] {
        switch action {
        case .none: return []
        case .playPause: return [.mediaKey, .mediaRemote]
        case .mute, .volumeUp, .volumeDown: return [.coreAudio, .osascript]
        case .copy, .paste, .screenshot, .screenshotArea, .screenshotWindow, .screenshotToClipboard, .screenshotAreaToClipboard, .screenshotToolbar, .nextDesktop, .previousDesktop: return [.keyEvent, .keyEventMods]
        case .lockScreen: return [.sacLock, .keyEvent, .keyEventMods]
        }
    }

    /// The chain `.auto` will try, as text.
    static func defaultChainDescription(_ action: KnockAction) -> String {
        switch action {
        case .none: return "does nothing"
        case .playPause:
            switch playPauseDefault {
            case .mediaRemote: return "mediaremote"
            case .mediaKey: return "mediakey"
            default: return "mediakey if Accessibility granted, else mediaremote"
            }
        case .mute, .volumeUp, .volumeDown: return "coreaudio, then osascript if the device lacks the control"
        case .copy, .paste, .screenshot, .screenshotArea, .screenshotWindow, .screenshotToClipboard, .screenshotAreaToClipboard, .screenshotToolbar, .nextDesktop, .previousDesktop: return "keyevent"
        case .lockScreen: return "sac, then keyevent (Ctrl+Cmd+Q) if the symbol is missing or fails"
        }
    }

    /// Does the work synchronously and reports what was tried.
    /// `waitForSubprocess`: wait for osascript to finish (the CLI uses this); the app doesn't.
    static func run(_ action: KnockAction, method: ActionMethod = .auto, waitForSubprocess: Bool = false) -> ActionReport {
        var r = ActionReport(action: action)
        if method != .auto && !methods(for: action).contains(method) {
            r.add(method, false, "method not available for this action")
            return r
        }
        switch action {
        case .none:
            break
        case .playPause:
            playPause(method, &r)
        case .mute:
            mute(method, wait: waitForSubprocess, &r)
        case .volumeUp:
            stepVolume(up: true, method, wait: waitForSubprocess, &r)
        case .volumeDown:
            stepVolume(up: false, method, wait: waitForSubprocess, &r)
        case .copy:
            keys(KeyCombo(key: Key.c, mods: [.command]), method, &r)
        case .paste:
            keys(KeyCombo(key: Key.v, mods: [.command]), method, &r)
        case .screenshot:
            keys(KeyCombo(key: Key.three, mods: [.command, .shift]), method, &r)
        case .screenshotArea:
            keys(KeyCombo(key: Key.four, mods: [.command, .shift]), method, &r)
        case .screenshotWindow:
            // Cmd+Shift+4 starts area selection; Space switches it to window selection.
            keys(KeyCombo(key: Key.four, mods: [.command, .shift]), method, &r)
            if r.success {
                usleep(300_000)  // let the screenshot crosshair appear first (runs off the main thread)
                keys(KeyCombo(key: Key.space, mods: []), method, &r)
            }
        case .screenshotToClipboard:
            keys(KeyCombo(key: Key.three, mods: [.control, .command, .shift]), method, &r)
        case .screenshotAreaToClipboard:
            keys(KeyCombo(key: Key.four, mods: [.control, .command, .shift]), method, &r)
        case .screenshotToolbar:
            keys(KeyCombo(key: Key.five, mods: [.command, .shift]), method, &r)
        case .nextDesktop:
            keys(KeyCombo(key: Key.rightArrow, mods: [.control], arrow: true), method, &r)
        case .previousDesktop:
            keys(KeyCombo(key: Key.leftArrow, mods: [.control], arrow: true), method, &r)
        case .lockScreen:
            lockScreen(method, &r)
        }
        return r
    }

    // MARK: Play / pause

    private static func playPause(_ method: ActionMethod, _ r: inout ActionReport) {
        var m = method
        if m == .auto { m = playPauseDefault }
        if m == .auto {
            if Permissions.accessibilityGranted {
                m = .mediaKey
            } else {
                log("playPause: Accessibility not granted, using MediaRemote instead of the media key")
                m = .mediaRemote
            }
        }
        switch m {
        case .mediaRemote:
            let (ok, detail) = MediaRemote.sendTogglePlayPause()
            r.add(.mediaRemote, ok, detail)
        case .mediaKey:
            guard requireAccessibility(.mediaKey, &r) else { return }
            let ok = postMediaKey(MediaKey.play)
            r.add(.mediaKey, ok, ok ? "posted NX_KEYTYPE_PLAY down/up" : "could not create the media key event")
            if !ok && method == .auto {
                let (ok2, detail) = MediaRemote.sendTogglePlayPause()
                r.add(.mediaRemote, ok2, detail)
            }
        default:
            r.add(m, false, "not a play/pause method")
        }
    }

    /// NX_KEYTYPE_* values from IOKit/hidsystem/ev_keymap.h.
    private enum MediaKey {
        static let play: Int = 16
    }

    private static func postMediaKey(_ key: Int) -> Bool {
        // NSEvent is AppKit; build it on the main thread to be safe.
        let make: () -> (CGEvent?, CGEvent?) = {
            (mediaKeyEvent(key, down: true)?.cgEvent, mediaKeyEvent(key, down: false)?.cgEvent)
        }
        let (down, up) = Thread.isMainThread ? make() : DispatchQueue.main.sync(execute: make)
        guard let d = down, let u = up else { return false }
        d.post(tap: .cghidEventTap)
        u.post(tap: .cghidEventTap)
        return true
    }

    private static func mediaKeyEvent(_ key: Int, down: Bool) -> NSEvent? {
        let state = down ? 0xA : 0xB
        return NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            subtype: 8,  // NX_SUBTYPE_AUX_CONTROL_BUTTONS
            data1: (key << 16) | (state << 8),
            data2: -1)
    }

    // MARK: Mute / volume

    private static func mute(_ method: ActionMethod, wait: Bool, _ r: inout ActionReport) {
        if method == .auto || method == .coreAudio {
            let (ok, detail) = Audio.toggleMute()
            r.add(.coreAudio, ok, detail)
            if ok || method == .coreAudio { return }
        }
        let script = ["set volume output muted not (output muted of (get volume settings))"]
        let (ok, detail) = runOsascript(script, label: "mute", wait: wait)
        r.add(.osascript, ok, detail)
    }

    private static func stepVolume(up: Bool, _ method: ActionMethod, wait: Bool, _ r: inout ActionReport) {
        if method == .auto || method == .coreAudio {
            let (ok, detail) = Audio.stepVolume(up: up)
            r.add(.coreAudio, ok, detail)
            if ok || method == .coreAudio { return }
        }
        // AppleScript volume is 0...100; 6 is about one 1/16 step.
        let script = up
            ? ["set volume output muted false",
               "set volume output volume ((output volume of (get volume settings)) + 6)"]
            : ["set volume output volume ((output volume of (get volume settings)) - 6)"]
        let (ok, detail) = runOsascript(script, label: up ? "volumeUp" : "volumeDown", wait: wait)
        r.add(.osascript, ok, detail)
    }

    /// Starts osascript. Without `wait` it returns at once and logs a failure later.
    private static func runOsascript(_ lines: [String], label: String, wait: Bool) -> (Bool, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = lines.flatMap { ["-e", $0] }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        p.standardError = errPipe
        if !wait {
            p.terminationHandler = { proc in
                if proc.terminationStatus != 0 {
                    let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    log("\(label): osascript exited \(proc.terminationStatus): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
                }
            }
        }
        do {
            try p.run()
        } catch {
            return (false, "could not start osascript: \(error.localizedDescription)")
        }
        guard wait else { return (true, "osascript started (result logged only on failure)") }
        p.waitUntilExit()
        if p.terminationStatus == 0 { return (true, "osascript exited 0") }
        let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (false, "osascript exited \(p.terminationStatus): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    // MARK: Keystrokes

    private static func keys(_ combo: KeyCombo, _ method: ActionMethod, _ r: inout ActionReport) {
        let m: ActionMethod = method == .auto ? .keyEvent : method
        guard requireAccessibility(m, &r) else { return }
        let ok = postKeyCombo(combo, withModifierEvents: m == .keyEventMods)
        r.add(m, ok, ok ? "posted \(combo.text)" : "could not create keyboard events for \(combo.text)")
    }

    private static func lockScreen(_ method: ActionMethod, _ r: inout ActionReport) {
        if method == .auto || method == .sacLock {
            let (ok, detail) = LoginFramework.lockScreenImmediate()
            r.add(.sacLock, ok, detail)
            if ok || method == .sacLock { return }
        }
        let combo = KeyCombo(key: Key.q, mods: [.control, .command])
        keys(combo, method == .auto ? .keyEvent : method, &r)
    }

    private static func requireAccessibility(_ method: ActionMethod, _ r: inout ActionReport) -> Bool {
        if Permissions.accessibilityGranted { return true }
        r.add(method, false, "Accessibility not granted, nothing posted")
        return false
    }

    /// Virtual key codes (Carbon kVK_*).
    enum Key {
        static let c: CGKeyCode = 8
        static let v: CGKeyCode = 9
        static let q: CGKeyCode = 12
        static let three: CGKeyCode = 20
        static let four: CGKeyCode = 21
        static let five: CGKeyCode = 23
        static let space: CGKeyCode = 49
        static let leftArrow: CGKeyCode = 123
        static let rightArrow: CGKeyCode = 124
    }

    enum Modifier {
        case command, shift, control, option

        var keyCode: CGKeyCode {
            switch self {
            case .command: return 55
            case .shift: return 56
            case .option: return 58
            case .control: return 59
            }
        }

        /// Device-independent flag plus the left-hand device bit (NX_DEVICEL*KEYMASK),
        /// which matches what a real keyboard sends.
        var flags: CGEventFlags {
            switch self {
            case .command: return CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x08)
            case .shift: return CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x02)
            case .option: return CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x20)
            case .control: return CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x01)
            }
        }

        var symbol: String {
            switch self {
            case .command: return "Cmd"
            case .shift: return "Shift"
            case .option: return "Opt"
            case .control: return "Ctrl"
            }
        }
    }

    struct KeyCombo {
        var key: CGKeyCode
        var mods: [Modifier]
        /// Arrow keys carry Fn and NumericPad flags on real keyboards; Mission Control needs them.
        var arrow: Bool = false

        var flags: CGEventFlags {
            var f = CGEventFlags()
            for m in mods { f.formUnion(m.flags) }
            if arrow { f.formUnion([.maskSecondaryFn, .maskNumericPad]) }
            return f
        }

        var text: String {
            let name: String
            switch key {
            case Key.c: name = "C"
            case Key.v: name = "V"
            case Key.q: name = "Q"
            case Key.three: name = "3"
            case Key.leftArrow: name = "Left"
            case Key.rightArrow: name = "Right"
            default: name = "key \(key)"
            }
            return (mods.map { $0.symbol } + [name]).joined(separator: "+")
        }
    }

    private static func postKeyCombo(_ combo: KeyCombo, withModifierEvents: Bool) -> Bool {
        let src = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: combo.key, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: combo.key, keyDown: false)
        else { return false }
        down.flags = combo.flags
        up.flags = combo.flags

        var modDowns: [CGEvent] = []
        var modUps: [CGEvent] = []
        if withModifierEvents {
            var held = CGEventFlags()
            for m in combo.mods {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: m.keyCode, keyDown: true) else { return false }
                held.formUnion(m.flags)
                e.type = .flagsChanged
                e.flags = held
                modDowns.append(e)
            }
            for m in combo.mods.reversed() {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: m.keyCode, keyDown: false) else { return false }
                held.subtract(m.flags)
                e.type = .flagsChanged
                e.flags = held
                modUps.append(e)
            }
        }
        for e in modDowns { e.post(tap: .cghidEventTap) }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        for e in modUps { e.post(tap: .cghidEventTap) }
        return true
    }
}

// MARK: - Private frameworks

extension ActionRunner {
    /// Loads a symbol from a system framework without linking it. Never crashes if it's missing.
    enum PrivateSymbol {
        static func load(_ path: String, _ name: String) -> UnsafeMutableRawPointer? {
            guard let handle = dlopen(path, RTLD_LAZY) else { return nil }
            return dlsym(handle, name)
        }
    }

    enum MediaRemote {
        static let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        static let symbolName = "MRMediaRemoteSendCommand"
        /// kMRTogglePlayPause
        static let togglePlayPause: UInt32 = 2

        private typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> UInt8

        private static let sendCommand: SendCommand? = {
            guard let sym = PrivateSymbol.load(path, symbolName) else { return nil }
            return unsafeBitCast(sym, to: SendCommand.self)
        }()

        static var available: Bool { sendCommand != nil }

        static func sendTogglePlayPause() -> (Bool, String) {
            guard let send = sendCommand else { return (false, "\(symbolName) not found") }
            let result = send(togglePlayPause, nil)
            // The return value only says the command was handed over, not that anything played.
            return result != 0
                ? (true, "\(symbolName)(2) returned true (may still do nothing on macOS 15.4+)")
                : (false, "\(symbolName)(2) returned false")
        }
    }

    enum LoginFramework {
        static let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        static let symbolName = "SACLockScreenImmediate"

        private typealias LockFn = @convention(c) () -> Int32

        private static let lockFn: LockFn? = {
            guard let sym = PrivateSymbol.load(path, symbolName) else { return nil }
            return unsafeBitCast(sym, to: LockFn.self)
        }()

        static var available: Bool { lockFn != nil }

        static func lockScreenImmediate() -> (Bool, String) {
            guard let lock = lockFn else { return (false, "\(symbolName) not found") }
            let rc = lock()
            return rc == 0 ? (true, "\(symbolName) returned 0") : (false, "\(symbolName) returned \(rc)")
        }
    }

    // MARK: - CoreAudio

    enum Audio {
        static let volumeStep: Float32 = 1.0 / 16.0

        static func addr(_ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        }

        static let muteAddr = addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        static let volumeAddr = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)

        static func defaultOutputDevice() -> AudioDeviceID? {
            var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
            var dev = AudioDeviceID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &dev)
            guard st == noErr, dev != kAudioObjectUnknown else { return nil }
            return dev
        }

        static func name(_ dev: AudioDeviceID) -> String? {
            var a = addr(kAudioObjectPropertyName)
            var name: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let st = withUnsafeMutablePointer(to: &name) {
                AudioObjectGetPropertyData(dev, &a, 0, nil, &size, $0)
            }
            guard st == noErr, let n = name else { return nil }
            return n.takeRetainedValue() as String
        }

        static func has(_ dev: AudioDeviceID, _ address: AudioObjectPropertyAddress) -> Bool {
            var a = address
            return AudioObjectHasProperty(dev, &a)
        }

        static func settable(_ dev: AudioDeviceID, _ address: AudioObjectPropertyAddress) -> Bool {
            var a = address
            var s = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(dev, &a, &s) == noErr && s.boolValue
        }

        static func get<T>(_ dev: AudioDeviceID, _ address: AudioObjectPropertyAddress, _ initial: T) -> T? {
            var a = address
            var v = initial
            var size = UInt32(MemoryLayout<T>.size)
            let st = withUnsafeMutablePointer(to: &v) {
                AudioObjectGetPropertyData(dev, &a, 0, nil, &size, $0)
            }
            return st == noErr ? v : nil
        }

        static func set<T>(_ dev: AudioDeviceID, _ address: AudioObjectPropertyAddress, _ value: T) -> OSStatus {
            var a = address
            var v = value
            return withUnsafePointer(to: &v) {
                AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0)
            }
        }

        static func toggleMute() -> (Bool, String) {
            guard let dev = defaultOutputDevice() else { return (false, "no default output device") }
            guard has(dev, muteAddr), settable(dev, muteAddr) else { return (false, "device has no settable mute") }
            guard let cur: UInt32 = get(dev, muteAddr, UInt32(0)) else { return (false, "could not read mute") }
            let new: UInt32 = cur == 0 ? 1 : 0
            let st = set(dev, muteAddr, new)
            return st == noErr
                ? (true, new == 1 ? "muted" : "unmuted")
                : (false, "setting mute failed, OSStatus \(st)")
        }

        static func stepVolume(up: Bool) -> (Bool, String) {
            guard let dev = defaultOutputDevice() else { return (false, "no default output device") }
            guard has(dev, volumeAddr), settable(dev, volumeAddr) else { return (false, "device has no settable volume") }
            guard let cur: Float32 = get(dev, volumeAddr, Float32(0)) else { return (false, "could not read volume") }
            // Snap to the next 1/16 mark in the chosen direction, like the volume keys.
            let steps = cur * 16
            let target = up ? (steps + 0.001).rounded(.down) + 1 : (steps - 0.001).rounded(.up) - 1
            let new = min(max(target / 16, 0), 1)
            var note = ""
            if up, has(dev, muteAddr), settable(dev, muteAddr), let m: UInt32 = get(dev, muteAddr, UInt32(0)), m != 0 {
                let st = set(dev, muteAddr, UInt32(0))
                note = st == noErr ? ", unmuted" : ", unmute failed (OSStatus \(st))"
            }
            let st = set(dev, volumeAddr, Float32(new))
            guard st == noErr else { return (false, "setting volume failed, OSStatus \(st)") }
            return (true, String(format: "volume %.3f -> %.3f", cur, new) + note)
        }
    }

    /// One line to stderr.
    static func log(_ message: String) {
        FileHandle.standardError.write(Data(("mac-knock actions: " + message + "\n").utf8))
    }
}

// MARK: - Permissions

enum Permissions {
    /// Whether this process has the Accessibility permission.
    static var accessibilityGranted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt and opens System Settings at Privacy & Security > Accessibility.
    static func requestAccessibility() {
        // "AXTrustedCheckOptionPrompt" is the value of kAXTrustedCheckOptionPrompt.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        let link = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        if let url = URL(string: link) {
            let open = { _ = NSWorkspace.shared.open(url) }
            if Thread.isMainThread { open() } else { DispatchQueue.main.async(execute: open) }
        }
    }
}
