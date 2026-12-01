// Joins the motion sensor to the knock detector.
//
// The detector isn't thread-safe, so it is only ever touched on the sensor
// thread while the sensor runs (samples, resets, sensitivity changes), and
// only on the main thread while it's stopped. Finished gestures hop to the
// main thread; nothing else does.

import Foundation

final class KnockEngine {
    /// Main thread: a finished knock gesture (pattern + place).
    var onGesture: ((KnockGesture) -> Void)?

    /// Main thread: a short reason when the sensor breaks after starting, nil when it recovers.
    var onProblemChange: ((String?) -> Void)?

    /// Sensor thread, optional: every raw sample (used by the self-test). Set before `start`.
    var sampleTap: ((MotionSample) -> Void)?

    /// Sensor thread, optional: after every (re)start, once the detector has been reset. Set before `start`.
    var onSessionStart: ((_ restartReason: String?) -> Void)?

    /// Optional: saves every raw sample (`--record`). Set before `start`. Flushed on every `stop`.
    var recorder: SampleRecorder?

    private let sensor = MotionSensor()
    private let detector: KnockDetector

    init(sensitivity: [KnockPlace: Sensitivity], debugLog: ((String) -> Void)? = nil) {
        detector = KnockDetector(sensitivity: sensitivity)
        detector.debugLog = debugLog
        sensor.onSessionStart = { [unowned self] reason in
            detector.reset()
            onSessionStart?(reason)
        }
        sensor.onProblemChange = { [weak self] problem in
            DispatchQueue.main.async { self?.onProblemChange?(problem) }
        }
    }

    var isRunning: Bool { sensor.isRunning }

    /// Throws `MotionSensorError` if the sensor can't be opened.
    func start() throws {
        try sensor.start { [unowned self] sample in
            sampleTap?(sample)
            recorder?.append(sample)
            if let gesture = detector.process(sample) {
                DispatchQueue.main.async { [weak self] in self?.onGesture?(gesture) }
            }
        }
    }

    /// When this returns the sensor thread has ended, so the recorder can be flushed from here.
    func stop() {
        sensor.stop()
        recorder?.flush()
    }

    func restartSensor(reason: String) {
        sensor.requestRestart(reason: reason)
    }

    /// Replaces every place's level.
    func setSensitivity(_ levels: [KnockPlace: Sensitivity]) {
        onDetectorThread { $0.sensitivity = levels }
    }

    /// Changes one place's level.
    func setSensitivity(_ level: Sensitivity, for place: KnockPlace) {
        onDetectorThread { $0.sensitivity[place] = level }
    }

    /// Runs `change` on the sensor thread while the sensor runs, or right here while it's stopped
    /// (then no other thread is using the detector).
    private func onDetectorThread(_ change: @escaping (KnockDetector) -> Void) {
        let detector = self.detector
        if !sensor.perform({ change(detector) }) {
            change(detector)
        }
    }
}
