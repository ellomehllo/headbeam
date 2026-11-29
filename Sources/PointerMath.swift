import Foundation
import simd

// MARK: - Head frame

/// Axes of the AirPods attitude frame, per CoreMotion's headphone conventions:
/// pitch (nod) is rotation about X, roll (tilt) about Y, yaw (turn) about Z.
/// So X runs ear to ear, Z runs up through the top of the head, and Y points
/// straight out of the face: that is the "laser" axis.
/// If a sign turns out reversed on real hardware, the Invert X / Invert Y
/// toggles fix it without touching this file.
enum HeadFrame {
    static let forward = SIMD3<Double>(0, 1, 0)
    static let right   = SIMD3<Double>(1, 0, 0)   // forward x up
    static let up      = SIMD3<Double>(0, 0, 1)
}

enum FrameOrder: String, CaseIterable, Identifiable {
    /// q_rel = q0^-1 * q : rotation expressed in the head's own frame at calibration.
    /// Correct when CoreMotion's quaternion maps head -> reference (the documented reading).
    case head
    /// q_rel = q * q0^-1 : the same delta expressed in the reference frame.
    /// Fallback in case the quaternion turns out to map the other way on hardware.
    case reference
    var id: String { rawValue }
    var label: String { self == .head ? "Head frame (default)" : "Reference frame" }
}

func relativeRotation(current q: simd_quatd, center q0: simd_quatd, order: FrameOrder) -> simd_quatd {
    switch order {
    case .head:      return (q0.inverse * q).normalized
    case .reference: return (q * q0.inverse).normalized
    }
}

// MARK: - Laser projection

/// The "forehead laser": rotate the forward axis by the head's rotation since
/// calibration, then intersect that ray with a virtual screen plane in front of
/// the head. This is a true perspective projection, so straight head sweeps stay
/// straight lines on screen and nothing bends or bunches up at the edges
/// (unlike mapping yaw/pitch angles linearly to pixels).
///
/// The plane distance is chosen so that turning `edgeAngleDeg` reaches the left
/// or right edge. Vertical uses the same distance (a real laser), times an
/// optional `verticalGain` because nodding has less comfortable range than turning.
struct LaserProjection {
    var halfWidth: Double            // points
    var halfHeight: Double           // points
    var edgeAngleDeg: Double         // head turn that reaches the side edge
    var verticalGain: Double = 1.0

    struct Hit { var x: Double; var y: Double; var clamped: Bool }

    /// Returns an offset from screen centre in points, +x right, +y up.
    func project(_ qRel: simd_quatd) -> Hit {
        let d = qRel.act(HeadFrame.forward)
        let along = simd_dot(d, HeadFrame.forward)
        let side  = simd_dot(d, HeadFrame.right)
        let lift  = simd_dot(d, HeadFrame.up)

        let distance = halfWidth / tan(edgeAngleDeg * .pi / 180)

        // Ray pointing sideways or behind the screen plane: pin to the edge in
        // the direction the head is pointing instead of letting tan() explode.
        if along < 0.05 {
            let n = max(hypot(side, lift), 1e-9)
            return Hit(x: side / n * halfWidth, y: lift / n * halfHeight, clamped: true)
        }

        var x = distance * side / along
        var y = distance * lift / along * verticalGain
        let clamped = abs(x) > halfWidth || abs(y) > halfHeight
        x = min(max(x, -halfWidth), halfWidth)
        y = min(max(y, -halfHeight), halfHeight)
        return Hit(x: x, y: y, clamped: clamped)
    }
}

// MARK: - One Euro filter

/// Casiez, Roussel & Vogel (CHI 2012). An adaptive low-pass filter: when the
/// signal is slow (head held still) the cutoff drops toward `minCutoff` and
/// sensor jitter is removed; when it is fast the cutoff rises with speed
/// (`beta`), so fast head turns are followed with little lag.
struct OneEuroFilter {
    var minCutoff: Double   // Hz. Lower = steadier at rest, more lag when slow
    var beta: Double        // speed coefficient. Higher = less lag when fast
    var derivativeCutoff: Double = 1.0

    private(set) var value: Double?
    private(set) var derivative: Double = 0

    init(minCutoff: Double, beta: Double) {
        self.minCutoff = minCutoff
        self.beta = beta
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2 * .pi * cutoff)
        return 1.0 / (1.0 + tau / dt)
    }

    mutating func reset() { value = nil; derivative = 0 }

    /// Gyro-driven variant (AR/VR style): the speed that opens the cutoff comes
    /// from the gyroscope, measured and instantaneous, instead of a differenced,
    /// delayed estimate. Below `floor` (gyro noise) the cutoff stays at
    /// `minCutoff`, so a still head gets heavy smoothing; the first sample of a
    /// real move raises it immediately.
    ///
    /// `velocity` (this axis, from the gyro) carries the estimate forward first,
    /// deadbanded by `floor` so gyro noise never moves a still dot; smoothing
    /// then only corrects the error. That removes the trailing lag a heavy
    /// low-pass filter has on slow, steady moves.
    static var softKnee = false   // diagnostics only (soft knee measured worse)
    mutating func filter(_ x: Double, dt rawDt: Double, speed: Double, floor: Double, velocity: Double = 0) -> Double {
        guard let prev = value else { value = x; return x }
        let dt = min(max(rawDt, 1.0 / 500), 0.25)
        let carry = speed > floor ? velocity * (Self.softKnee ? 1 - floor / speed : 1) * dt : 0
        let predicted = prev + carry
        let cutoff = minCutoff + beta * max(0, speed - floor)
        let out = predicted + Self.alpha(cutoff: cutoff, dt: dt) * (x - predicted)
        value = out
        return out
    }

    mutating func filter(_ x: Double, dt rawDt: Double) -> Double {
        guard let prev = value else { value = x; derivative = 0; return x }
        let dt = min(max(rawDt, 1.0 / 500), 0.25)
        let rawDerivative = (x - prev) / dt
        let aD = Self.alpha(cutoff: derivativeCutoff, dt: dt)
        derivative = derivative + aD * (rawDerivative - derivative)
        let cutoff = minCutoff + beta * abs(derivative)
        let a = Self.alpha(cutoff: cutoff, dt: dt)
        let out = prev + a * (x - prev)
        value = out
        return out
    }
}

// MARK: - Display smoother

/// Runs once per display frame (60/120 Hz) between ~25 Hz samples.
/// Extrapolates the filtered position along its velocity for the time since the
/// last sample (so motion is continuous instead of stepping at 25 Hz), then a
/// very short exponential glide rounds off the joins. The extrapolation fades
/// at low speed (still head: no noise amplification) and while decelerating
/// (`decel` < 1), so the dot doesn't run past where you stop.
struct DisplaySmoother {
    var x = 0.0, y = 0.0

    static func smoothstep(_ a: Double, _ b: Double, _ v: Double) -> Double {
        let t = min(max((v - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    mutating func snap(_ tx: Double, _ ty: Double) { x = tx; y = ty }

    mutating func step(targetX: Double, targetY: Double, vx: Double, vy: Double,
                       decel: Double, age: Double, glide: Double, lead: Bool, dt: Double,
                       halfW: Double, halfH: Double) {
        var gx = targetX, gy = targetY
        if lead {
            let k = age * decel * Self.smoothstep(8, 40, hypot(vx, vy))
            gx += vx * k; gy += vy * k
        }
        gx = min(max(gx, -halfW), halfW)
        gy = min(max(gy, -halfH), halfH)
        let a = 1 - exp(-dt / max(glide, 0.002))
        x += (gx - x) * a
        y += (gy - y) * a
    }
}

// MARK: - Stillness lock

/// Freezes the dot completely while the head is still. Once the filtered
/// position has stayed within 60% of `radius` for `hold` seconds, the output
/// pins to that spot and ignores everything smaller than `radius` (sensor noise,
/// breathing, micro-sway). Moving beyond `radius` releases it, and the gap
/// between the frozen spot and the live position is blended out over
/// `releaseTime` so the dot starts moving smoothly instead of jumping.
struct StillnessLock {
    var radius: Double            // points
    var hold: Double = 0.18       // seconds of stillness before locking
    var releaseTime: Double = 0.05
    private(set) var locked = false
    private var ax = 0.0, ay = 0.0, since = 0.0, started = false
    private var sx = 0.0, sy = 0.0, n = 0.0        // running mean of the still window
    private var ox = 0.0, oy = 0.0, lastT = 0.0    // release offset being blended out

    init(radius: Double) { self.radius = radius }

    mutating func reset() { locked = false; started = false; ox = 0; oy = 0 }

    private mutating func restartWindow(_ x: Double, _ y: Double, _ t: Double) {
        ax = x; ay = y; since = t; sx = x; sy = y; n = 1
    }

    /// Gyro thresholds in screen points/second (infinity = position-only lock).
    /// AR/VR-style: "still" vs "moving" is decided from the gyro rate, which
    /// reacts on the very first sample of a move instead of waiting for the
    /// position to drift past the radius.
    var stillSpeed = Double.infinity
    var releaseSpeed = Double.infinity

    mutating func apply(x: Double, y: Double, t: Double, speed: Double = 0) -> (x: Double, y: Double) {
        let dt = max(t - lastT, 0); lastT = t
        guard started else { restartWindow(x, y, t); started = true; return (x, y) }
        let d = hypot(x - ax, y - ay)
        let gyroLed = stillSpeed.isFinite
        if locked {
            // Gyro-led: freeze holds while the gyro says still; position only
            // acts as a wider safety net (2x radius) against slow hidden drift.
            // A slow but real move (position past the radius with the gyro above
            // its noise floor) also releases, so slow aiming never steps.
            let creeping = gyroLed && d > radius && speed > stillSpeed * 0.5
            if d <= (gyroLed ? radius * 2 : radius) && speed <= releaseSpeed && !creeping { return (ax, ay) }
            locked = false
            ox = ax - x; oy = ay - y          // start from where the dot was frozen
            restartWindow(x, y, t)
        } else if d > radius * 0.6 || speed > (gyroLed ? stillSpeed * 0.5 : stillSpeed) {
            // Gyro-led: only engage near the gyro noise floor, so slow aiming
            // never gets caught by the freeze.
            restartWindow(x, y, t)
        } else {
            sx += x; sy += y; n += 1
            if t - since >= (gyroLed ? 0.12 : hold) && hypot(ox, oy) < 0.5 {
                // Freeze at the average of the still window, not the last noisy sample.
                locked = true
                ax = sx / n + ox; ay = sy / n + oy
                ox = 0; oy = 0
                return (ax, ay)
            }
        }
        let k = exp(-dt / releaseTime)
        ox *= k; oy *= k
        return (x + ox, y + oy)
    }
}

// MARK: - Gyro helpers

/// Body-frame angular velocity (rad/s) that turns q0 into q1 over dt, for the
/// simulator (CoreMotion's rotationRate is also body-frame).
func bodyAngularVelocity(from q0: simd_quatd, to q1: simd_quatd, dt: Double) -> SIMD3<Double> {
    var d = q0.inverse * q1
    if d.real < 0 { d = simd_quatd(vector: -d.vector) }
    let angle = d.angle
    guard angle > 1e-9, dt > 0 else { return .zero }
    return d.axis * (angle / dt)
}

// MARK: - Helpers

extension simd_quatd {
    init(axis: SIMD3<Double>, degrees: Double) {
        self.init(angle: degrees * .pi / 180, axis: simd_normalize(axis))
    }
}

/// Yaw/pitch/roll in degrees of a relative rotation, for the live readout.
func readoutAngles(_ q: simd_quatd) -> (yaw: Double, pitch: Double, roll: Double) {
    let d = q.act(HeadFrame.forward)
    let yaw = atan2(-simd_dot(d, HeadFrame.right), simd_dot(d, HeadFrame.forward)) * 180 / .pi
    let pitch = asin(max(-1, min(1, simd_dot(d, HeadFrame.up)))) * 180 / .pi
    let r = q.act(HeadFrame.right)
    let roll = asin(max(-1, min(1, simd_dot(r, HeadFrame.up)))) * 180 / .pi
    return (yaw, pitch, roll)
}
