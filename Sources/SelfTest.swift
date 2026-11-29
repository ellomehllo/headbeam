import Foundation
import simd
import CoreMotion

enum CMDeviceMotionProbe {
    static func report() {
        let has = CMDeviceMotion.instancesRespond(to: #selector(getter: CMDeviceMotion.sensorLocation))
        print("INFO CMDeviceMotion.sensorLocation on this macOS: \(has ? "available" : "missing (readout skipped)")")
    }
}

/// Headless checks of the math, run with `HeadPointer --selftest`.
/// Uses a random starting heading so calibration has to be truly relative.
enum SelfTest {
    static func run() -> Bool {
        var ok = true
        func check(_ name: String, _ cond: Bool, _ detail: String = "") {
            print((cond ? "PASS " : "FAIL ") + name + (detail.isEmpty ? "" : "  (\(detail))"))
            if !cond { ok = false }
        }
        let proj = LaserProjection(halfWidth: 756, halfHeight: 491, edgeAngleDeg: 22)

        for trial in 0..<200 {
            let axis = simd_normalize(SIMD3<Double>(.random(in: -1...1), .random(in: -1...1), .random(in: -1...1)))
            let q0 = simd_quatd(axis: axis, degrees: .random(in: -180...180))
            let verbose = trial == 0

            // Looking where you calibrated -> centre.
            let c = proj.project(relativeRotation(current: q0, center: q0, order: .head))
            if verbose || abs(c.x) > 1e-6 || abs(c.y) > 1e-6 {
                check("identity -> centre", abs(c.x) < 1e-6 && abs(c.y) < 1e-6, "\(c.x), \(c.y)")
            }

            // Pure turn (about the head's own up axis) moves only X.
            let turn = q0 * simd_quatd(axis: HeadFrame.up, degrees: -15)
            let t = proj.project(relativeRotation(current: turn, center: q0, order: .head))
            if verbose || !(t.x > 100 && abs(t.y) < 1e-6) {
                check("turn right moves only X, rightward", t.x > 100 && abs(t.y) < 1e-6, "\(t.x), \(t.y)")
            }

            // Pure nod moves only Y.
            let nod = q0 * simd_quatd(axis: HeadFrame.right, degrees: 10)
            let n = proj.project(relativeRotation(current: nod, center: q0, order: .head))
            if verbose || !(n.y > 100 && abs(n.x) < 1e-6) {
                check("nod up moves only Y, upward", n.y > 100 && abs(n.x) < 1e-6, "\(n.x), \(n.y)")
            }

            // Roll (ear-to-shoulder tilt) doesn't move the laser at all.
            let roll = q0 * simd_quatd(axis: HeadFrame.forward, degrees: 20)
            let r = proj.project(relativeRotation(current: roll, center: q0, order: .head))
            if verbose || abs(r.x) > 1e-6 || abs(r.y) > 1e-6 {
                check("roll is ignored", abs(r.x) < 1e-6 && abs(r.y) < 1e-6, "\(r.x), \(r.y)")
            }

            // Nodding while turned stays vertical (no edge shear): same x before and after nod.
            let turned = q0 * simd_quatd(axis: HeadFrame.up, degrees: 18)
            let turnedNod = turned * simd_quatd(axis: HeadFrame.right, degrees: 8)
            let a = proj.project(relativeRotation(current: turned, center: q0, order: .head))
            let b = proj.project(relativeRotation(current: turnedNod, center: q0, order: .head))
            if verbose || !(b.y > a.y + 50) {
                check("nod while turned goes up", b.y > a.y + 50, "a=\(a), b=\(b)")
            }
        }

        // Edge angle reaches the edge exactly.
        let edge = proj.project(simd_quatd(axis: HeadFrame.up, degrees: -22))
        check("edge angle hits screen edge", abs(edge.x - 756) < 1e-6, "\(edge.x)")

        // Looking behind is pinned to an edge, not NaN/inf.
        let behind = proj.project(simd_quatd(axis: HeadFrame.up, degrees: -120))
        check("looking away is clamped", behind.x.isFinite && abs(behind.x) <= 756 && behind.clamped, "\(behind.x)")

        // One Euro: still + noise -> small jitter; fast ramp -> small lag.
        var f = OneEuroFilter(minCutoff: 1.5, beta: 0.05)
        var sq = 0.0, n = 0.0
        for i in 0..<500 {
            let v = f.filter(Double.random(in: -6...6), dt: 0.04)   // ±6 pt raw jitter (3.5 pt RMS) at 25 Hz
            if i > 50 { sq += v * v; n += 1 }
        }
        let rms = (sq / n).squareRoot()
        // Informational: the filter is lighter now; the stillness lock does the rest.
        print(String(format: "INFO filter alone: still-head jitter %.2f pt RMS (raw 3.5 pt)", rms))

        f.reset()
        var lag = 0.0
        for i in 0..<50 {
            let x = Double(i) * 0.04 * 1500   // 1500 pt/s head sweep
            let v = f.filter(x, dt: 0.04)
            if i == 49 { lag = x - v }
        }
        check("filter: fast sweep lag under 1 sample (60 pt)", lag < 60, String(format: "%.1f pt", lag))

        // Onset lag: how far behind 100 ms after a move starts, and on a slow drift.
        for speed in [150.0, 1500.0] {
            f.reset()
            _ = f.filter(0, dt: 0.04)
            var x = 0.0, v = 0.0
            for _ in 0..<3 { x += speed * 0.04; v = f.filter(x, dt: 0.04) }   // 120 ms in
            print(String(format: "INFO onset lag at %4.0f pt/s after 120 ms: %.1f pt (%.0f ms behind)", speed, x - v, (x - v) / speed * 1000))
        }

        // Prediction after a sudden stop: velocity from consecutive outputs must
        // drop to ~0 quickly, so the dot doesn't buzz past the stop point.
        f.reset()
        var prev = 0.0, x = 0.0
        var residual = 0.0
        for i in 0..<40 {
            if i < 20 { x += 1500 * 0.04 }
            let out = f.filter(x, dt: 0.04)
            let vel = (out - prev) / 0.04
            prev = out
            if i == 30 { residual = vel * 0.04 }   // overshoot one sample after 400 ms still
        }
        check("prediction settles after a stop", abs(residual) < 1, String(format: "%.2f pt", residual))
        PipelineTest.run(check)
        CMDeviceMotionProbe.report()

        print(ok ? "ALL PASSED" : "SOME CHECKS FAILED")
        return ok
    }
}


/// Deterministic noise so runs are comparable.
struct SeededNoise {
    var state: UInt64
    mutating func next(_ amp: Double) -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return (Double(state >> 11) / Double(1 << 53) * 2 - 1) * amp
    }
}

/// Whole pipeline as the app runs it: 25 Hz samples -> One Euro -> stillness
/// lock -> velocity -> display smoother at 120 Hz. Measures what you see.
enum PipelineTest {
    struct Config {
        var name: String; var minCutoff: Double; var beta: Double; var glide: Double
        var decelAware: Bool; var lockRadius: Double?
        var fromSensor: Bool        // predict from sensor time (covers Bluetooth delay)
        var leadCap: Double
        var gyro = false            // velocity + stillness from the gyro (AR/VR style)
    }
    // Measured on the user's AirPods 4: 50 Hz sensor, ~43 ms until a sample arrives.
    static let interval = 0.02, transport = 0.043

    static func simulate(_ c: Config, noise: Double, duration: Double, path: (Double) -> Double,
                         measure: (Double, Double, Double) -> Void) {
        var rng = SeededNoise(state: 42)
        var grng = SeededNoise(state: 7)
        let ppd = 66.0              // points per degree for the user's measured reach
        var f = OneEuroFilter(minCutoff: c.minCutoff, beta: c.beta)
        var lock = StillnessLock(radius: c.lockRadius ?? 0)
        var sm = DisplaySmoother()
        var target = 0.0, vel = 0.0, decel = 1.0, have = false
        var nextSensor = 0.0, lastSensor = 0.0, lastArrival = 0.0, t = 0.0
        let frame = 1.0 / 120
        while t < duration {
            while nextSensor + transport <= t {      // samples that have arrived by now
                // Gyro: true rate + measured-level noise (~9 pt/s at rest on AirPods 4).
                let gyroV = (path(nextSensor + 0.001) - path(nextSensor - 0.001)) / 0.002 + grng.next(15)
                var out = c.gyro
                    ? f.filter(path(nextSensor) + rng.next(noise), dt: interval, speed: abs(gyroV), floor: 0.35 * ppd, velocity: gyroV)
                    : f.filter(path(nextSensor) + rng.next(noise), dt: interval)
                if c.gyro { lock.stillSpeed = 0.7 * ppd; lock.releaseSpeed = 0.875 * ppd }
                var isLocked = false
                if c.lockRadius != nil {
                    out = lock.apply(x: out, y: 0, t: nextSensor, speed: c.gyro ? abs(gyroV) : 0).x
                    isLocked = lock.locked
                }
                if have {
                    let nv = c.gyro ? (isLocked ? 0 : gyroV) : (out - target) / interval
                    decel = c.decelAware && abs(vel) > 1 ? min(1, abs(nv) / abs(vel)) : 1
                    vel = nv
                }
                target = out; have = true
                lastSensor = nextSensor; lastArrival = nextSensor + transport
                nextSensor += interval
            }
            let age = c.fromSensor ? min(t - lastSensor, c.leadCap) : min(t - lastArrival, c.leadCap)
            sm.step(targetX: target, targetY: 0, vx: vel, vy: 0, decel: decel, age: age,
                    glide: c.glide, lead: true, dt: frame, halfW: 1e9, halfH: 1e9)
            measure(t, sm.x, path(t))
            t += frame
        }
    }

    static func run(_ check: (String, Bool, String) -> Void) {
        let old = Config(name: "build you tried", minCutoff: 1.5, beta: 0.05, glide: 0.014, decelAware: true, lockRadius: 4, fromSensor: true, leadCap: 0.05)
        let new = Config(name: "new", minCutoff: 0.3, beta: 0.15, glide: 0.014, decelAware: true, lockRadius: 4, fromSensor: true, leadCap: 0.05, gyro: true)

        for c in [old, new] {
            var row = "INFO \(c.name): lag behind your head (incl. 43 ms Bluetooth) at"
            for speed in [30.0, 100.0, 300.0, 800.0] {
                var lagSum = 0.0, n = 0.0
                simulate(c, noise: 0, duration: 3, path: { 20 + $0 * speed }) { t, x, truth in
                    if t > 2 { lagSum += truth - x; n += 1 }
                }
                let ms = lagSum / n / speed * 1000
                row += String(format: " %.0f pt/s = %.0f ms,", speed, ms)
                if c.name == "new" && speed == 100 { check("new: lag at 100 pt/s under 50 ms", ms < 50, String(format: "%.0f ms", ms)) }
            }
            // Start-of-move delay: time until the dot has moved 3 pt after the head starts at 150 pt/s.
            var startDelay = -1.0
            simulate(c, noise: 0.5, duration: 2, path: { $0 < 1 ? 0 : ($0 - 1) * 150 }) { t, x, _ in
                if startDelay < 0 && t > 1 && x > 3 { startDelay = t - 1 - 3.0 / 150 }
            }
            row += String(format: " start-of-move delay %.0f ms,", startDelay * 1000)
            var overshoot = 0.0
            let mj: (Double) -> Double = { t in
                let u = min(max(t / 0.4, 0), 1)
                return 400 * (10 * pow(u, 3) - 15 * pow(u, 4) + 6 * pow(u, 5))
            }
            simulate(c, noise: 0, duration: 1.5, path: mj) { _, x, _ in overshoot = max(overshoot, x - 400) }
            row += String(format: " overshoot %.1f pt", overshoot)
            print(row)
            if c.name == "new" {
                check("new: overshoot on a fast 400 pt head move under 12 pt", overshoot < 12, String(format: "%.1f pt", overshoot))
                for (noiseAmp, radius) in [(3.0, 4.0), (6.0, 6.0)] {
                    var cfg = c; cfg.lockRadius = radius
                    var mm = 0.0, pv = Double.nan
                    simulate(cfg, noise: noiseAmp, duration: 12, path: { _ in 0 }) { t, x, _ in
                        if t > 2 { if !pv.isNaN { mm = max(mm, abs(x - pv)) }; pv = x }
                    }
                    check(String(format: "new: dot frozen for 10 s (±%.0f pt noise, %.0f pt lock)", noiseAmp, radius), mm < 0.001, String(format: "largest frame move %.4f pt", mm))
                }
            }
        }

        for (label, cfg) in [("no lock", { var c = new; c.lockRadius = nil; return c }()),
                             ("lock 4 pt", new),
                             ("no lock, no filter", { var c = new; c.lockRadius = nil; c.minCutoff = 200; return c }())] {
            var startDelay = -1.0
            simulate(cfg, noise: 0, duration: 2, path: { $0 < 1 ? 0 : ($0 - 1) * 150 }) { t, x, _ in
                if startDelay < 0 && t > 1 && x > 3 { startDelay = t - 1 - 3.0 / 150 }
            }
            print(String(format: "INFO start-of-move delay breakdown, %@: %.0f ms", label, startDelay * 1000))
        }
        // Slow-aiming diagnosis: lag at 30 / 60 pt/s by stage.
        // Slow aiming must not be worse than the previous build (56 ms at 30 pt/s, noise-free).
        for speed in [30.0, 60.0] {
            var lagSum = 0.0, n = 0.0
            simulate(new, noise: 1, duration: 4, path: { 20 + $0 * speed }) { t, x, truth in
                if t > 2 { lagSum += truth - x; n += 1 }
            }
            let ms = lagSum / n / speed * 1000
            check(String(format: "slow aiming at %.0f pt/s: lag under 70 ms (with sensor noise)", speed), ms < 70, String(format: "%.0f ms", ms))
        }
        OneEuroFilter.softKnee = false
        var final = 0.0
        simulate(new, noise: 1, duration: 3, path: { $0 < 1.5 ? 0 : min(($0 - 1.5) * 60, 15) }) { _, x, _ in final = x }
        check("lock releases for a deliberate 15 pt move", abs(final - 15) < 4, String(format: "ended at %.1f pt", final))

        var prevX = Double.nan, biggest = 0.0
        simulate(new, noise: 0, duration: 3, path: { $0 < 1.5 ? 0 : ($0 - 1.5) * 40 }) { t, x, _ in
            if t > 1.4 && t < 2.2, !prevX.isNaN { biggest = max(biggest, abs(x - prevX)) }
            prevX = x
        }
        check("release has no visible jump on a slow 40 pt/s move", biggest < 2.5, String(format: "largest frame step %.2f pt", biggest))
    }
}
