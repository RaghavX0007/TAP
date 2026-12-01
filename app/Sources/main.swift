// mac-knock: turns knocks on the MacBook into actions, from the menu bar.
//
// Flags:
//   --debug          print the detector's reasoning to stderr
//   --record <path>  save every raw sample as CSV (t,x,y,z; t matches the debug lines)
//   --selftest       read the sensor for 3 s without any UI or actions, print a summary, exit

import AppKit

let arguments = CommandLine.arguments
let debugMode = arguments.contains("--debug")

var launchRecorder: SampleRecorder?
if let flag = arguments.firstIndex(of: "--record") {
    guard flag + 1 < arguments.count, !arguments[flag + 1].hasPrefix("--") else {
        fputs("mac-knock: --record needs a file path, e.g. --record build/rec.csv\n", stderr)
        exit(2)
    }
    do {
        launchRecorder = try SampleRecorder(path: arguments[flag + 1])
    } catch {
        fputs("mac-knock: can't record to \(arguments[flag + 1]): \(error.localizedDescription)\n", stderr)
        exit(2)
    }
    AppLog.write("record: saving raw samples to \(launchRecorder!.url.path)")
}

if arguments.contains("--selftest") {
    exit(SelfTest.run(debug: debugMode, recorder: launchRecorder))
}

let app = NSApplication.shared
let appDelegate = AppDelegate(debug: debugMode, recorder: launchRecorder)
app.delegate = appDelegate
app.setActivationPolicy(.accessory)

// While recording, Ctrl-C or `kill` quits through applicationWillTerminate, so the last chunk is saved.
var quitSignals: [DispatchSourceSignal] = []
if launchRecorder != nil {
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        quitSignals.append(source)
    }
}

app.run()
