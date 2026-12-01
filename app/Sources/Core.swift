// Shared types for mac-knock. Every other file builds on these.
// Owned by the lead; don't change the shapes here without agreeing it first.

import Foundation

/// One accelerometer reading.
/// `t` is seconds on a monotonic clock (any origin), x/y/z are in g.
/// At rest on a flat desk the reading is about (0, 0, -1).
struct MotionSample {
    var t: Double
    var x: Double
    var y: Double
    var z: Double
}

/// A finished knock pattern.
enum KnockPattern: Int, CaseIterable, Codable {
    case single = 1
    case double = 2
    case triple = 3

    var title: String {
        switch self {
        case .single: return "Single knock"
        case .double: return "Double knock"
        case .triple: return "Triple knock"
        }
    }
}

/// Where a knock landed, judged by which way it pushed the laptop.
enum KnockPlace: String, CaseIterable, Codable {
    /// Palm rest / near the trackpad, or the desk right next to the laptop: pushes the laptop down.
    case base
    /// Back of the screen (best near the top): pushes the laptop sideways / front-to-back.
    case lid

    var title: String {
        switch self {
        case .base: return "Near the trackpad"
        case .lid: return "On the lid"
        }
    }
}

/// A finished knock gesture: how many knocks, and where. Each gesture has its own action.
struct KnockGesture: Hashable, Codable {
    var pattern: KnockPattern
    var place: KnockPlace

    /// e.g. "Double knock on the lid", "Single knock near the trackpad".
    var title: String { "\(pattern.title) \(place.title.lowercased())" }

    static var all: [KnockGesture] {
        KnockPlace.allCases.flatMap { place in KnockPattern.allCases.map { KnockGesture(pattern: $0, place: place) } }
    }
}

/// What a knock pattern does. Stage 2 set.
enum KnockAction: String, CaseIterable, Codable {
    case none
    case playPause
    case mute
    case volumeUp
    case volumeDown
    case copy
    case paste
    case screenshot                 // whole screen to a file (raw value kept for saved settings)
    case screenshotArea
    case screenshotWindow
    case screenshotToClipboard
    case screenshotAreaToClipboard
    case screenshotToolbar
    case lockScreen
    case nextDesktop
    case previousDesktop

    var title: String {
        switch self {
        case .none: return "Do nothing"
        case .playPause: return "Play / Pause"
        case .mute: return "Mute / Unmute"
        case .volumeUp: return "Volume up"
        case .volumeDown: return "Volume down"
        case .copy: return "Copy"
        case .paste: return "Paste"
        case .screenshot: return "Screenshot: whole screen"
        case .screenshotArea: return "Screenshot: selected area"
        case .screenshotWindow: return "Screenshot: a window"
        case .screenshotToClipboard: return "Screenshot: whole screen to clipboard"
        case .screenshotAreaToClipboard: return "Screenshot: selected area to clipboard"
        case .screenshotToolbar: return "Screenshot toolbar"
        case .lockScreen: return "Lock screen"
        case .nextDesktop: return "Next desktop"
        case .previousDesktop: return "Previous desktop"
        }
    }

    /// Screenshot actions are grouped in their own submenu.
    var isScreenshot: Bool {
        switch self {
        case .screenshot, .screenshotArea, .screenshotWindow,
             .screenshotToClipboard, .screenshotAreaToClipboard, .screenshotToolbar:
            return true
        default:
            return false
        }
    }

    /// Title inside the Screenshot submenu, e.g. "Selected area".
    var screenshotMenuTitle: String {
        switch self {
        case .screenshot: return "Whole screen"
        case .screenshotArea: return "Selected area"
        case .screenshotWindow: return "A window"
        case .screenshotToClipboard: return "Whole screen to clipboard"
        case .screenshotAreaToClipboard: return "Selected area to clipboard"
        case .screenshotToolbar: return "Screenshot toolbar (all options)"
        default: return title
        }
    }
}

/// How easily a knock registers. Medium is the tuned default.
enum Sensitivity: String, CaseIterable, Codable {
    case low
    case medium
    case high

    var title: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }
}
