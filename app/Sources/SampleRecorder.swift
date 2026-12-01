// `--record <path>`: saves every raw sample as CSV, in the Stage 1 format
// ("t,x,y,z" header, %.5f columns).
//
// t is MotionSample.t unchanged, the same clock the detector's debug lines print
// ("detector:    82.100 hit+ …" matches the CSV row with t = 82.100xx). It is
// seconds since the sensor object was created (about app launch), so unlike the
// Stage 1 recordings it doesn't start at 0. It keeps running across sensor
// restarts; a pause shows up as a gap.
//
// No file I/O on the sensor thread: samples go into a preallocated buffer, and
// each full chunk (about 1 s) is copied once and handed to a serial background
// queue that formats and writes it. On stop/quit the partial chunk is flushed.
// A crash loses at most the unflushed chunk.

import Foundation

final class SampleRecorder {
    let url: URL

    private static let chunkSize = 800  // about 1 s at ~795 samples per second

    // Filled on the sensor thread (or on the main thread while the sensor is stopped).
    private let buffer: UnsafeMutablePointer<MotionSample>
    private var buffered = 0
    private(set) var appended = 0

    // Used only on `queue`.
    private let queue = DispatchQueue(label: "mac-knock.recorder", qos: .utility)
    private let handle: FileHandle
    private var written = 0
    private var failed = false

    /// Creates (or empties) the file and writes the header. Throws if it can't.
    init(path: String) throws {
        url = URL(fileURLWithPath: path).standardizedFileURL
        guard FileManager.default.createFile(atPath: url.path, contents: Data("t,x,y,z\n".utf8)) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        buffer = .allocate(capacity: Self.chunkSize)
    }

    deinit {
        buffer.deallocate()
    }

    /// Sensor thread. No allocation and no I/O except once per full chunk (one copy, one dispatch).
    @inline(__always)
    func append(_ sample: MotionSample) {
        buffer[buffered] = sample
        buffered += 1
        appended += 1
        if buffered == Self.chunkSize { handOff() }
    }

    /// Hands the partial chunk to the writer. Call on the sensor thread, or once the sensor has stopped.
    func flush() {
        if buffered > 0 { handOff() }
    }

    /// Flushes, waits until everything is on disk, and closes the file. Call once the sensor has stopped.
    /// Returns the number of rows written.
    @discardableResult
    func close() -> Int {
        flush()
        return queue.sync {
            try? handle.synchronize()
            try? handle.close()
            return written
        }
    }

    private func handOff() {
        let rows = Array(UnsafeBufferPointer(start: buffer, count: buffered))
        buffered = 0
        queue.async { [self] in write(rows) }
    }

    private func write(_ rows: [MotionSample]) {
        guard !failed else { return }
        var text = ""
        text.reserveCapacity(rows.count * 40)
        for s in rows {
            text += String(format: "%.5f,%.5f,%.5f,%.5f\n", s.t, s.x, s.y, s.z)
        }
        do {
            try handle.write(contentsOf: Data(text.utf8))
            written += rows.count
        } catch {
            failed = true
            AppLog.write("record: writing \(url.path) failed, recording stopped: \(error.localizedDescription)")
        }
    }
}
