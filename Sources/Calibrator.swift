import Foundation
import QuartzCore

/// "Tune to me": a 35-second guided test that measures how *your* head moves
/// and sets the pointer from it.
///
///  1. Get ready  - look at the centre ring (then it recenters there)
///  2. Hold still - measures sensor noise + natural sway -> stillness lock size
///  3. Left/right - look naturally at rings near each edge (dot hidden)
///                  -> how far you turn to reach the edge, and which way is left
///  4. Up/down    - same for nodding -> vertical boost and up/down direction
///  5. Follow     - track a moving ring with the dot -> your typical speed and
///                  lag -> responsiveness (beta)
final class Calibrator: ObservableObject {
    enum Phase: Int, CaseIterable {
        case idle, getReady, still, leftRight, upDown, follow, done

        var duration: Double {
            switch self {
            case .getReady: return 3
            case .still: return 5
            case .leftRight, .upDown: return 8
            case .follow: return 10
            default: return 0
            }
        }

        var instruction: String {
            switch self {
            case .idle, .done: return ""
            case .getReady: return "Sit comfortably and look at the ring"
            case .still: return "Hold completely still"
            case .leftRight: return "Look at each ring as it appears"
            case .upDown: return "Look at each ring as it appears"
            case .follow: return "Keep the dot on the moving ring"
            }
        }

        var step: Int { rawValue }   // 1...5 while running
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var summary: [String] = []
    @Published private(set) var failed: String?

    /// Ring position for the overlay, normalised to -1...1 of the half screen. nil = no ring.
    private(set) var ring: CGPoint?
    var instruction: String { phase.instruction }

    private unowned let engine: PointerEngine
    private var timer: Timer?
    private var phaseStart: CFTimeInterval = 0

    private struct Rec { var t: Double; var ringX: Double; var ringY: Double; var s: PointerEngine.Sample }
    private var recs: [Phase: [Rec]] = [:]
    private var savedPrediction = true

    private let edgeFraction = 0.85     // horizontal rings sit at 85% of the way to the edge
    private let vertFraction = 0.80

    init(engine: PointerEngine) { self.engine = engine }

    var running: Bool { phase != .idle && phase != .done }

    func start() {
        guard engine.status.isLive else {
            failed = "Connect your AirPods first (or turn on the simulated head)."
            return
        }
        failed = nil
        summary = []
        recs = [:]
        engine.paused = false
        engine.sampleObserver = { [weak self] s in self?.record(s) }
        enter(.getReady)
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func cancel() {
        finish()
        phase = .idle
    }

    private func finish() {
        saveRecording()
        timer?.invalidate(); timer = nil
        engine.sampleObserver = nil
        engine.hideDot = false
        ring = nil
    }

    private func enter(_ p: Phase) {
        phase = p
        phaseStart = CACurrentMediaTime()
        // Dot hidden while measuring natural head movement, so you don't chase it.
        engine.hideDot = (p == .getReady || p == .still || p == .leftRight || p == .upDown)
        engine.stillLockSuspended = (p == .follow)   // measure the raw filter, not the lock
    }

    private func elapsed() -> Double { CACurrentMediaTime() - phaseStart }

    private func tick() {
        let e = elapsed()
        progress = min(1, e / max(phase.duration, 0.001))
        ring = ringPosition(phase, e)
        if e >= phase.duration { advance() }
    }

    private func ringPosition(_ p: Phase, _ e: Double) -> CGPoint? {
        switch p {
        case .getReady, .still: return .zero
        case .leftRight:
            let i = Int(e / 2)                              // 2 s per ring: L, R, L, R
            return CGPoint(x: i % 2 == 0 ? -edgeFraction : edgeFraction, y: 0)
        case .upDown:
            let i = Int(e / 2)                              // T, B, T, B
            return CGPoint(x: 0, y: i % 2 == 0 ? vertFraction : -vertFraction)
        case .follow:
            // Smooth figure-eight, slow at first then quicker.
            let ph = 2 * .pi * (e / 6 + e * e / 400)
            return CGPoint(x: 0.65 * sin(ph), y: 0.45 * sin(2 * ph))
        default: return nil
        }
    }

    private func record(_ s: PointerEngine.Sample) {
        guard running, let r = ring else { return }
        recs[phase, default: []].append(Rec(t: elapsed(), ringX: r.x, ringY: r.y, s: s))
    }

    private func advance() {
        switch phase {
        case .getReady:
            engine.recenter()        // you're looking at the centre ring now
            enter(.still)
        case .still: enter(.leftRight)
        case .leftRight: enter(.upDown)
        case .upDown:
            applyRange()             // so the follow step already uses your reach
            if failed != nil { finish(); phase = .done; return }
            enter(.follow)
        case .follow:
            applyFollowAndStillness()
            finish()
            phase = .done
        default: break
        }
    }

    /// Writes every sample of the test to logs/tune-<time>.csv for offline replay.
    private func saveRecording() {
        guard !recs.isEmpty else { return }
        let dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("../../../../logs").standardized
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        var csv = "phase,t,ringX,ringY,sensor,yaw,pitch,rawX,rawY,filtX,filtY,gyroDegPerSec\n"
        for p in Phase.allCases {
            for r in recs[p] ?? [] {
                csv += String(format: "%d,%.4f,%.3f,%.3f,%.4f,%.3f,%.3f,%.2f,%.2f,%.2f,%.2f,%.3f\n", p.rawValue, r.t, r.ringX, r.ringY,
                              r.s.time, r.s.yaw, r.s.pitch, r.s.rawX, r.s.rawY, r.s.filteredX, r.s.filteredY, r.s.gyroSpeedDeg)
            }
        }
        try? csv.write(to: dir.appendingPathComponent("tune-\(f.string(from: Date())).csv"), atomically: true, encoding: .utf8)
    }

    // MARK: Analysis

    private static func median(_ a: [Double]) -> Double {
        guard !a.isEmpty else { return 0 }
        let s = a.sorted(); return s[s.count / 2]
    }
    private static func percentile(_ a: [Double], _ p: Double) -> Double {
        guard !a.isEmpty else { return 0 }
        let s = a.sorted(); return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
    }

    private var lines: [String] = []

    private func applyRange() {
        lines = []
        let lr = (recs[.leftRight] ?? []).filter { $0.t.truncatingRemainder(dividingBy: 2) > 0.9 }   // settled
        let ud = (recs[.upDown] ?? []).filter { $0.t.truncatingRemainder(dividingBy: 2) > 0.9 }
        let yawLeft = Self.median(lr.filter { $0.ringX < 0 }.map { $0.s.yaw })
        let yawRight = Self.median(lr.filter { $0.ringX > 0 }.map { $0.s.yaw })
        let pitchUp = Self.median(ud.filter { $0.ringY > 0 }.map { $0.s.pitch })
        let pitchDown = Self.median(ud.filter { $0.ringY < 0 }.map { $0.s.pitch })

        let yawReach = abs(yawLeft - yawRight) / 2
        let pitchReach = abs(pitchUp - pitchDown) / 2
        guard yawReach > 2, pitchReach > 1 else {
            failed = String(format: "Barely any head movement detected (%.1f° side to side, %.1f° up and down). Turn your head toward the rings a little, not just your eyes, then try again.", yawReach * 2, pitchReach * 2)
            return
        }

        // Direction: +yaw should mean turning left, +pitch looking up. If the
        // AirPods report the other way, flip the axis.
        engine.invertX = yawLeft < yawRight
        engine.invertY = pitchUp < pitchDown

        // Reach: the turn you naturally make to look at a ring 85% of the way
        // to the edge should put the dot on that ring.
        let rad = Double.pi / 180
        let edge = atan(tan(yawReach * rad) / edgeFraction) / rad
        engine.edgeAngle = min(max(edge, 6), 45)
        let distance = engine.screenHalfSize.width / tan(engine.edgeAngle * rad)
        let gain = vertFraction * engine.screenHalfSize.height / (distance * tan(pitchReach * rad))
        engine.verticalGain = min(max(gain, 0.6), 3)

        lines.append(String(format: "Reach: you turn about %.0f° to look near the edge, so the edge is now %.0f° away.", yawReach, engine.edgeAngle))
        lines.append(String(format: "Nod: about %.0f° up or down, vertical boost %.2fx.", pitchReach, engine.verticalGain))
        lines.append("Direction: left/right " + (engine.invertX ? "inverted" : "normal") + ", up/down " + (engine.invertY ? "inverted" : "normal") + ".")
    }

    private func applyFollowAndStillness() {
        // Stillness: short-term wobble (sensor noise + micro-sway) when you hold
        // still. Slow drift over the 5 s is removed with a 1 s moving average,
        // since the lock only has to hide what happens within a fraction of a second.
        let still = (recs[.still] ?? []).filter { $0.t > 0.8 }
        if still.count > 20 {
            let ys = still.map { $0.s.yaw }, ps = still.map { $0.s.pitch }
            func smooth(_ a: [Double]) -> [Double] {
                a.indices.map { i in let lo = max(0, i - 1), hi = min(a.count - 1, i + 1); return a[lo...hi].reduce(0, +) / Double(hi - lo + 1) }
            }
            func trend(_ a: [Double]) -> [Double] {
                a.indices.map { i in let lo = max(0, i - 12), hi = min(a.count - 1, i + 12); return a[lo...hi].reduce(0, +) / Double(hi - lo + 1) }
            }
            let sy = smooth(ys), sp = smooth(ps), ty = trend(ys), tp = trend(ps)
            let dev = sy.indices.map { hypot(sy[$0] - ty[$0], sp[$0] - tp[$0]) }
            let wander = Self.percentile(dev, 0.95)
            engine.stillRadiusDeg = min(max(wander * 1.25, 0.03), 0.2)
            // Gyro: how fast your head turns while you hold still (noise + sway).
            let rates = still.map { $0.s.gyroSpeedDeg }
            engine.stillSpeedDeg = min(max(Self.percentile(rates, 0.95) * 1.3, 0.3), 2)
            engine.stillLock = true
            lines.insert(String(format: "Stillness: your head wanders about %.2f° when still, so the dot now freezes until you move more than %.1f pt.",
                                wander, min(engine.stillRadiusDeg * engine.pointsPerDegree, PointerEngine.maxLockPoints)), at: 0)
            lines.insert(String(format: "Gyro: when still your head turns under %.2f°/s; the dot freezes below about half that and unfreezes on the first update above %.2f°/s.",
                                engine.stillSpeedDeg, engine.stillSpeedDeg * 1.25), at: 1)
        }

        // Follow: typical head speed and lags, from cross-correlation.
        let fol = (recs[.follow] ?? []).filter { $0.t > 1.5 }
        guard fol.count > 50 else { summary = lines; return }
        let hw = engine.screenHalfSize.width, hh = engine.screenHalfSize.height
        let ringXs = fol.map { $0.ringX * hw }, ringYs = fol.map { $0.ringY * hh }
        let rawX = fol.map { $0.s.rawX }, rawY = fol.map { $0.s.rawY }
        let filX = fol.map { $0.s.filteredX }, filY = fol.map { $0.s.filteredY }
        let dt = (fol.last!.s.time - fol.first!.s.time) / Double(fol.count - 1)

        var speeds: [Double] = []
        for i in 1..<fol.count { speeds.append(hypot(rawX[i] - rawX[i - 1], rawY[i] - rawY[i - 1]) / dt) }
        let typical = Self.median(speeds)

        let headLag = Self.lag(from: ringXs, ringYs, to: rawX, rawY, dt: dt)
        let filterLag = Self.lag(from: rawX, rawY, to: filX, filY, dt: dt)

        // Choose beta so that at your typical speed the filter lags ~20 ms:
        // One Euro lag ~ 1 / (2*pi*(minCutoff + beta*speed)).
        let wantCutoff = 1 / (2 * .pi * 0.020)
        // Never go below the default: the stillness lock now handles jitter, so a
        // lower beta would only add lag on slow, careful moves.
        let beta = (wantCutoff - engine.minCutoff) / max(typical, 50)
        engine.beta = min(max(beta, 0.15), 0.3)

        let filterText = filterLag < 0.02 ? "under 20 ms" : String(format: "about %.0f ms", filterLag * 1000)
        lines.append(String(format: "Following: your head trails the target by about %.0f ms (eyes, neck and Bluetooth together); smoothing adds ", headLag * 1000) + filterText + ".")
        lines.append(String(format: "Your typical speed is %.0f pt/s, so responsiveness is now %.3f.", typical, engine.beta))
        summary = lines
    }

    /// Delay (seconds) that best aligns `b` to `a`, by cross-correlation with a
    /// parabolic refinement around the peak. Positive = b trails a.
    private static func lag(from ax: [Double], _ ay: [Double], to bx: [Double], _ by: [Double], dt: Double) -> Double {
        let n = ax.count
        let maxShift = min(n / 3, Int(0.6 / dt))
        func score(_ k: Int) -> Double {
            var s = 0.0
            for i in 0..<(n - k) { s -= (bx[i + k] - ax[i]) * (bx[i + k] - ax[i]) + (by[i + k] - ay[i]) * (by[i + k] - ay[i]) }
            return s / Double(n - k)
        }
        let scores = (0...max(maxShift, 0)).map(score)
        guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }) else { return 0 }
        var k = Double(best)
        if best > 0 && best < scores.count - 1 {
            let l = scores[best - 1], c = scores[best], r = scores[best + 1]
            let den = l - 2 * c + r
            if den != 0 { k += 0.5 * (l - r) / den }
        }
        return k * dt
    }
}
