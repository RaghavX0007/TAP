// action-test: try mac-knock's actions one at a time.
//
// Build:
//   swiftc -O -swift-version 5 app/Sources/Core.swift app/Sources/Actions.swift \
//     app/Tools/action-test/main.swift -o build/action-test
//
// --list and --probe only read; they change nothing. Running an action does the real thing.

import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import Foundation

let help = """
action-test: try mac-knock's actions one at a time.

Usage:
  action-test --list                  every action, whether it needs Accessibility, methods it tries
  action-test --probe                 read-only checks (audio device, private symbols, permission,
                                      system shortcuts, desktops). Changes nothing.
  action-test <action> [--method <name>] [--delay <seconds>]
                                      runs one action for real and reports what was tried

Actions: \(KnockAction.allCases.map { $0.rawValue }.joined(separator: ", "))
Methods: \(ActionMethod.allCases.map { $0.rawValue }.joined(separator: ", ")) (see --list for which fit)
--delay waits before acting, so you can switch to another app first (useful for copy/paste).

Permission note: when this runs from a terminal, macOS applies the Accessibility permission
to the terminal app (Terminal, iTerm, VS Code...), not to this tool. "Trusted" below means the
terminal is trusted. Keystroke and media-key methods need it; the others don't.
"""

func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? s + " " : s + String(repeating: " ", count: n - s.count)
}

func yesNo(_ b: Bool) -> String { b ? "yes" : "no" }

// MARK: --list

func list() {
    print(pad("action", 17) + pad("needs AX", 10) + "default chain  |  forceable with --method")
    for a in KnockAction.allCases {
        let methods = ActionRunner.methods(for: a)
        let forceable = methods.isEmpty ? "-" : methods.map { $0.rawValue }.joined(separator: ", ")
        print(pad(a.rawValue, 17) + pad(yesNo(ActionRunner.needsAccessibility(a)), 10)
              + ActionRunner.defaultChainDescription(a) + "  |  " + forceable)
    }
    print("")
    print("Methods:")
    for m in ActionMethod.allCases where m != .auto {
        print("  " + pad(m.rawValue, 12) + m.summary)
    }
}

// MARK: --probe

func probeAudio() {
    print("Default output device")
    guard let dev = ActionRunner.Audio.defaultOutputDevice() else {
        print("  none found")
        return
    }
    let A = ActionRunner.Audio.self
    print("  name: \(A.name(dev) ?? "(unknown)")  (id \(dev))")

    let hasMute = A.has(dev, A.muteAddr)
    var muteLine = "  mute (output, main element): present \(yesNo(hasMute)), settable \(yesNo(hasMute && A.settable(dev, A.muteAddr)))"
    if hasMute, let m: UInt32 = A.get(dev, A.muteAddr, UInt32(0)) { muteLine += ", currently \(m != 0 ? "muted" : "not muted")" }
    print(muteLine)

    let hasVol = A.has(dev, A.volumeAddr)
    var volLine = "  volume (virtual main): present \(yesNo(hasVol)), settable \(yesNo(hasVol && A.settable(dev, A.volumeAddr)))"
    if hasVol, let v: Float32 = A.get(dev, A.volumeAddr, Float32(0)) {
        volLine += String(format: ", currently %.3f (%.1f of 16 steps)", v, v * 16)
    }
    print(volLine)
    print("  => mute via \(hasMute && A.settable(dev, A.muteAddr) ? "coreaudio" : "osascript fallback"), "
          + "volume via \(hasVol && A.settable(dev, A.volumeAddr) ? "coreaudio" : "osascript fallback")")
}

func probeSymbols() {
    print("Private symbols (dlopen + dlsym only, nothing called)")
    let mr = ActionRunner.PrivateSymbol.load(ActionRunner.MediaRemote.path, ActionRunner.MediaRemote.symbolName) != nil
    let sac = ActionRunner.PrivateSymbol.load(ActionRunner.LoginFramework.path, ActionRunner.LoginFramework.symbolName) != nil
    print("  \(ActionRunner.MediaRemote.symbolName): \(mr ? "resolves" : "NOT FOUND")")
    print("  \(ActionRunner.LoginFramework.symbolName): \(sac ? "resolves" : "NOT FOUND")")
}

func probePermissions() {
    print("Permissions (no prompt shown)")
    print("  Accessibility trusted (AXIsProcessTrusted): \(yesNo(Permissions.accessibilityGranted))")
    print("  may post events (CGPreflightPostEventAccess): \(yesNo(CGPreflightPostEventAccess()))")
    print("  note: from a terminal these reflect the terminal app's permission, not this tool's")
}

func probeShortcuts() {
    print("System shortcuts the keystroke actions rely on (com.apple.symbolichotkeys)")
    let all = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString) as? [String: Any]
    let wanted: [(String, String)] = [
        ("28", "Cmd+Shift+3, save picture of screen (screenshot)"),
        ("79", "Ctrl+Left, move left a space (previousDesktop)"),
        ("81", "Ctrl+Right, move right a space (nextDesktop)"),
    ]
    for (id, label) in wanted {
        var state = "not listed (macOS default: enabled)"
        if let entry = all?[id] as? [String: Any] {
            let enabled = (entry["enabled"] as? NSNumber)?.boolValue
            state = enabled == false ? "DISABLED" : "enabled"
            if let value = entry["value"] as? [String: Any], let params = value["parameters"] as? [NSNumber] {
                state += ", keys \(params.map { $0.intValue })"
            } else {
                state += ", default keys"
            }
        }
        print("  \(pad(id, 3))\(label): \(state)")
    }
    print("  Ctrl+Cmd+Q (lock screen fallback) is an Apple menu shortcut, not listed here")
}

func probeSpaces() {
    print("Spaces (com.apple.spaces, as last saved by the Dock)")
    guard let config = CFPreferencesCopyAppValue("SpacesDisplayConfiguration" as CFString, "com.apple.spaces" as CFString) as? [String: Any],
          let mgmt = config["Management Data"] as? [String: Any],
          let monitors = mgmt["Monitors"] as? [[String: Any]]
    else {
        print("  could not read")
        return
    }
    for mon in monitors {
        let spaces = mon["Spaces"] as? [[String: Any]] ?? []
        let types = spaces.map { ($0["type"] as? NSNumber)?.intValue ?? -1 }
        let desktops = types.filter { $0 == 0 }.count
        let fullScreen = types.filter { $0 == 4 }.count
        let name = mon["Display Identifier"] as? String ?? "?"
        print("  display \(name): \(desktops) desktop(s), \(fullScreen) full-screen space(s)")
    }
    print("  next/previous desktop needs at least 2 spaces to visibly switch")
}

func probeScreenshot() {
    let loc = CFPreferencesCopyAppValue("location" as CFString, "com.apple.screencapture" as CFString) as? String
    print("Screenshot save folder (com.apple.screencapture location): \(loc ?? "not set (Desktop)")")
}

func probe() {
    probeAudio()
    print("")
    probeSymbols()
    print("")
    probePermissions()
    print("")
    probeShortcuts()
    print("")
    probeSpaces()
    print("")
    probeScreenshot()
    print("")
    print("Play/pause default: \(ActionRunner.playPauseDefault.rawValue) (\(ActionRunner.defaultChainDescription(.playPause)))")
}

// MARK: run one action

func runAction(_ args: [String]) -> Int32 {
    guard let action = KnockAction(rawValue: args[0]) else {
        FileHandle.standardError.write(Data("Unknown action '\(args[0])'. Try --help.\n".utf8))
        return 2
    }
    var method = ActionMethod.auto
    var delay = 0.0
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--method" where i + 1 < args.count:
            guard let m = ActionMethod(rawValue: args[i + 1]) else {
                FileHandle.standardError.write(Data("Unknown method '\(args[i + 1])'. Try --list.\n".utf8))
                return 2
            }
            method = m
            i += 2
        case "--delay" where i + 1 < args.count:
            guard let d = Double(args[i + 1]), d >= 0 else {
                FileHandle.standardError.write(Data("--delay needs a number of seconds.\n".utf8))
                return 2
            }
            delay = d
            i += 2
        default:
            FileHandle.standardError.write(Data("Unexpected argument '\(args[i])'. Try --help.\n".utf8))
            return 2
        }
    }
    if method != .auto && !ActionRunner.methods(for: action).contains(method) {
        let ok = ActionRunner.methods(for: action).map { $0.rawValue }.joined(separator: ", ")
        FileHandle.standardError.write(Data("Method '\(method.rawValue)' doesn't fit \(action.rawValue). Options: \(ok.isEmpty ? "none" : ok).\n".utf8))
        return 2
    }

    print("Action: \(action.rawValue) (\(action.title)), method: \(method.rawValue)")
    print("Accessibility trusted (terminal app if run from a terminal): \(yesNo(Permissions.accessibilityGranted))")
    if delay > 0 {
        print("Waiting \(delay) s...")
        Thread.sleep(forTimeInterval: delay)
    }
    let report = ActionRunner.run(action, method: method, waitForSubprocess: true)
    if report.attempts.isEmpty { print("  nothing to do") }
    for a in report.attempts {
        print("  \(a.method.rawValue): \(a.ok ? "reported success" : "failed") - \(a.detail)")
    }
    print("Result: \(report.success || action == .none ? "reported success" : "FAILED")")
    // Give posted events a moment to leave the process before it exits.
    Thread.sleep(forTimeInterval: 0.2)
    return report.success || action == .none ? 0 : 1
}

// MARK: main

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case nil, "--help", "-h", "help":
    print(help)
    exit(args.isEmpty ? 2 : 0)
case "--list":
    list()
case "--probe":
    probe()
default:
    exit(runAction(args))
}
