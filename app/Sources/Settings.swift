// The user's choices, stored as readable JSON at
// ~/Library/Application Support/mac-knock/settings.json, e.g.
//
//   {
//     "actions" : {
//       "base" : { "double" : "playPause", "single" : "none", "triple" : "mute" },
//       "lid" : { "double" : "none", "single" : "none", "triple" : "none" }
//     },
//     "enabled" : true,
//     "sensitivity" : { "base" : "medium", "lid" : "medium" },
//     "startAtLogin" : false
//   }
//
// "base" is knocks near the trackpad (and on the desk next to it), "lid" is
// knocks on the lid.
//
// Reading is forgiving: a missing or unrecognised value (say, an action added
// by a newer version) falls back to its default, and unknown keys are ignored.
// Files from before knock places existed ("actions": {"single": …, "double": …,
// "triple": …} and "sensitivity": "low") are read as the "base" values, with
// the lid on its defaults. They're converted in memory only, and written in the
// new shape the next time the user changes something.
// The file is only ever written when the user changes something in the menu.

import Foundation

struct AppSettings: Equatable {
    var enabled = true
    /// One level per place. Always holds every `KnockPlace`.
    private(set) var sensitivities: [KnockPlace: Sensitivity] = AppSettings.defaultSensitivities
    /// One action per gesture. Always holds all of `KnockGesture.all`.
    private(set) var actions: [KnockGesture: KnockAction] = AppSettings.defaultActions
    /// What the user last chose. The system's login-item state is the source of truth for the menu.
    var startAtLogin = false

    static let defaultActions: [KnockGesture: KnockAction] = {
        var a: [KnockGesture: KnockAction] = [:]
        for g in KnockGesture.all { a[g] = KnockAction.none }
        a[KnockGesture(pattern: .double, place: .base)] = .playPause
        a[KnockGesture(pattern: .triple, place: .base)] = .mute
        return a
    }()

    static let defaultSensitivities: [KnockPlace: Sensitivity] = {
        var s: [KnockPlace: Sensitivity] = [:]
        for place in KnockPlace.allCases { s[place] = Sensitivity.medium }
        return s
    }()

    func sensitivity(for place: KnockPlace) -> Sensitivity {
        sensitivities[place] ?? Self.defaultSensitivities[place] ?? Sensitivity.medium
    }

    mutating func setSensitivity(_ level: Sensitivity, for place: KnockPlace) {
        sensitivities[place] = level
    }

    func action(for gesture: KnockGesture) -> KnockAction {
        actions[gesture] ?? Self.defaultActions[gesture] ?? KnockAction.none
    }

    mutating func setAction(_ action: KnockAction, for gesture: KnockGesture) {
        actions[gesture] = action
    }
}

extension AppSettings: Codable {
    private enum Keys: String, CodingKey {
        case enabled, sensitivity, actions, startAtLogin
    }

    /// Place and pattern names inside "actions" and "sensitivity".
    private struct NameKey: CodingKey {
        let stringValue: String
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { nil }

        static func place(_ p: KnockPlace) -> NameKey { NameKey(p.rawValue) }

        static func pattern(_ p: KnockPattern) -> NameKey {
            switch p {
            case .single: return NameKey("single")
            case .double: return NameKey("double")
            case .triple: return NameKey("triple")
            }
        }
    }

    init(from decoder: Decoder) throws {
        let d = AppSettings()
        let c = try decoder.container(keyedBy: Keys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? d.enabled
        startAtLogin = (try? c.decodeIfPresent(Bool.self, forKey: .startAtLogin)) ?? d.startAtLogin

        sensitivities = Self.defaultSensitivities
        if let perPlace = try? c.nestedContainer(keyedBy: NameKey.self, forKey: .sensitivity) {
            for place in KnockPlace.allCases {
                if let level = try? perPlace.decodeIfPresent(Sensitivity.self, forKey: .place(place)) {
                    sensitivities[place] = level
                }
            }
        } else if let single = try? c.decodeIfPresent(Sensitivity.self, forKey: .sensitivity) {
            sensitivities[.base] = single  // older file: one level, which meant the base knocks
        }

        actions = Self.defaultActions
        guard let all = try? c.nestedContainer(keyedBy: NameKey.self, forKey: .actions) else { return }
        for place in KnockPlace.allCases {
            let source: KeyedDecodingContainer<NameKey>
            if let nested = try? all.nestedContainer(keyedBy: NameKey.self, forKey: .place(place)) {
                source = nested
            } else if place == .base {
                source = all  // older file: {"single": …, "double": …, "triple": …} meant the base knocks
            } else {
                continue
            }
            for pattern in KnockPattern.allCases {
                if let action = try? source.decodeIfPresent(KnockAction.self, forKey: .pattern(pattern)) {
                    actions[KnockGesture(pattern: pattern, place: place)] = action
                }
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(startAtLogin, forKey: .startAtLogin)
        var levels = c.nestedContainer(keyedBy: NameKey.self, forKey: .sensitivity)
        for place in KnockPlace.allCases {
            try levels.encode(sensitivity(for: place), forKey: .place(place))
        }
        var all = c.nestedContainer(keyedBy: NameKey.self, forKey: .actions)
        for place in KnockPlace.allCases {
            var nested = all.nestedContainer(keyedBy: NameKey.self, forKey: .place(place))
            for pattern in KnockPattern.allCases {
                try nested.encode(action(for: KnockGesture(pattern: pattern, place: place)), forKey: .pattern(pattern))
            }
        }
    }
}

struct SettingsStore {
    let url: URL

    init(url: URL = SettingsStore.defaultURL) {
        self.url = url
    }

    static var defaultURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("mac-knock/settings.json")
    }

    /// Never writes. A missing file gives the defaults silently; an unreadable one is logged.
    func load() -> AppSettings {
        guard FileManager.default.fileExists(atPath: url.path) else { return AppSettings() }
        do {
            return try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: url))
        } catch {
            AppLog.write("settings: couldn't read \(url.path) (\(error.localizedDescription)); using defaults")
            return AppSettings()
        }
    }

    func save(_ settings: AppSettings) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            var data = try encoder.encode(settings)
            data.append(0x0A)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            AppLog.write("settings: couldn't save to \(url.path): \(error.localizedDescription)")
        }
    }
}
