// replay: feeds a recorded CSV (header t,x,y,z) through KnockDetector, as if it were live.
//
// Usage: build/replay <file.csv> [--sensitivity S] [--base-sensitivity S] [--lid-sensitivity S] [--debug]
//        S is low, medium or high; --sensitivity sets both places; default medium.
// Build: swiftc -O -swift-version 5 app/Sources/Core.swift app/Sources/KnockDetector.swift \
//          app/Tools/replay/main.swift -o build/replay
//
// Prints one line per detected gesture ("<pattern> <place> first <t> last <t> reported <t> ..."),
// then any group still open at end of file. With --debug it also prints the detector's
// own log (every candidate hit and every finished or dropped group) in time order.
// The detector's log tags (hit+, hit-, fire, drop) are how replay learns knock times.

import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(2)
}

// MARK: Arguments

var path: String?
var sensitivity: [KnockPlace: Sensitivity] = [.base: .medium, .lid: .medium]
var debug = false
let usage = "usage: replay <file.csv> [--sensitivity S] [--base-sensitivity S] [--lid-sensitivity S] [--debug]  (S: low|medium|high)"
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let arg = args.removeFirst()
    switch arg {
    case "--debug":
        debug = true
    case "--sensitivity", "--base-sensitivity", "--lid-sensitivity":
        guard !args.isEmpty, let s = Sensitivity(rawValue: args.removeFirst()) else {
            fail("\(arg) needs low, medium or high")
        }
        if arg != "--lid-sensitivity" { sensitivity[.base] = s }
        if arg != "--base-sensitivity" { sensitivity[.lid] = s }
    case "-h", "--help":
        print(usage)
        exit(0)
    default:
        guard path == nil, !arg.hasPrefix("-") else { fail("unexpected argument: \(arg)") }
        path = arg
    }
}
guard let path = path else { fail(usage) }

// MARK: Load

guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("can't read \(path)") }
var samples: [MotionSample] = []
samples.reserveCapacity(text.utf8.count / 32)
var lineNumber = 0
for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
    lineNumber += 1
    if lineNumber == 1 && line.hasPrefix("t") { continue }   // header
    let f = line.split(separator: ",")
    guard f.count >= 4, let t = Double(f[0]), let x = Double(f[1]), let y = Double(f[2]), let z = Double(f[3]) else {
        fail("\(path):\(lineNumber): can't parse \"\(line)\"")
    }
    samples.append(MotionSample(t: t, x: x, y: y, z: z))
}
guard let firstT = samples.first?.t, let lastT = samples.last?.t else { fail("\(path): no samples") }

// MARK: Run

let detector = KnockDetector(sensitivity: sensitivity)
var groupFirst = 0.0, groupLast = 0.0, groupCount = 0   // open group, from the detector's log
detector.debugLog = { line in
    if debug { print("  · " + line) }
    let cols = line.split(separator: " ", maxSplits: 2)
    guard cols.count >= 2, let t = Double(cols[0]) else { return }
    switch cols[1] {
    case "hit+":
        if line.contains(" knock 1 ") { groupFirst = t; groupCount = 0 }
        groupLast = t; groupCount += 1
    case "fire", "drop":
        groupCount = 0
    default:
        break
    }
}

var found: [(gesture: KnockGesture, first: Double, last: Double, at: Double)] = []
let start = DispatchTime.now().uptimeNanoseconds
for s in samples {
    if let p = detector.process(s) {
        found.append((p, groupFirst, groupLast, s.t))
        if debug {
            print(String(format: "%@ %@  first %.3f  last %.3f  reported %.3f",
                         "\(p.pattern)", "\(p.place)", groupFirst, groupLast, s.t))
        }
    }
}
let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9

// MARK: Report

print(String(format: "%@: %d samples, %.2f s, sensitivity base %@, lid %@", path, samples.count, lastT - firstT,
             sensitivity[.base]!.rawValue, sensitivity[.lid]!.rawValue))
if found.isEmpty { print("  no gestures") }
for f in found {
    let name = "\(f.gesture.pattern)".padding(toLength: 7, withPad: " ", startingAt: 0)
    let place = "\(f.gesture.place)".padding(toLength: 5, withPad: " ", startingAt: 0)
    print(String(format: "  %@ %@ first %7.3f  last %7.3f  reported %7.3f  (+%.2f s after last knock)",
                 name, place, f.first, f.last, f.at, f.at - f.last))
}
if groupCount > 0 {
    print(String(format: "  pending at end of file: %d knock(s) from %.3f, last %.3f (not finished)",
                 groupCount, groupFirst, groupLast))
}
print(String(format: "  detector time %.1f ms (%.0f ns per sample)%@",
             elapsed * 1000, elapsed / Double(samples.count) * 1e9, debug ? ", with --debug printing" : ""))
