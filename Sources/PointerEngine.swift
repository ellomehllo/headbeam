import AppKit
import CoreMotion
import QuartzCore
import simd

/// Owns the AirPods motion stream, calibration, projection and filtering.
/// Everything runs on the main thread: motion updates are delivered to the
/// main queue at ~25 Hz, which is cheap.
final class PointerEngine: NSObject, ObservableObject, CMHeadphoneMotionManagerDelegate {

    enum Status: Equatable {
        case unsupported
        case waitingForPermission
        case denied
        case waitingForAirPods
        case noData           // connected, but no samples for a while
        case tracking
        case paused
        case simulated

        var title: String {
            switch self {
            case .unsupported: return "Head tracking not available"
            case .waitingForPermission: return "Waiting for Motion permission"
            case .denied: return "Motion access denied"
            case .waitingForAirPods: return "Waiting for AirPods"
            case .noData: return "AirPods connected, no motion data"
            case .tracking: return "Tracking"
            case .paused: return "Paused"
            case .simulated: return "Simulated head (demo)"
            }
        }

        var detail: String {
            switch self {
            case .unsupported:
                return "This Mac or macOS version can't read headphone motion. Requires macOS 14 or later."
            case .waitingForPermission:
                return "Allow access to Motion & Fitness when macOS asks."
            case .denied:
                return "Turn on HeadPointer in System Settings > Privacy & Security > Motion & Fitness, then reopen the app."
            case .waitingForAirPods:
                return "Put both AirPods in and make sure they're connected to this Mac (not your iPhone)."
            case .noData:
                return "Check both AirPods are in your ears. If they switched to another device, reconnect them to this Mac."
            case .tracking:
                return "Look at the centre of the screen and press Control-Option-C to recenter."
            case .paused:
                return "Press Control-Option-P to resume."
            case .simulated:
                return "Synthetic head motion drives the full pipeline, for testing without AirPods."
            }
        }

        var isLive: Bool { self == .tracking || self == .simulated }
    }

    // MARK: Published state

    @Published private(set) var status: Status = .waitingForAirPods
    @Published private(set) var readout = (yaw: 0.0, pitch: 0.0, roll: 0.0)
    @Published private(set) var sampleHz: Double = 0
    @Published private(set) var recenterCountdown: Int = 0
    @Published private(set) var sensorSide: String = "-"
    /// CoreMotion's own absolute yaw/pitch/roll, to check which motion maps to which axis.
    @Published private(set) var appleAngles = (yaw: 0.0, pitch: 0.0, roll: 0.0)

    // MARK: Settings (persisted)

    @Published var edgeAngle: Double = 22 { didSet { save() } }
    @Published var verticalGain: Double = 1.25 { didSet { save() } }
    @Published var minCutoff: Double = 0.3 { didSet { save(); applyFilterParams() } }
    @Published var beta: Double = 0.15 { didSet { save(); applyFilterParams() } }
    @Published var invertX: Bool = false { didSet { save() } }
    @Published var invertY: Bool = false { didSet { save() } }
    @Published var frameOrder: FrameOrder = .head { didSet { save(); filterX.reset(); filterY.reset() } }
    @Published var prediction: Bool = true { didSet { save() } }
    @Published var driveCursor: Bool = false { didSet { save() } }
    @Published var dotSize: Double = 12 { didSet { save() } }
    /// Display-rate glide time constant (seconds).
    @Published var glide: Double = 0.014 { didSet { save() } }
    /// How far ahead (seconds) to predict, covering Bluetooth delay + time since the sample.
    @Published var latencyComp: Double = 0.05 { didSet { save() } }
    @Published var simulate: Bool = false { didSet { simulationChanged() } }
    @Published var paused: Bool = false { didSet { refreshStatus() } }
    /// Head turning slower than this (deg/s, from the gyro) counts as "still".
    @Published var stillSpeedDeg: Double = 0.7 { didSet { save() } }
    /// Which rotationRate convention matches the attitude (learned live; see gyroVelocity).
    @Published private(set) var gyroMode = 0
    /// Freeze the dot when the head is still.
    @Published var stillLock: Bool = true { didSet { save(); lock.reset() } }
    /// Head movement (degrees) ignored while locked. Set by the tuning test.
    @Published var stillRadiusDeg: Double = 0.12 { didSet { save() } }
    /// Hidden during parts of the tuning test so you don't chase it.
    var hideDot = false
    /// The tuning test turns the lock off briefly to measure the filter itself.
    var stillLockSuspended = false
    /// When set (during the tuning test), the simulated head looks where a person
    /// would: at this point, normalised -1...1, with human-like lag and sway.
    var simulatedGaze: (() -> CGPoint?)?
    private var simYaw = 0.0, simPitch = 0.0

    struct Sample {
        var time: Double
        var yaw: Double, pitch: Double        // degrees, relative to centre (+yaw = left, +pitch = up)
        var rawX: Double, rawY: Double        // projected, before filtering (points from centre)
        var filteredX: Double, filteredY: Double
        var gyroSpeedDeg: Double = 0          // head turn rate from the gyro, deg/s
    }
    /// Called for every motion sample; used by the tuning test.
    var sampleObserver: ((Sample) -> Void)?
    private(set) var locked = false

    /// Points on screen per degree of head turn near the centre, for the current reach.
    var pointsPerDegree: Double {
        screenHalfSize.width / tan(edgeAngle * .pi / 180) * .pi / 180
    }

    // MARK: Output read by the overlay every display frame

    /// Filtered target, offset from screen centre in points (+y up).
    private(set) var target = CGPoint.zero
    /// Filtered velocity in points/second, for short extrapolation between samples.
    private(set) var velocity = CGVector.zero
    /// CACurrentMediaTime() when the last sample was received.
    private(set) var lastReceipt: CFTimeInterval = 0
    /// Sensor timestamp of the last sample (same clock as CACurrentMediaTime).
    /// Measured on AirPods 4: samples arrive ~43 ms after the sensor took them.
    private(set) var lastSensorTime: CFTimeInterval = 0
    private(set) var hasTarget = false
    /// < 1 while the head is slowing down; scales the between-sample extrapolation.
    private(set) var decel = 1.0
    private(set) var averageInterval: Double = 1.0 / 25

    var screenHalfSize = CGSize(width: 800, height: 500)

    // MARK: Private

    private let manager = CMHeadphoneMotionManager()
    private var center: simd_quatd?
    private var latest: simd_quatd?
    private var lastTimestamp: TimeInterval?
    private var filterX = OneEuroFilter(minCutoff: 0.5, beta: 0.01)
    private var filterY = OneEuroFilter(minCutoff: 0.5, beta: 0.01)
    private var lock = StillnessLock(radius: 4)
    private var gyroScores = [Double](repeating: 0, count: 4)
    private var prevRaw: CGPoint?
    private var simPrevQ: simd_quatd?
    /// --log: CSV of every sample to logs/, for measuring the real stream.
    private lazy var logHandle: FileHandle? = {
        guard CommandLine.arguments.contains("--log") else { return nil }
        let dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("../../../../logs").standardized
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("samples.csv")
        FileManager.default.createFile(atPath: url.path, contents: Data("receipt,sensor,yaw,pitch,rawX,rawY,filtX,filtY,outX,outY,locked,gvx,gvy,fdvx,fdvy,gyroMode,s0,s1,s2,s3\n".utf8))
        return try? FileHandle(forWritingTo: url).then { $0.seekToEndOfFile() }
    }()
    static let maxLockPoints = 4.0
    static let maxStillPointsPerSec = 60.0
    private var connected = false
    private var motionStarted = false
    private var watchdog: Timer?
    private var countdownTimer: Timer?
    private var simTimer: Timer?
    private var simStart: CFTimeInterval = 0
    private var lastReadoutPublish: CFTimeInterval = 0
    private var loading = true
    private let defaults = UserDefaults.standard

    override init() {
        super.init()
        load()
        manager.delegate = self
        applyFilterParams()
        watchdog = Self.commonTimer(0.25) { [weak self] _ in self?.refreshStatus() }
    }

    // MARK: Lifecycle

    func start() {
        guard manager.isDeviceMotionAvailable else { refreshStatus(); return }
        manager.startConnectionStatusUpdates()
        startMotion()
        refreshStatus()
    }

    private func startMotion() {
        guard !motionStarted else { return }
        // The first call triggers the macOS Motion & Fitness permission prompt.
        motionStarted = true
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            guard let self else { return }
            if error != nil { self.refreshStatus() }
            guard let motion, !self.simulate else { return }
            self.connected = true
            if motion.responds(to: #selector(getter: CMDeviceMotion.sensorLocation)) {
                self.sensorSide = Self.sideName(motion.sensorLocation)
            }
            let a = motion.attitude
            self.appleAngles = (a.yaw * 180 / .pi, a.pitch * 180 / .pi, a.roll * 180 / .pi)
            let q = a.quaternion
            let r = motion.rotationRate       // bias-corrected gyro, rad/s, body frame
            self.ingest(simd_quatd(ix: q.x, iy: q.y, iz: q.z, r: q.w), omega: SIMD3(r.x, r.y, r.z),
                        timestamp: motion.timestamp)
        }
    }

    // Delegate callbacks aren't guaranteed to be on the main thread.
    func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) {
        DispatchQueue.main.async { [self] in
            connected = true
            // Fresh connection or AirPods back in: take a rough centre from the
            // first sample, then a proper one after 3 s (time to seat the buds
            // and look at the ring in the middle of the screen).
            center = nil
            resetFilters()
            recenterAfterCountdown()
            refreshStatus()
        }
    }

    func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        DispatchQueue.main.async { [self] in
            connected = false
            hasTarget = false
            resetFilters()
            refreshStatus()
        }
    }

    private static func sideName(_ loc: CMDeviceMotion.SensorLocation) -> String {
        switch loc {
        case .headphoneLeft: return "Left bud"
        case .headphoneRight: return "Right bud"
        default: return "Default"
        }
    }

    // MARK: Sample pipeline

    private func ingest(_ q: simd_quatd, omega: SIMD3<Double>, timestamp: TimeInterval) {
        let now = CACurrentMediaTime()
        latest = q
        if center == nil { center = q }   // auto-calibrate on first sample

        let dt: Double
        if let last = lastTimestamp, timestamp > last { dt = timestamp - last } else { dt = averageInterval }
        lastTimestamp = timestamp
        lastSensorTime = timestamp
        averageInterval += (min(dt, 0.2) - averageInterval) * 0.05
        lastReceipt = now

        guard let center else { return }
        let rel = relativeRotation(current: q, center: center, order: frameOrder)

        let angles = readoutAngles(rel)
        if now - lastReadoutPublish > 0.1 {
            lastReadoutPublish = now
            readout = angles
            sampleHz = 1 / averageInterval
        }

        guard !paused else { return }

        let proj = LaserProjection(halfWidth: screenHalfSize.width,
                                   halfHeight: screenHalfSize.height,
                                   edgeAngleDeg: edgeAngle,
                                   verticalGain: verticalGain)
        let hit = proj.project(rel)
        let rawX = invertX ? -hit.x : hit.x
        let rawY = invertY ? -hit.y : hit.y

        // AR/VR-style: the gyro gives the head's angular rate directly (no
        // differencing lag or noise). It drives prediction to display time and
        // the still/moving decision; position itself stays on the One Euro filter,
        // which measured steadier than integrating the gyro on real AirPods 4 data.
        let candidates = gyroVelocities(q: q, center: center, omega: omega, proj: proj, base: hit)
        let fd = prevRaw.map { CGVector(dx: (rawX - $0.x) / dt, dy: (rawY - $0.y) / dt) } ?? .zero
        prevRaw = CGPoint(x: rawX, y: rawY)
        learnGyroMode(candidates, fd)
        let gv = candidates[gyroMode]
        let gyroSpeed = hypot(gv.dx, gv.dy)
        let ppd = pointsPerDegree
        // Thresholds capped in screen points so a noisy stillness measurement
        // can never turn into a big dead zone at a short reach.
        let stillPts = min(stillSpeedDeg * ppd, Self.maxStillPointsPerSec)
        let floor = stillPts * 0.5                     // gyro noise floor, points/s
        let fused = (x: filterX.filter(rawX, dt: dt, speed: gyroSpeed, floor: floor, velocity: gv.dx),
                     y: filterY.filter(rawY, dt: dt, speed: gyroSpeed, floor: floor, velocity: gv.dy))

        sampleObserver?(Sample(time: timestamp, yaw: angles.yaw, pitch: angles.pitch,
                               rawX: rawX, rawY: rawY, filteredX: fused.x, filteredY: fused.y,
                               gyroSpeedDeg: gyroSpeed / ppd))
        var fx = fused.x, fy = fused.y
        if stillLock && !stillLockSuspended {
            // Capped in screen points too: with a short reach, a big angle would
            // make a sticky zone the size of a button.
            lock.radius = min(max(stillRadiusDeg * ppd, 0.5), Self.maxLockPoints)
            lock.stillSpeed = stillPts
            lock.releaseSpeed = stillPts * 1.25
            (fx, fy) = lock.apply(x: fused.x, y: fused.y, t: timestamp, speed: gyroSpeed)
            locked = lock.locked
        } else { locked = false }
        if hasTarget && !locked {
            let prevSpeed = hypot(velocity.dx, velocity.dy)
            decel = prevSpeed > 1 ? min(1, gyroSpeed / prevSpeed) : 1
            velocity = gv
        } else { velocity = .zero; decel = 1 }
        target = CGPoint(x: fx, y: fy)
        hasTarget = true
        if let h = logHandle {
            let line = String(format: "%.4f,%.4f,%.3f,%.3f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%d,%.1f,%.1f,%.1f,%.1f,%d,%.2f,%.2f,%.2f,%.2f\n",
                              ProcessInfo.processInfo.systemUptime, timestamp, angles.yaw, angles.pitch,
                              rawX, rawY, fused.x, fused.y, fx, fy, locked ? 1 : 0,
                              gv.dx, gv.dy, fd.dx, fd.dy, gyroMode,
                              gyroScores[0], gyroScores[1], gyroScores[2], gyroScores[3])
            h.write(Data(line.utf8))
        }
        if status != .tracking && status != .simulated { refreshStatus() }
    }

    /// Screen velocity (points/s) implied by the gyro, by projecting a tiny step
    /// of rotation. Four conventions (body/world frame x sign) are computed; the
    /// one that agrees with the actual position changes is used. CoreMotion's
    /// documented convention is index 0, but this keeps it correct either way.
    private func gyroVelocities(q: simd_quatd, center: simd_quatd, omega: SIMD3<Double>,
                                proj: LaserProjection, base: LaserProjection.Hit) -> [CGVector] {
        let w = simd_length(omega)
        guard w > 1e-6 else { return Array(repeating: .zero, count: 4) }
        let eps = 0.004
        let axis = omega / w
        return [(false, 1.0), (false, -1.0), (true, 1.0), (true, -1.0)].map { left, sign in
            let dq = simd_quatd(angle: w * eps * sign, axis: axis)
            let q2 = left ? dq * q : q * dq
            let h = proj.project(relativeRotation(current: q2, center: center, order: frameOrder))
            var vx = (h.x - base.x) / eps, vy = (h.y - base.y) / eps
            if invertX { vx = -vx }
            if invertY { vy = -vy }
            return CGVector(dx: vx, dy: vy)
        }
    }

    private func learnGyroMode(_ c: [CGVector], _ fd: CGVector) {
        let fdSpeed = hypot(fd.dx, fd.dy)
        guard fdSpeed > 40 else { return }             // only learn from clear movement
        for i in 0..<4 {
            let cs = hypot(c[i].dx, c[i].dy)
            let cos = (c[i].dx * fd.dx + c[i].dy * fd.dy) / (cs * fdSpeed + 1e-9)
            gyroScores[i] = gyroScores[i] * 0.98 + cos
        }
        if let best = gyroScores.indices.max(by: { gyroScores[$0] < gyroScores[$1] }),
           best != gyroMode, gyroScores[best] > gyroScores[gyroMode] + 3 {
            gyroMode = best
        }
    }

    private func resetFilters() {
        filterX.reset(); filterY.reset(); lock.reset(); prevRaw = nil
        lastTimestamp = nil
        velocity = .zero
    }

    private func applyFilterParams() {
        filterX.minCutoff = minCutoff; filterY.minCutoff = minCutoff
        filterX.beta = beta; filterY.beta = beta
    }

    // MARK: Calibration

    /// Treat the current head pose as "looking at the centre of the screen".
    func recenter() {
        countdownTimer?.invalidate()
        recenterCountdown = 0
        guard let latest else { return }
        center = latest
        resetFilters()
        target = .zero
        hasTarget = false
    }

    /// For the on-screen button: gives you time to look away from the panel.
    func recenterAfterCountdown(seconds: Int = 3) {
        countdownTimer?.invalidate()
        recenterCountdown = seconds
        countdownTimer = Self.commonTimer(1) { [weak self] t in
            guard let self else { t.invalidate(); return }
            self.recenterCountdown -= 1
            if self.recenterCountdown <= 0 { t.invalidate(); self.recenter() }
        }
    }

    // MARK: Status

    var isStale: Bool { CACurrentMediaTime() - lastReceipt > 0.6 }

    private var lastRestart: CFTimeInterval = 0

    /// Headphone motion sometimes stalls (AirPods connected, nothing arriving).
    /// Restart the stream every 4 s while that lasts.
    private func recoverIfStalled() {
        guard motionStarted, !simulate, isStale,
              CMHeadphoneMotionManager.authorizationStatus() == .authorized else { return }
        let now = CACurrentMediaTime()
        guard now - lastRestart > 4 else { return }
        lastRestart = now
        manager.stopDeviceMotionUpdates()
        manager.stopConnectionStatusUpdates()
        motionStarted = false
        manager.startConnectionStatusUpdates()
        startMotion()
    }

    func refreshStatus() {
        recoverIfStalled()
        let next: Status
        if simulate {
            next = paused ? .paused : .simulated
        } else if !manager.isDeviceMotionAvailable {
            next = .unsupported
        } else {
            switch CMHeadphoneMotionManager.authorizationStatus() {
            case .denied, .restricted:
                next = .denied
            case .notDetermined:
                next = .waitingForPermission
            default:
                if paused { next = .paused }
                else if !connected && isStale { next = .waitingForAirPods }
                else if isStale { next = .noData }
                else { next = .tracking }
            }
        }
        if next != status { status = next }
    }

    // MARK: Simulation (no AirPods needed)

    private func simulationChanged() {
        simTimer?.invalidate()
        center = nil
        resetFilters()
        hasTarget = false
        if simulate {
            simStart = CACurrentMediaTime()
            // 25 Hz, like real AirPods, so the display-rate smoothing is exercised.
            simTimer = Self.commonTimer(1.0 / 25) { [weak self] _ in self?.simulateTick() }
        } else if !motionStarted {
            start()
        }
        refreshStatus()
    }

    private func simulateTick() {
        let t = CACurrentMediaTime() - simStart
        // A random-ish starting heading proves calibration is relative.
        let heading = simd_quatd(axis: [0.3, 0.2, 1], degrees: 137)
        // Hold still for 2 s out of every 8 to show jitter suppression.
        let phase = t.truncatingRemainder(dividingBy: 8)
        let moving = phase < 6 ? 1.0 : 0.0
        let yaw = moving * 20 * sin(t * 0.9)
        let pitch = moving * 10 * sin(t * 1.7)
        if let gaze = simulatedGaze?() {
            // A simulated person: turns 16° to look at the side edge, nods 10° for
            // top/bottom, reacts with ~150 ms lag, small sway and sensor noise.
            let rad = Double.pi / 180
            let wantYaw = -atan(Double(gaze.x) * tan(16 * rad)) / rad
            let wantPitch = atan(Double(gaze.y) * tan(10 * rad)) / rad
            let k = 1 - exp(-0.04 / 0.15)
            simYaw += (wantYaw - simYaw) * k
            simPitch += (wantPitch - simPitch) * k
            let sway = 0.04 * sin(t * 1.3)
            let n = { Double.random(in: -0.05...0.05) }
            let q = heading
                * simd_quatd(axis: HeadFrame.up, degrees: simYaw + sway + n())
                * simd_quatd(axis: HeadFrame.right, degrees: simPitch + n())
            simIngest(q)
            return
        }
        let noise = { Double.random(in: -0.25...0.25) }   // ~ sensor jitter
        let q = heading
            * simd_quatd(axis: HeadFrame.up, degrees: yaw + noise())
            * simd_quatd(axis: HeadFrame.right, degrees: pitch + noise())
        simIngest(q)
    }

    /// Timers in .common mode keep firing while menus, sliders or system alerts are open.
    private static func commonTimer(_ interval: TimeInterval, _ block: @escaping (Timer) -> Void) -> Timer {
        let t = Timer(timeInterval: interval, repeats: true, block: block)
        RunLoop.main.add(t, forMode: .common)
        return t
    }

    private func simIngest(_ q: simd_quatd) {
        let omega = simPrevQ.map { bodyAngularVelocity(from: $0, to: q, dt: 1.0 / 25) } ?? .zero
        simPrevQ = q
        ingest(q, omega: omega, timestamp: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: Persistence

    private func save() {
        guard !loading else { return }
        defaults.set(edgeAngle, forKey: "edgeAngle")
        defaults.set(verticalGain, forKey: "verticalGain")
        defaults.set(minCutoff, forKey: "minCutoff")
        defaults.set(beta, forKey: "beta")
        defaults.set(invertX, forKey: "invertX")
        defaults.set(invertY, forKey: "invertY")
        defaults.set(frameOrder.rawValue, forKey: "frameOrder")
        defaults.set(prediction, forKey: "prediction")
        defaults.set(driveCursor, forKey: "driveCursor")
        defaults.set(dotSize, forKey: "dotSize")
        defaults.set(glide, forKey: "glide")
        defaults.set(latencyComp, forKey: "latencyComp")
        defaults.set(stillSpeedDeg, forKey: "stillSpeedDeg")
        defaults.set(stillLock, forKey: "stillLock")
        defaults.set(stillRadiusDeg, forKey: "stillRadiusDeg")
        defaults.set(6, forKey: "tuningVersion")
    }

    private func load() {
        loading = true
        defer { loading = false }
        // Tuning v2 changed the defaults for feel; drop older saved tuning once.
        if defaults.integer(forKey: "tuningVersion") < 6 {
            for k in ["minCutoff", "beta", "dotSize", "glide", "latencyComp", "stillRadiusDeg", "stillSpeedDeg"] { defaults.removeObject(forKey: k) }
        }
        if defaults.object(forKey: "edgeAngle") != nil { edgeAngle = defaults.double(forKey: "edgeAngle") }
        if defaults.object(forKey: "verticalGain") != nil { verticalGain = defaults.double(forKey: "verticalGain") }
        if defaults.object(forKey: "minCutoff") != nil { minCutoff = defaults.double(forKey: "minCutoff") }
        if defaults.object(forKey: "beta") != nil { beta = defaults.double(forKey: "beta") }
        invertX = defaults.bool(forKey: "invertX")
        invertY = defaults.bool(forKey: "invertY")
        frameOrder = FrameOrder(rawValue: defaults.string(forKey: "frameOrder") ?? "") ?? .head
        if defaults.object(forKey: "prediction") != nil { prediction = defaults.bool(forKey: "prediction") }
        // Cursor control always starts off: it takes over your mouse.
        driveCursor = false
        if defaults.object(forKey: "dotSize") != nil { dotSize = defaults.double(forKey: "dotSize") }
        if defaults.object(forKey: "glide") != nil { glide = defaults.double(forKey: "glide") }
        if defaults.object(forKey: "latencyComp") != nil { latencyComp = defaults.double(forKey: "latencyComp") }
        if defaults.object(forKey: "stillSpeedDeg") != nil { stillSpeedDeg = defaults.double(forKey: "stillSpeedDeg") }
        if defaults.object(forKey: "stillLock") != nil { stillLock = defaults.bool(forKey: "stillLock") }
        if defaults.object(forKey: "stillRadiusDeg") != nil { stillRadiusDeg = defaults.double(forKey: "stillRadiusDeg") }
    }

    func resetTuning() {
        edgeAngle = 22; verticalGain = 1.25; minCutoff = 0.3; beta = 0.15
        prediction = true; dotSize = 12; glide = 0.014; latencyComp = 0.05
        stillSpeedDeg = 0.7
        stillLock = true; stillRadiusDeg = 0.12
    }
}

private extension FileHandle {
    func then(_ f: (FileHandle) -> Void) -> FileHandle { f(self); return self }
}
