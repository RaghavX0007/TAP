// The MacBook's built-in accelerometer, read on a dedicated thread.
//
// Apple doesn't document this sensor. The steps come from the MIT-licensed
// olvvier/apple-silicon-accelerometer project and were proven on this Mac by
// stage1/sensor-probe.swift (no root needed on macOS 27.2):
//   1. Wake every motion-sensor driver (AppleSPUHIDDriver): ReportingState = 1,
//      PowerState = 1, ReportInterval = 1000 µs.
//   2. Open the AppleSPUHIDDevice with usage page 0xFF00, usage 3.
//   3. Each 22-byte input report holds x, y, z as little-endian Int32 at bytes
//      6, 10 and 14, in units of 1/65536 g.
//
// Threading: start / stop / perform / requestRestart are called from one
// thread (the main thread). Everything else, meaning IOKit, every sample, the
// watchdog and both callbacks, runs on the sensor's own thread and run loop,
// so the ~800 samples a second never touch the main thread.
//
// Self-healing: if no sample arrives for 2 s the device is closed and opened
// again (then every 10 s after 3 failed tries). The same happens after the
// Mac wakes from sleep.

import AppKit
import IOKit
import IOKit.hid

struct MotionSensorError: Error, CustomStringConvertible {
    let reason: String
    var description: String { reason }
}

final class MotionSensor {
    /// Sensor thread. Called after every successful open (the first start and every
    /// restart), before that session's first sample. `restartReason` is nil on the first start.
    var onSessionStart: ((_ restartReason: String?) -> Void)?

    /// Sensor thread. A short reason when the sensor breaks after starting, nil once samples flow again.
    var onProblemChange: ((_ problem: String?) -> Void)?

    private static let pageVendor = 0xFF00
    private static let usageAccel = 3
    private static let reportLength = 22
    private static let dataOffset = 6
    private static let rawPerG = 65536.0
    private static let bufferSize = 4096
    private static let watchdogInterval: CFTimeInterval = 0.5
    private static let stallSeconds = 2.0
    private static let slowRetrySeconds = 10.0
    private static let fastRetries = 3

    // Owned by the controlling (main) thread.
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var threadDone: DispatchSemaphore?
    private var wakeObserver: NSObjectProtocol?

    // Owned by the sensor thread (or set before it starts / read after it ends).
    private var deliver: (MotionSample) -> Void = { _ in }
    private var device: IOHIDDevice?
    private var reportBuffer: UnsafeMutablePointer<UInt8>?
    private var watchdog: CFRunLoopTimer?
    private var keepRunning = false
    private var sampleCount: UInt64 = 0
    private var countAtLastCheck: UInt64 = 0
    private var lastProgressTick: UInt64 = 0
    private var restartsWithoutData = 0
    private var problem: String?

    private let secondsPerTick: Double
    private let originTick = mach_absolute_time()

    init() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    var isRunning: Bool { thread != nil }

    // MARK: - Control (main thread)

    /// Opens the sensor and starts delivering samples to `onSample` on the sensor thread.
    /// Throws if the sensor can't be opened; nothing is left running in that case.
    func start(onSample: @escaping (MotionSample) -> Void) throws {
        guard thread == nil else { return }
        deliver = onSample
        problem = nil
        restartsWithoutData = 0

        let ready = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        var failure: String?

        let t = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            if let reason = openDevice() {
                failure = reason
                ready.signal()
                done.signal()
                return
            }
            onSessionStart?(nil)
            startWatchdog()
            keepRunning = true
            ready.signal()

            while keepRunning {
                _ = CFRunLoopRunInMode(.defaultMode, 1.0, false)
            }

            stopWatchdog()
            closeDevice()
            done.signal()
        }
        t.name = "mac-knock.sensor"
        t.qualityOfService = .userInteractive
        t.start()
        ready.wait()

        if let failure {
            runLoop = nil
            deliver = { _ in }
            throw MotionSensorError(reason: failure)
        }
        thread = t
        threadDone = done
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.requestRestart(reason: "woke from sleep")
        }
    }

    /// Closes the device and ends the sensor thread. When this returns, no more samples
    /// or callbacks will arrive.
    func stop() {
        guard let rl = runLoop, let done = threadDone else { return }
        if let o = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
            wakeObserver = nil
        }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [self] in
            keepRunning = false
            CFRunLoopStop(rl)
        }
        CFRunLoopWakeUp(rl)
        done.wait()
        thread = nil
        runLoop = nil
        threadDone = nil
        deliver = { _ in }
    }

    /// Runs `block` on the sensor thread, between samples. Returns false (and doesn't run it)
    /// when the sensor isn't running, in which case no other thread is using sensor-side state.
    @discardableResult
    func perform(_ block: @escaping () -> Void) -> Bool {
        guard thread != nil, let rl = runLoop else { return false }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
        return true
    }

    /// Closes and reopens the device on the sensor thread.
    func requestRestart(reason: String) {
        perform { [self] in restart(reason: reason) }
    }

    // MARK: - Samples (sensor thread)

    private static let reportCallback: IOHIDReportWithTimeStampCallback = { context, _, _, _, _, report, length, timestamp in
        guard let context else { return }
        Unmanaged<MotionSensor>.fromOpaque(context).takeUnretainedValue()
            .handleReport(report, length: length, timestamp: timestamp)
    }

    @inline(__always)
    private func handleReport(_ report: UnsafeMutablePointer<UInt8>, length: CFIndex, timestamp: UInt64) {
        guard length == Self.reportLength else { return }
        sampleCount &+= 1
        let raw = UnsafeRawPointer(report)
        let x = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: Self.dataOffset, as: Int32.self))
        let y = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: Self.dataOffset + 4, as: Int32.self))
        let z = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: Self.dataOffset + 8, as: Int32.self))
        deliver(MotionSample(
            t: (Double(timestamp) - Double(originTick)) * secondsPerTick,
            x: Double(x) / Self.rawPerG,
            y: Double(y) / Self.rawPerG,
            z: Double(z) / Self.rawPerG
        ))
    }

    // MARK: - Watchdog (sensor thread)

    private func startWatchdog() {
        countAtLastCheck = sampleCount
        lastProgressTick = mach_absolute_time()
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + Self.watchdogInterval, Self.watchdogInterval, 0, 0
        ) { [unowned self] _ in
            checkHealth()
        }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
        watchdog = timer
    }

    private func stopWatchdog() {
        if let timer = watchdog {
            CFRunLoopTimerInvalidate(timer)
            watchdog = nil
        }
    }

    private func checkHealth() {
        let now = mach_absolute_time()
        if sampleCount != countAtLastCheck {
            countAtLastCheck = sampleCount
            lastProgressTick = now
            restartsWithoutData = 0
            setProblem(nil)
            return
        }
        let quiet = Double(now &- lastProgressTick) * secondsPerTick
        let limit = restartsWithoutData < Self.fastRetries ? Self.stallSeconds : Self.slowRetrySeconds
        guard quiet >= limit else { return }

        if device == nil {
            restart(reason: "retrying")
        } else {
            // A single stall restarts quietly; a second one in a row is shown to the user.
            if restartsWithoutData >= 1 { setProblem("no data from the sensor") }
            restart(reason: String(format: "no samples for %.0f s", quiet))
        }
    }

    private func restart(reason: String) {
        closeDevice()
        restartsWithoutData += 1
        countAtLastCheck = sampleCount
        lastProgressTick = mach_absolute_time()
        if let failure = openDevice() {
            AppLog.write("sensor: restart (\(reason)) failed: \(failure)")
            setProblem(failure)
            return
        }
        AppLog.write("sensor: restarted (\(reason))")
        onSessionStart?(reason)
    }

    private func setProblem(_ newValue: String?) {
        guard newValue != problem else { return }
        problem = newValue
        onProblemChange?(newValue)
    }

    // MARK: - IOKit (sensor thread)

    /// Opens the accelerometer and schedules it on the current run loop. Returns a short
    /// reason on failure.
    private func openDevice() -> String? {
        Self.wakeDrivers()

        var accelerometers: [io_service_t] = []
        for s in Self.services("AppleSPUHIDDevice") {
            if Self.intProperty(s, "PrimaryUsagePage") == Self.pageVendor
                && Self.intProperty(s, "PrimaryUsage") == Self.usageAccel {
                accelerometers.append(s)
            } else {
                IOObjectRelease(s)
            }
        }
        defer { accelerometers.forEach { IOObjectRelease($0) } }
        guard !accelerometers.isEmpty else { return "no accelerometer found" }

        var lastError: IOReturn = kIOReturnSuccess
        for s in accelerometers {
            guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, s) else { continue }
            let result = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            guard result == kIOReturnSuccess else {
                lastError = result
                continue
            }
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.bufferSize)
            IOHIDDeviceRegisterInputReportWithTimeStampCallback(
                dev, buffer, Self.bufferSize, Self.reportCallback, Unmanaged.passUnretained(self).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            device = dev
            reportBuffer = buffer
            return nil
        }
        return lastError == kIOReturnSuccess
            ? "couldn't create the device"
            : "couldn't open it (\(Self.describe(lastError)))"
    }

    private func closeDevice() {
        if let dev = device, let buffer = reportBuffer {
            IOHIDDeviceUnscheduleFromRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceRegisterInputReportWithTimeStampCallback(dev, buffer, Self.bufferSize, nil, nil)
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        device = nil
        reportBuffer?.deallocate()
        reportBuffer = nil
    }

    private static func wakeDrivers() {
        var refused = Set<String>()
        for driver in services("AppleSPUHIDDriver") {
            for (key, value) in [("SensorPropertyReportingState", 1), ("SensorPropertyPowerState", 1), ("ReportInterval", 1000)] {
                let kr = IORegistryEntrySetCFProperty(driver, key as CFString, NSNumber(value: Int32(value)))
                if kr != KERN_SUCCESS { refused.insert("\(key)=\(describe(kr))") }
            }
            IOObjectRelease(driver)
        }
        if !refused.isEmpty {
            AppLog.write("sensor: drivers refused \(refused.sorted().joined(separator: ", "))")
        }
    }

    /// Matching services; the caller releases each one.
    private static func services(_ className: String) -> [io_service_t] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [io_service_t] = []
        while true {
            let s = IOIteratorNext(iterator)
            if s == 0 { break }
            found.append(s)
        }
        return found
    }

    private static func intProperty(_ s: io_service_t, _ key: String) -> Int? {
        (IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
    }

    private static func describe(_ code: IOReturn) -> String {
        switch UInt32(bitPattern: code) {
        case 0xE000_02E2, 0xE000_02C1: return "permission denied"
        case 0xE000_02C5: return "in use by another app"
        case 0xE000_02C0: return "no such device"
        default: return "error 0x" + String(UInt32(bitPattern: code), radix: 16)
        }
    }
}
