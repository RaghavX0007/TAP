// One-line log messages to stderr, each stamped with the local time.
// Safe to call from any thread (fputs locks stderr).

import Foundation

enum AppLog {
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: String) {
        fputs("\(stamp.string(from: Date())) \(message)\n", stderr)
    }
}
