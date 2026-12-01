// `mac-knock --selftest`: a silent check of the sensor and detector.
// No menu-bar icon, no actions, no settings writes. Reads the sensor for 3 s,
// restarting it once halfway to exercise the restart path, runs every sample
// through the detector, prints a summary to stdout and returns the exit code.

import Foundation

enum SelfTest {
    /// Written on the sensor thread while it runs, read on the main thread after `stop()`.
    private final class Stats {
        var count = 0
        var firstT = 0.0
        var lastT = 0.0
        var sum = (x: 0.0, y: 0.0, z: 0.0)
        var sessions = 0
        var countAtRestart = 0
    }

    static func run(debug: Bool, recorder: SampleRecorder? = nil) -> Int32 {
        let duration = 3.0
        let settings = SettingsStore().load()
        let engine = KnockEngine(
            sensitivity: settings.sensitivities,
            debugLog: debug ? { AppLog.write("detector: " + $0) } : nil
        )
        engine.recorder = recorder

        let stats = Stats()
        engine.sampleTap = { s in
            if stats.count == 0 { stats.firstT = s.t }
            stats.lastT = s.t
            stats.count += 1
            stats.sum.x += s.x
            stats.sum.y += s.y
            stats.sum.z += s.z
        }
        engine.onSessionStart = { _ in
            stats.sessions += 1
            stats.countAtRestart = stats.count
        }
        let started = Date()
        var gestures: [(at: Double, gesture: KnockGesture)] = []
        engine.onGesture = { g in gestures.append((Date().timeIntervalSince(started), g)) }

        print("mac-knock self-test: \(Int(duration)) s, no UI, no actions")
        for place in KnockPlace.allCases {
            print("  sensitivity \(place.title.lowercased()): \(settings.sensitivity(for: place).title)")
        }
        do {
            try engine.start()
        } catch {
            print("  FAIL: motion sensor unavailable: \(error)")
            return 1
        }
        RunLoop.main.run(until: started.addingTimeInterval(duration / 2))
        engine.restartSensor(reason: "self-test")
        RunLoop.main.run(until: started.addingTimeInterval(duration))
        engine.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))  // deliver gestures already queued

        let n = stats.count
        let span = stats.lastT - stats.firstT
        print("  samples: \(n)" + (span > 0 ? String(format: " over %.2f s (%.0f per second)", span, Double(n - 1) / span) : ""))
        if n > 0 {
            let m = (x: stats.sum.x / Double(n), y: stats.sum.y / Double(n), z: stats.sum.z / Double(n))
            print(String(format: "  mean gravity: x=%.3f y=%.3f z=%.3f g (total %.3f g, expect about 1)",
                         m.x, m.y, m.z, (m.x * m.x + m.y * m.y + m.z * m.z).squareRoot()))
        }
        let afterRestart = n - stats.countAtRestart
        print("  restart: \(stats.sessions - 1) restart(s), \(afterRestart) samples after the restart")
        if gestures.isEmpty {
            print("  gestures: none")
        } else {
            for g in gestures {
                print(String(format: "  gesture at %.2f s: ", g.at)
                    + "\(g.gesture.pattern.title), place: \(g.gesture.place.rawValue) (\(g.gesture.place.title))")
            }
        }

        var recordingOK = true
        if let recorder {
            let rows = recorder.close()
            recordingOK = rows == n
            print("  recorded: \(rows) rows to \(recorder.url.path)"
                + String(format: " (t %.5f to %.5f, same clock as the detector's debug lines)", stats.firstT, stats.lastT))
        }

        if n == 0 {
            print("  FAIL: no samples arrived")
            return 1
        }
        if !recordingOK {
            print("  FAIL: rows recorded don't match samples counted")
            return 1
        }
        if stats.sessions < 2 || afterRestart == 0 {
            print("  FAIL: no samples after restarting the sensor")
            return 1
        }
        print("  OK")
        return 0
    }
}
