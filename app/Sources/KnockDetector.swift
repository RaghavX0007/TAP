// Knock detector: turns the accelerometer stream into knock gestures, a pattern (single,
// double, triple) at a place (base: palm rest, near the trackpad, or the desk right next to
// the laptop; lid: the back of the screen).
//
// How it works (every step is O(1) per sample; nothing is allocated after init):
//
//  1. Jolt. The size of the change between consecutive samples (g per ~1.25 ms sample).
//     Gravity and slow tilts cancel out; a knock's ringing stands out 50-100x above a still
//     laptop.
//  2. Hit window. Opens when jolt reaches a low fixed level (0.005 g) AND at least twice the
//     decaying envelope of jolt up to 20 ms ago. The envelope rule stops a knock's own
//     ringing from opening new windows, while a real next knock (when the ring has died to
//     ~1/4) still clears it. No new window within 0.15 s of the last knock in a group: a
//     soft knock's echo can come 0.11 s later; real fast knocking is 0.18 s or slower.
//     Opening low pins the window to the start of the rise.
//  3. Place, from the window's first 40 ms: the share of the acceleration change along the
//     sensor's z axis (the chassis normal). Palm and desk knocks push the laptop down:
//     0.93-0.99. Lid knocks push it front-to-back: 0.01-0.63. Under 0.78 is lid. The
//     chassis axis, not gravity, so a laptop on a stand classifies the same way.
//  4. Strength, against two levels per place, each place on its own sensitivity scale:
//     the follower floor F and the threshold T (lid knocks land weaker, so lid levels are
//     lower). A hit counts as a knock if its peak reaches F, it rings at least 10 ms (a
//     one-sample sensor glitch doesn't), and for the lid at least 25 ms (lid knocks ring
//     30-41 ms; the sideways bump of sliding the laptop, 19 ms). A group fires only if its
//     strongest knock reaches T, so a single needs T, but a double or triple may contain
//     lighter knocks (people's 2nd knock is often lighter). A knock below T waits 0.15 s:
//     if a stronger one starts in that time it was that knock's lead-in, not a knock.
//     Hits below F (but at least 0.0065, above any typing or trackpad tap) are not knocks:
//     before a group they are ignored (a hand touching the laptop); inside a group they
//     refuse it, because a knock we can't count would make the count wrong (unless a knock
//     follows within 0.15 s: then it was a lead-in).
//  5. First knock only: the laptop must not have been moving in the 300 ms that end 100 ms
//     before it (the gap leaves out a hand pushing the lid just before knocking it, which
//     moves it ~28 mg). "Moving" is slow movement, not vibration: the largest difference
//     between any 60 ms average of the reading and the 300 ms average. 60 ms is one period
//     of a knock's ~16 Hz ring, so an earlier knock's ringing averages out. Lifting, setting
//     down or sliding the laptop moves it 12-70 mg; before knocks from still 0.4-1.2 mg.
//     A group that starts within 0.7 s of a clean one (still before, not tilted after) would
//     find that group's own ringing in its window, so it inherits the clean group's reading
//     instead; step 7 then measures tilt against that reading.
//  6. Group. After the first knock the next must start within 0.55 s; after that, within
//     1.5x the previous gap (at least 0.35 s, at most 0.55 s), because a person keeps the
//     rhythm inside one gesture (2nd gap ≤1.03x the 1st in every real triple) but pauses
//     ~2x longer between gestures. When the allowed gap passes with no new knock, the group
//     is finished: 1-3 knocks fire a pattern, 4+ are dropped. The group's place is the
//     place most of its knocks had; a double split one lid, one base is dropped. A group
//     whose first knock failed step 5 is still formed but refused as a whole, so its later
//     knocks are never reported as a smaller group.
//  7. Settle check at finish. Mean gravity direction in step 5's window vs every 100 ms
//     from 0.2 s after the last knock to the finish (and vs that whole stretch). The
//     largest angle: knocks 0.02-0.09° (0.28° once live, probably a hand left resting on
//     the palm rest); lifting, setting down or sliding the laptop 0.87-2.8°. Over 0.45°
//     drops the group. Per 100 ms because a laptop held in the hands wobbles: its average
//     over the whole stretch can come back near level (0.4°) while it never stays still.
//
//  Steps 5 and 7 are independent; each one alone rejects every lift and set-down recorded.
//  Latency after the last knock: 0.55 s for a single; for doubles and triples the allowed
//  gap of step 6, typically 0.35 s.
//  Discontinuities (time going backwards, gaps > 20 ms, non-finite values) drop any open
//  group and restart history, so a stitched-together stream can never fire.
//
// debugLog line format (build/replay parses the tag in the second column):
//   "<seconds> hit+ ..."  a knock was accepted into a group ("knock 1 lid; ..." starts one)
//   "<seconds> hit- ..."  a hit was rejected, or swallowed by a refused group
//   "<seconds> fire ..."  a group finished and was reported
//   "<seconds> drop ..."  a group was discarded
// Hit lines show the hit's start time; fire/drop lines show the time of the decision.
// Hit facts: peak (g), x of T (peak / threshold), z (step 3), ring (ms), and for first
// knocks moved (mg, step 5) and buzz (g, loudest vibration in the same 300 ms; info only).

import Foundation

final class KnockDetector {

    // MARK: - Interface

    /// Per place. A place missing from the dictionary uses .medium. Changed rarely; takes effect on the next sample.
    var sensitivity: [KnockPlace: Sensitivity] {
        didSet { cacheLevels() }
    }

    /// Optional: one human-readable line per accepted or rejected candidate hit and per finished group.
    var debugLog: ((String) -> Void)?

    init(sensitivity: [KnockPlace: Sensitivity] = [:]) {
        self.sensitivity = sensitivity
        cacheLevels()
    }

    /// Feed every sample in time order (about 800 per second).
    /// Returns a gesture at the moment one is finished, otherwise nil.
    /// Not thread-safe: the caller calls it from one thread only.
    func process(_ s: MotionSample) -> KnockGesture? {
        guard s.t.isFinite, s.x.isFinite, s.y.isFinite, s.z.isFinite else {
            if havePrev { breakHistory(at: prevT, reason: "invalid sample") }
            havePrev = false
            return nil
        }
        guard havePrev else {
            restart(from: s)
            return nil
        }

        let dt = s.t - prevT
        if dt <= 0 && dt > -Tuning.duplicateSlack {
            return nil                      // repeated timestamp: skip, keep the earlier sample
        }
        if dt <= 0 || dt > Tuning.maxDt {
            breakHistory(at: s.t, reason: dt > 0 ? String(format: "sensor gap %.3f s", dt)
                                                 : String(format: "time went back %.3f s", -dt))
            restart(from: s)
            return nil
        }

        // 1. Jolt. After dropped samples the difference spans more time, so scale it back to
        //    one sample's worth; otherwise a gap during slow movement would look like a spike.
        let dx = s.x - px, dy = s.y - py, dz = s.z - pz
        let scale = dt > Tuning.refDt ? Tuning.refDt / dt : 1
        let jolt = (dx * dx + dy * dy + dz * dz).squareRoot() * scale
        prevT = s.t; px = s.x; py = s.y; pz = s.z

        // Slow (1 s) average of the reading: the rest position that step 3 measures change from.
        let a = dt / Tuning.restTau
        rx += a * (s.x - rx); ry += a * (s.y - ry); rz += a * (s.z - rz)

        recordBlock(t: s.t, dt: dt, x: s.x, y: s.y, z: s.z, jolt: jolt)

        // 2-5. Hit windows.
        if hitActive {
            accumulateHit(s, jolt: jolt, dt: dt)
            if s.t - hitOnset >= Tuning.hitWindow { judgeHit() }
        } else if jolt >= Tuning.armLevel && jolt >= Tuning.echoRatio * envelope
                    && (groupCount == 0 || s.t - groupLast >= Tuning.minKnockGap) {
            beginHit(t: s.t)
            accumulateHit(s, jolt: jolt, dt: dt)
        }
        // The envelope is fed jolt from 16 samples (20 ms) ago, so a knock's own rising edge
        // (~6-10 ms) is never compared against itself, but the ring peak before it always is.
        let delayed = lagRing[lagHead]
        lagRing[lagHead] = jolt
        lagHead = (lagHead + 1) % Tuning.lagSamples
        envelope = max(envelope * exp(-dt / Tuning.echoTau), delayed * Tuning.lagDecay)

        // A waiting hit with no stronger knock after it within 0.15 s is final.
        if pending != .none && !hitActive && s.t >= pendingUntil { settlePending() }

        // 6-7. Group bookkeeping. The "after" average takes every sample (skipping the ones
        // inside hit windows would skip exactly the moments a held laptop moves); finishing
        // waits for anything still being judged.
        guard groupCount > 0 else { return nil }
        let sinceLast = s.t - groupLast
        if sinceLast >= Tuning.settleDelay {
            postX += s.x * dt; postY += s.y * dt; postZ += s.z * dt; postSpan += dt
            sliceX += s.x * dt; sliceY += s.y * dt; sliceZ += s.z * dt; sliceSpan += dt
            if sliceSpan >= Tuning.tiltSlice {
                let tilt = Self.angleDeg(preX, preY, preZ, sliceX / sliceSpan, sliceY / sliceSpan, sliceZ / sliceSpan)
                sliceMaxTilt = max(sliceMaxTilt, tilt)
                sliceX = 0; sliceY = 0; sliceZ = 0; sliceSpan = 0
            }
        }
        if sinceLast >= allowedGap() && !hitActive && pending == .none { return finishGroup(at: s.t) }
        return nil
    }

    /// Forget all history (use after the sensor restarts, e.g. after sleep).
    func reset() {
        havePrev = false
        clearState()
    }

    // MARK: - Tuning

    private enum Tuning {
        /// Threshold T: peak jolt (g per sample at ~800 Hz) the strongest knock of a group needs.
        /// Knocks seen: palm 0.012-0.044, desk 0.038-0.067, lid top 0.012-0.038, lid live
        /// 0.011-0.089. Must stay clear of: typing ≤0.0055 and trackpad ≤0.0057 (both base by
        /// direction), quiet ≤0.0034, tilting the screen ≤0.0017, and the sideways bump of
        /// sliding the laptop: 0.0097, ringing 19 ms (lid by direction; the lid ring rule).
        static func threshold(_ s: Sensitivity, _ place: KnockPlace) -> Double {
            switch (place, s) {
            case (.base, .high): return 0.009       // 1.6x trackpad
            case (.base, .medium): return 0.012     // 2.1x trackpad
            case (.base, .low): return 0.020        // 3.5x trackpad; firm knocks (palm ≥0.028, desk ≥0.038)
            case (.lid, .high): return 0.010        // 1.04x the slide bump: the ring rule holds it off
            case (.lid, .medium): return 0.011      // 1.13x the slide bump + ring rule; all 8 lid-top knocks
            case (.lid, .low): return 0.014         // 1.44x the slide bump; 6 of 8 lid-top knocks
            }
        }
        /// Follower floor F: the least a knock needs to count. Base never below 0.009 (1.6x
        /// trackpad). Lid can sit under the slide bump's 0.0097 because lid knocks must also
        /// ring 25 ms and the bump rings 19 ms. Live triples' lightest knocks: base 0.0125+,
        /// lid 0.0090+.
        static func floor(_ s: Sensitivity, _ place: KnockPlace) -> Double {
            switch (place, s) {
            case (.base, .high): return 0.009       // = T at high
            case (.base, .medium): return 0.009
            case (.base, .low): return 0.010        // 0.5 T
            case (.lid, .high): return 0.0080
            case (.lid, .medium): return 0.0085
            case (.lid, .low): return 0.0095
            }
        }
        static let faintLevel = 0.0065      // hits from here up to F are "faint": not knocks, but not noise.
                                            // Typing/trackpad ≤0.0057, 0.0060 riding on a knock's ring
        static let leadIn = 0.15            // a hit this soon before a stronger knock is its lead-in

        static let refDt = 1.0 / 800        // sensor's nominal sample interval
        static let maxDt = 0.020            // a gap longer than 16 samples breaks history
        static let duplicateSlack = 0.001   // timestamps this little out of order are dropped, not a break
        static let restTau = 1.0            // seconds; slow enough to ignore ringing

        // Hit shape.
        static let armLevel = 0.005         // opens a hit window: 10x still noise
        static let hitWindow = 0.040        // a knock's main spike peaks within ~25 ms of the window opening
        static let echoTau = 0.100          // rings decay with ~130-150 ms; a faster 100 ms lets a weaker 2nd knock through
        static let echoRatio = 2.0          // new hit must be 2x the decayed envelope
        static let minKnockGap = 0.15       // echo seen at 0.108 s; real knock gaps 0.183 s and up
        static let lagSamples = 16          // envelope lag, 20 ms at 800 Hz
        static let lagDecay = exp(-0.020 / echoTau)
        static let minRing = 0.010          // time at/above armLevel in the window; glitch ~1 ms, base knocks 13-41 ms
        static let minRingLid = 0.025       // lid knocks ≥0.011 ring 30-41 ms; the slide bump 19 ms, 13 ms

        // Place.
        static let lidBelow = 0.78          // z share: lid ≤0.63, base ≥0.93 (0.15 margin each side)

        // "Not moving" before the first knock.
        static let stillSpan = 0.300        // a 300 ms window...
        static let stillGuard = 0.100       // ...ending 100 ms before the hit (a lid push lead-in starts ~80 ms before)
        static let moveChunk = 0.060        // compare 60 ms averages (one period of the ~16 Hz knock ring)...
        static let maxMove = 0.006          // ...with the 300 ms average. Knocks from still ≤1.2 mg, 0.5 s
                                            // after another knock ≤6.1 mg; lift/set-down/slide 12.4-70 mg
        static let minStillCoverage = 0.25  // need 250 ms of history (start-up, after a gap)
        static let chainSpan = 0.70         // a knock's ring stays in the next window this long (0.4 s window + 0.3 s ring)

        // Grouping and settle check.
        static let maxGap = 0.55            // real gaps 0.18-0.33 s, one slow double 0.48 s
        static let rhythmRatio = 1.5        // later gaps: ≤1.5x the previous one (real ≤1.03x; pauses
        static let rhythmFloor = 0.35       //   between gestures 1.9-2.2x), never under 0.35 s
        static let settleDelay = 0.20       // skip the loudest ringing before measuring the "after" tilt
        static let minSettleSpan = 0.15     // need this much "after" data to judge tilt (rhythmFloor - settleDelay)
        static let tiltSlice = 0.100        // tilt is checked per 100 ms slice of the "after" stretch
        static let maxTiltDeg = 0.45        // knocks ≤0.09° (0.28° live); lift/set-down/slide 0.87-2.8°
        static let maxKnocks = 3            // 4+ knocks: discard rather than fire a triple early

        // Short-term history for the stillness and "before" tilt checks.
        static let blockLen = 0.010
        static let blockCount = 50          // 500 ms, covers stillSpan + stillGuard + one block
        static let moveChunks = 5           // stillSpan / moveChunk
    }

    // MARK: - State

    // From `sensitivity`, so there is no dictionary lookup per hit.
    private var baseThreshold = 0.0, baseFloor = 0.0, lidThreshold = 0.0, lidFloor = 0.0

    private func cacheLevels() {
        let b = sensitivity[.base] ?? .medium, l = sensitivity[.lid] ?? .medium
        baseThreshold = Tuning.threshold(b, .base); baseFloor = Tuning.floor(b, .base)
        lidThreshold = Tuning.threshold(l, .lid); lidFloor = Tuning.floor(l, .lid)
    }

    private var havePrev = false
    private var prevT = 0.0, px = 0.0, py = 0.0, pz = 0.0
    private var rx = 0.0, ry = 0.0, rz = -1.0
    private var envelope = 0.0          // decaying peak of jolt as of 20 ms ago
    private var lagRing = [Double](repeating: 0, count: Tuning.lagSamples)
    private var lagHead = 0

    /// 10 ms summaries of the recent past: loudest jolt and the time-weighted reading sum.
    private struct Block {
        var end = 0.0, span = 0.0, maxJolt = 0.0, sx = 0.0, sy = 0.0, sz = 0.0
    }
    private var blocks = [Block](repeating: Block(), count: Tuning.blockCount)
    private var blockHead = 0, blockFilled = 0
    private var cur = Block()
    private var curStart = -Double.infinity
    private var chunks = [Block](repeating: Block(), count: Tuning.moveChunks)   // scratch for step 5

    /// The 300 ms before a hit: mean reading (the "before" for the tilt check) and step 5.
    private struct Before {
        var x = 0.0, y = 0.0, z = 0.0, moved = 0.0, buzz = 0.0, coverage = 0.0
    }

    /// A judged hit.
    private struct Hit {
        var t = 0.0, peak = 0.0, strength = 0.0, z = 0.0, ring = 0.0   // strength = peak / T
        var place = KnockPlace.base
        var before = Before()
    }

    // Hit window being filled.
    private var hitActive = false
    private var hitOnset = 0.0, hitPeak = 0.0, hitRing = 0.0, hitE = 0.0, hitEz = 0.0
    private var hitBefore = Before()

    // A hit waiting 0.15 s to see whether a stronger knock follows (then it was a lead-in).
    private enum Pending { case none, light, faint }   // light: a knock under T; faint: under F, in a group
    private var pending = Pending.none
    private var pendingHit = Hit()
    private var pendingOpens = false    // no group was open: a light knock would be the first knock
    private var pendingUntil = 0.0

    /// Why a group can't fire. Its later knocks are swallowed so the count is never wrong.
    private enum Refusal {
        case moving(Double)                 // g
        case noHistory(Double)              // s
        case faint(Double)                  // peak of a hit too faint to count

        func describe() -> String {
            switch self {
            case .moving(let m): return String(format: "laptop moving before (%.1f mg > %.1f mg)", m * 1000, Tuning.maxMove * 1000)
            case .noHistory(let c): return String(format: "too little history (%.2f s)", c)
            case .faint(let p): return String(format: "a hit in it too faint to count (%.4f)", p)
            }
        }
    }

    // Open group (groupCount == 0 means none).
    private var groupCount = 0, groupLid = 0, groupBase = 0
    private var groupRefusal: Refusal?
    private var groupFirst = 0.0, groupLast = 0.0, groupGap = 0.0, groupStrength = 0.0
    private var preX = 0.0, preY = 0.0, preZ = 0.0
    private var postX = 0.0, postY = 0.0, postZ = 0.0, postSpan = 0.0
    private var sliceX = 0.0, sliceY = 0.0, sliceZ = 0.0, sliceSpan = 0.0, sliceMaxTilt = 0.0

    // The last finished group, if it was clean (still before, not tilted after): a group
    // starting soon after it inherits its "before" reading (step 5).
    private var cleanLast = -Double.infinity
    private var cleanPreX = 0.0, cleanPreY = 0.0, cleanPreZ = 0.0

    // MARK: - Steps

    private func restart(from s: MotionSample) {
        clearState()
        havePrev = true
        prevT = s.t; px = s.x; py = s.y; pz = s.z
        rx = s.x; ry = s.y; rz = s.z
    }

    private func clearState() {
        envelope = 0
        for i in 0..<lagRing.count { lagRing[i] = 0 }
        blockHead = 0; blockFilled = 0
        cur = Block(); curStart = -Double.infinity
        hitActive = false
        pending = .none
        groupCount = 0; groupRefusal = nil
        cleanLast = -Double.infinity
    }

    /// A discontinuity: whatever was open can't be trusted.
    private func breakHistory(at t: Double, reason: @autoclosure () -> String) {
        if groupCount > 0 {
            log(t, "drop", "group of \(groupCount) (\(reason()))")
        }
    }

    private func recordBlock(t: Double, dt: Double, x: Double, y: Double, z: Double, jolt: Double) {
        if t - curStart >= Tuning.blockLen {
            if cur.span > 0 {
                blocks[blockHead] = cur
                blockHead = (blockHead + 1) % Tuning.blockCount
                blockFilled = min(blockFilled + 1, Tuning.blockCount)
            }
            cur = Block()
            curStart = t
        }
        cur.end = t
        cur.span += dt
        if jolt > cur.maxJolt { cur.maxJolt = jolt }
        cur.sx += x * dt; cur.sy += y * dt; cur.sz += z * dt
    }

    private func beginHit(t: Double) {
        hitActive = true
        hitOnset = t
        hitPeak = 0; hitRing = 0; hitE = 0; hitEz = 0
        // Snapshot the window before the hit now; by the time the hit is judged, its own
        // ringing will have entered the history. Blocks are binned into 60 ms chunks.
        var b4 = Before()
        for c in 0..<chunks.count { chunks[c] = Block() }
        let hi = t - Tuning.stillGuard, lo = hi - Tuning.stillSpan
        for i in 0..<blockFilled {
            let b = blocks[i]
            guard b.end > lo, b.end <= hi else { continue }
            b4.buzz = max(b4.buzz, b.maxJolt)
            b4.coverage += b.span
            b4.x += b.sx; b4.y += b.sy; b4.z += b.sz
            let c = min(Int((b.end - lo) / Tuning.moveChunk), Tuning.moveChunks - 1)
            chunks[c].sx += b.sx; chunks[c].sy += b.sy; chunks[c].sz += b.sz; chunks[c].span += b.span
        }
        if b4.coverage > 0 {
            b4.x /= b4.coverage; b4.y /= b4.coverage; b4.z /= b4.coverage
            // 5. Slow movement: how far any 60 ms average strays from the 300 ms average.
            for c in chunks where c.span >= Tuning.moveChunk / 2 {
                let ex = c.sx / c.span - b4.x, ey = c.sy / c.span - b4.y, ez = c.sz / c.span - b4.z
                b4.moved = max(b4.moved, (ex * ex + ey * ey + ez * ez).squareRoot())
            }
        }
        hitBefore = b4
    }

    private func accumulateHit(_ s: MotionSample, jolt: Double, dt: Double) {
        if jolt > hitPeak { hitPeak = jolt }
        if jolt >= Tuning.armLevel { hitRing += dt }
        // 3. Change from the rest position, split into the chassis-normal part and the rest.
        let ex = s.x - rx, ey = s.y - ry, ez = s.z - rz
        hitE += ex * ex + ey * ey + ez * ez
        hitEz += ez * ez
    }

    private func judgeHit() {
        hitActive = false
        var h = Hit()
        h.t = hitOnset; h.peak = hitPeak; h.ring = hitRing; h.before = hitBefore
        h.z = hitE > 0 ? hitEz / hitE : 1
        h.place = h.z < Tuning.lidBelow ? .lid : .base
        let threshold = h.place == .lid ? lidThreshold : baseThreshold
        let floor = h.place == .lid ? lidFloor : baseFloor
        h.strength = h.peak / threshold
        guard h.peak >= Tuning.faintLevel else { return }                 // typing, trackpad: ignore

        // 4. A one-sample sensor glitch: ignore without touching an open group.
        guard h.ring >= Tuning.minRing else {
            if h.peak >= floor { log(h.t, "hit-", String(format: "too short to be a knock (%.0f ms); ", h.ring * 1000) + facts(h, first: false)) }
            return
        }

        // 4. Faint: not a knock. Inside a group it may be one we can't count, so it refuses
        //    the group unless a knock follows within 0.15 s (then it was a lead-in).
        let counts = h.peak >= floor && (h.place == .base || h.ring >= Tuning.minRingLid)
        guard counts else {
            if groupCount > 0 && pending == .none {
                pending = .faint; pendingHit = h; pendingUntil = h.t + Tuning.leadIn
            }
            return
        }

        // 4. A knock under T: wait 0.15 s in case it is the lead-in of a stronger one.
        if h.strength < 1 {
            if pending == .light {
                if h.strength > pendingHit.strength {           // same knock still building
                    let first = pendingHit
                    pendingHit = h; pendingHit.t = first.t; pendingHit.before = first.before
                }
            } else {
                pending = .light; pendingOpens = groupCount == 0; pendingHit = h
            }
            pendingUntil = h.t + Tuning.leadIn
            return
        }

        // A knock that reaches T. Anything waiting was its lead-in: the stillness that matters
        // is the one before the lead-in.
        var note = ""
        if pending == .light && pendingOpens {
            h.before = pendingHit.before
            if debugLog != nil { note = String(format: " (lead-in from %.3f)", pendingHit.t) }
        }
        pending = .none
        addKnock(h, note: note)
    }

    /// Nothing stronger followed the waiting hit within 0.15 s: it stands on its own.
    private func settlePending() {
        let h = pendingHit
        let kind = pending
        pending = .none
        switch kind {
        case .light:
            addKnock(h, note: "")
        case .faint:
            guard groupCount > 0 else { return }
            if groupRefusal == nil { groupRefusal = .faint(h.peak) }
            log(h.t, "hit-", "too faint to count, group refused; " + facts(h, first: false))
        case .none:
            break
        }
    }

    private func addKnock(_ h: Hit, note: String) {
        let first = groupCount == 0
        var chained = false
        if first {
            // Opens a group either way, so its followers stay with it.
            let refusal: Refusal?
            groupCount = 0; groupLid = 0; groupBase = 0; groupStrength = 0; groupGap = 0
            groupFirst = h.t
            if h.t - cleanLast <= Tuning.chainSpan {
                // 5. Right after a clean group: its ringing fills our window, so reuse its reading.
                chained = true
                refusal = nil
                preX = cleanPreX; preY = cleanPreY; preZ = cleanPreZ
            } else {
                if h.before.coverage < Tuning.minStillCoverage {
                    refusal = .noHistory(h.before.coverage)
                } else if h.before.moved > Tuning.maxMove {
                    refusal = .moving(h.before.moved)
                } else {
                    refusal = nil
                }
                preX = h.before.x; preY = h.before.y; preZ = h.before.z
            }
            groupRefusal = refusal
        } else {
            groupGap = h.t - groupLast
        }
        groupCount += 1
        if h.place == .lid { groupLid += 1 } else { groupBase += 1 }
        groupStrength = max(groupStrength, h.strength)
        groupLast = h.t
        postX = 0; postY = 0; postZ = 0; postSpan = 0
        sliceX = 0; sliceY = 0; sliceZ = 0; sliceSpan = 0; sliceMaxTilt = 0

        guard debugLog != nil else { return }
        let what = first ? "knock 1 \(h.place); " + (chained ? String(format: "still as of the group ending %.3f; ", cleanLast) : "")
                         : String(format: "knock %d %@, +%.3f s; ", groupCount, "\(h.place)", h.t - groupFirst)
        if let refusal = groupRefusal {
            log(h.t, "hit-", what + "group refused: " + refusal.describe() + "; " + facts(h, first: first) + note)
        } else {
            log(h.t, "hit+", what + facts(h, first: first) + note
                + (groupCount > Tuning.maxKnocks ? " (too many, group will be dropped)" : ""))
        }
    }

    /// 6. How long after the last knock the group stays open.
    private func allowedGap() -> Double {
        guard groupCount >= 2 else { return Tuning.maxGap }
        return min(Tuning.maxGap, max(Tuning.rhythmFloor, Tuning.rhythmRatio * groupGap))
    }

    private func finishGroup(at t: Double) -> KnockGesture? {
        let count = groupCount
        groupCount = 0
        let what = debugLog == nil ? "" : "group of \(count) from " + String(format: "%.3f", groupFirst)
        // 7. Tilt, measured for every group so the next one knows whether this one was clean.
        let settled = postSpan >= Tuning.minSettleSpan
        let tilt = settled ? max(sliceMaxTilt, Self.angleDeg(preX, preY, preZ, postX / postSpan, postY / postSpan, postZ / postSpan)) : 0
        if groupRefusal == nil && settled && tilt <= Tuning.maxTiltDeg {
            cleanLast = groupLast; cleanPreX = preX; cleanPreY = preY; cleanPreZ = preZ
        } else {
            cleanLast = -Double.infinity
        }
        if let refusal = groupRefusal {
            log(t, "drop", what + " (" + refusal.describe() + ")")
            return nil
        }
        guard count <= Tuning.maxKnocks, let pattern = KnockPattern(rawValue: count) else {
            log(t, "drop", what + " (more than \(Tuning.maxKnocks) knocks)")
            return nil
        }
        // 6. Most knocks decide the place; an even split has no right answer.
        guard groupLid != groupBase else {
            log(t, "drop", what + " (mixed: \(groupLid) lid, \(groupBase) base)")
            return nil
        }
        let place: KnockPlace = groupLid > groupBase ? .lid : .base
        // 4. The strongest knock must reach its place's threshold.
        guard groupStrength >= 1 else {
            log(t, "drop", what + String(format: " (too light: strongest knock %.2f of the threshold)", groupStrength))
            return nil
        }
        guard settled else {
            log(t, "drop", what + String(format: " (only %.2f s of data after)", postSpan))
            return nil
        }
        guard tilt <= Tuning.maxTiltDeg else {
            log(t, "drop", what + String(format: " (tilted %.2f° > %.2f°)", tilt, Tuning.maxTiltDeg))
            return nil
        }
        log(t, "fire", "\(pattern) \(place) " + what + String(format: ", last %.3f, tilt %.3f°", groupLast, tilt)
            + (groupLid > 0 && groupBase > 0 ? " (\(groupLid) lid, \(groupBase) base)" : ""))
        return KnockGesture(pattern: pattern, place: place)
    }

    // MARK: - Helpers

    private func facts(_ h: Hit, first: Bool) -> String {
        String(format: "peak %.4f (%.2f of T) z %.2f ring %.0fms", h.peak, h.strength, h.z, h.ring * 1000)
            + (first ? String(format: " moved %.1fmg buzz %.4f", h.before.moved * 1000, h.before.buzz) : "")
    }

    /// Angle between two vectors, stable for tiny angles.
    private static func angleDeg(_ ax: Double, _ ay: Double, _ az: Double,
                                 _ bx: Double, _ by: Double, _ bz: Double) -> Double {
        let cx = ay * bz - az * by, cy = az * bx - ax * bz, cz = ax * by - ay * bx
        let cross = (cx * cx + cy * cy + cz * cz).squareRoot()
        let dot = ax * bx + ay * by + az * bz
        return atan2(cross, dot) * 180 / .pi
    }

    private func log(_ t: Double, _ tag: String, _ text: @autoclosure () -> String) {
        guard let debugLog = debugLog else { return }
        debugLog(String(format: "%9.3f ", t) + tag + " " + text())
    }
}
