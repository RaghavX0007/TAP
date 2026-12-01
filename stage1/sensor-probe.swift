// Stage 1 sensor probe for mac-knock.
//
// Reads the MacBook's built-in accelerometer for a few seconds, saves every
// sample to a CSV, and prints a summary showing whether knocks stand out from
// the background noise.
//
// Apple doesn't document this sensor. The steps below come from the
// MIT-licensed olvvier/apple-silicon-accelerometer project:
//   1. Wake the motion-sensor drivers (AppleSPUHIDDriver) by setting
//      SensorPropertyReportingState = 1, SensorPropertyPowerState = 1 and
//      ReportInterval = 1000 (microseconds).
//   2. Open the AppleSPUHIDDevice with usage page 0xFF00 and usage 3
//      (the accelerometer).
//   3. Each 22-byte input report holds x, y and z as little-endian Int32
//      at bytes 6, 10 and 14, in units of 1/65536 g.
// The original project says this needs root; on a MacBook Air M5 with macOS 27 it works
// as a normal user.
//
// Usage: sensor-probe [seconds] [output.csv]

import Foundation
import IOKit
import IOKit.hid

let pageVendor = 0xFF00
let usageAccel = 3
let reportLength = 22
let dataOffset = 6
let rawPerG = 65536.0

let args = CommandLine.arguments
let duration = args.count > 1 ? (Double(args[1]) ?? 20) : 20
let outPath = args.count > 2 ? args[2] : "probe.csv"

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
func hex(_ v: Int32) -> String { "0x" + String(UInt32(bitPattern: v), radix: 16) }

func services(_ className: String) -> [io_service_t] {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS
    else { return [] }
    var found: [io_service_t] = []
    while true {
        let s = IOIteratorNext(iterator)
        if s == 0 { break }
        found.append(s)
    }
    IOObjectRelease(iterator)
    return found
}

func property(_ s: io_service_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

// MARK: - Sample storage (filled by the HID callback on the main run loop)

var times: [Double] = []
var xs: [Double] = []
var ys: [Double] = []
var zs: [Double] = []
var unexpectedLengths: [Int: Int] = [:]
var firstTick: UInt64 = 0
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1e9

let capacity = Int(duration * 2000)
times.reserveCapacity(capacity); xs.reserveCapacity(capacity)
ys.reserveCapacity(capacity); zs.reserveCapacity(capacity)

let onReport: IOHIDReportWithTimeStampCallback = { _, _, _, _, _, report, length, timestamp in
    guard length == reportLength else {
        unexpectedLengths[length, default: 0] += 1
        return
    }
    if firstTick == 0 { firstTick = timestamp }
    let raw = UnsafeRawPointer(report)
    let x = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: dataOffset, as: Int32.self))
    let y = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: dataOffset + 4, as: Int32.self))
    let z = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: dataOffset + 8, as: Int32.self))
    times.append((Double(timestamp) - Double(firstTick)) * secondsPerTick)
    xs.append(Double(x) / rawPerG)
    ys.append(Double(y) / rawPerG)
    zs.append(Double(z) / rawPerG)
}

// MARK: - 1. Find the accelerometer

log("== Motion sensors on this Mac")
var candidates: [io_service_t] = []
for s in services("AppleSPUHIDDevice") {
    let page = (property(s, "PrimaryUsagePage") as? NSNumber)?.intValue ?? 0
    let usage = (property(s, "PrimaryUsage") as? NSNumber)?.intValue ?? 0
    let name = property(s, "Product") as? String ?? "?"
    log("   \(name)  page=0x\(String(page, radix: 16))  usage=\(usage)")
    if page == pageVendor && usage == usageAccel { candidates.append(s) } else { IOObjectRelease(s) }
}
guard !candidates.isEmpty else { log("FAIL: no accelerometer found"); exit(2) }
log("   root: \(getuid() == 0 ? "yes" : "no")")

// MARK: - 2. Wake the drivers

log("== Waking sensor drivers")
var refused: [String] = []
for driver in services("AppleSPUHIDDriver") {
    for (key, value) in [("SensorPropertyReportingState", 1), ("SensorPropertyPowerState", 1), ("ReportInterval", 1000)] {
        let kr = IORegistryEntrySetCFProperty(driver, key as CFString, NSNumber(value: Int32(value)))
        if kr != KERN_SUCCESS { refused.append("\(key)=\(hex(kr))") }
    }
    IOObjectRelease(driver)
}
log(refused.isEmpty ? "   ok" : "   refused: \(Set(refused).sorted().joined(separator: ", "))")

// MARK: - 3. Open the accelerometer and record

var opened: IOHIDDevice?
for s in candidates {
    defer { IOObjectRelease(s) }
    guard opened == nil, let device = IOHIDDeviceCreate(kCFAllocatorDefault, s) else { continue }
    let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
    if result == kIOReturnSuccess { opened = device } else { log("   open failed: \(hex(result))") }
}
guard let device = opened else { log("FAIL: couldn't open the accelerometer"); exit(3) }

let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
IOHIDDeviceRegisterInputReportWithTimeStampCallback(device, buffer, 4096, onReport, nil)
IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

log("== Recording for \(Int(duration)) s")
let end = Date().addingTimeInterval(duration)
while Date() < end {
    if CFRunLoopRunInMode(.defaultMode, 0.25, false) == .finished { usleep(100_000) }
}
IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))

// MARK: - 4. Save and summarise

var csv = "t,x,y,z\n"
csv.reserveCapacity(times.count * 40)
for i in times.indices {
    csv += String(format: "%.5f,%.5f,%.5f,%.5f\n", times[i], xs[i], ys[i], zs[i])
}
try? csv.write(toFile: outPath, atomically: true, encoding: .utf8)

log("== Result")
if !unexpectedLengths.isEmpty { log("   other report sizes seen: \(unexpectedLengths)") }
guard times.count > 10, let last = times.last, last > 0 else {
    log("FAIL: no readings arrived (\(times.count) samples)")
    exit(4)
}
let n = Double(times.count)
let mean = (xs.reduce(0, +) / n, ys.reduce(0, +) / n, zs.reduce(0, +) / n)
log(String(format: "   samples: %d over %.1f s  (%.0f per second)", times.count, last, n / last))
log(String(format: "   resting gravity: x=%.3f y=%.3f z=%.3f g  (total %.3f g, should be ~1)",
           mean.0, mean.1, mean.2, (mean.0 * mean.0 + mean.1 * mean.1 + mean.2 * mean.2).squareRoot()))

// Movement = how far each reading is from a slow-moving baseline (removes gravity).
var base = (xs[0], ys[0], zs[0])
var movement: [Double] = []
movement.reserveCapacity(times.count)
for i in times.indices {
    let dt = i > 0 ? max(times[i] - times[i - 1], 0) : 0
    let a = min(dt / 0.1, 1)  // ~0.1 s baseline
    base = (base.0 + a * (xs[i] - base.0), base.1 + a * (ys[i] - base.1), base.2 + a * (zs[i] - base.2))
    let d = (xs[i] - base.0, ys[i] - base.1, zs[i] - base.2)
    movement.append((d.0 * d.0 + d.1 * d.1 + d.2 * d.2).squareRoot())
}
let sorted = movement.sorted()
func pct(_ p: Double) -> Double { sorted[min(Int(p * Double(sorted.count)), sorted.count - 1)] }
log(String(format: "   background noise: median %.4f g, 99%% below %.4f g", pct(0.5), pct(0.99)))

// Biggest separate spikes (at least 0.15 s apart).
var spikes: [(t: Double, g: Double)] = []
for i in movement.indices.sorted(by: { movement[$0] > movement[$1] }) {
    if spikes.count >= 15 { break }
    if spikes.allSatisfy({ abs($0.t - times[i]) > 0.15 }) { spikes.append((times[i], movement[i])) }
}
log("   biggest spikes (time s: strength g, x times the noise):")
for s in spikes.sorted(by: { $0.t < $1.t }) {
    log(String(format: "     %6.2f s: %.4f g  (%.0fx)", s.t, s.g, s.g / max(pct(0.99), 1e-6)))
}
log("   saved: \(outPath)")
