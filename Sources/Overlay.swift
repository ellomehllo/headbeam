import AppKit
import QuartzCore

/// A transparent, click-through window covering the main display. The dot is a
/// layer moved once per display refresh (60/120 Hz), even though AirPods only
/// send ~25 samples a second.
final class OverlayController {
    private let engine: PointerEngine
    private let window: NSWindow
    private let view: OverlayView
    private var screen: NSScreen

    init(engine: PointerEngine, calibrator: Calibrator) {
        self.engine = engine
        screen = NSScreen.screens.first ?? NSScreen.main!
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        view = OverlayView(frame: NSRect(origin: .zero, size: screen.frame.size), engine: engine, calibrator: calibrator)
        window.contentView = view
        layoutForScreen()
        window.orderFrontRegardless()

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.layoutForScreen()
        }
    }

    private func layoutForScreen() {
        screen = NSScreen.screens.first ?? screen
        window.setFrame(screen.frame, display: true)
        view.frame = NSRect(origin: .zero, size: screen.frame.size)
        view.screenFrame = screen.frame
        engine.screenHalfSize = CGSize(width: screen.frame.width / 2, height: screen.frame.height / 2)
    }
}

final class OverlayView: NSView {
    private let engine: PointerEngine
    private let shadowLayer = CALayer()   // soft drop shadow, no hard outline
    private let ring = CALayer()          // white body, reads on dark and light backgrounds
    private let core = CALayer()          // accent-colour centre
    private let halo = CALayer()          // faint glow that only shows while moving
    private let centerRing = CAShapeLayer()
    private let calibrator: Calibrator
    private let targetRing = CAShapeLayer()    // tuning-test target
    private let targetDot = CALayer()
    private let banner = CALayer()             // instruction card
    private let bannerText = CATextLayer()
    private let bannerProgress = CALayer()
    private var targetPos = CGPoint.zero
    private var targetAlpha: CGFloat = 0
    private var link: CADisplayLink?
    private var smoother = DisplaySmoother()
    private var lastFrame: CFTimeInterval = 0
    private var alpha: CGFloat = 0
    private var motionGlow: CGFloat = 0
    private var lastWarp = CGPoint(x: -1, y: -1)
    var screenFrame: NSRect = .zero

    init(frame: NSRect, engine: PointerEngine, calibrator: Calibrator) {
        self.engine = engine
        self.calibrator = calibrator
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        // Fixed blue rather than the system accent (a yellow or graphite accent
        // would vanish on light backgrounds); white body + soft shadow for contrast.
        let accent = NSColor.systemBlue
        halo.backgroundColor = accent.withAlphaComponent(0.16).cgColor
        shadowLayer.backgroundColor = NSColor.white.cgColor
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.28
        shadowLayer.shadowRadius = 5
        shadowLayer.shadowOffset = CGSize(width: 0, height: -1)
        ring.backgroundColor = NSColor.white.withAlphaComponent(0.96).cgColor
        core.backgroundColor = accent.cgColor

        centerRing.fillColor = NSColor.clear.cgColor
        centerRing.strokeColor = NSColor.white.cgColor
        centerRing.shadowColor = NSColor.black.cgColor
        centerRing.shadowOpacity = 0.45
        centerRing.shadowRadius = 3
        centerRing.shadowOffset = .zero
        centerRing.lineWidth = 2.5
        centerRing.lineDashPattern = [3, 5]
        centerRing.lineCap = .round
        centerRing.opacity = 0

        // Tuning-test target: white ring with a soft dark shadow reads on any background.
        let tr: CGFloat = 20
        targetRing.path = CGPath(ellipseIn: CGRect(x: -tr, y: -tr, width: 2 * tr, height: 2 * tr), transform: nil)
        targetRing.fillColor = NSColor.white.withAlphaComponent(0.12).cgColor
        targetRing.strokeColor = NSColor.white.cgColor
        targetRing.lineWidth = 3
        targetRing.shadowColor = NSColor.black.cgColor
        targetRing.shadowOpacity = 0.45
        targetRing.shadowRadius = 4
        targetRing.shadowOffset = .zero
        targetRing.opacity = 0
        targetDot.backgroundColor = NSColor.white.cgColor
        targetDot.bounds = CGRect(x: 0, y: 0, width: 5, height: 5)
        targetDot.cornerRadius = 2.5
        targetDot.opacity = 0

        banner.backgroundColor = NSColor(white: 0.08, alpha: 0.72).cgColor
        banner.cornerRadius = 16
        banner.shadowColor = NSColor.black.cgColor
        banner.shadowOpacity = 0.2
        banner.shadowRadius = 12
        banner.opacity = 0
        bannerText.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        bannerText.fontSize = 20
        bannerText.foregroundColor = NSColor.white.cgColor
        bannerText.alignmentMode = .center
        bannerText.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        bannerProgress.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
        bannerProgress.cornerRadius = 1.5
        banner.addSublayer(bannerText)
        banner.addSublayer(bannerProgress)

        for l in [centerRing, targetRing, targetDot, halo, shadowLayer, ring, core, banner] { layer?.addSublayer(l) }

        link = displayLink(target: self, selector: #selector(step(_:)))
        link?.add(to: .main, forMode: .common)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func step(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt = lastFrame == 0 ? 1.0 / 60 : min(now - lastFrame, 0.1)
        lastFrame = now
        let glide = max(engine.glide, 0.005)

        let v = engine.velocity
        let speed = hypot(v.dx, v.dy)
        let half = engine.screenHalfSize
        if engine.hasTarget && alpha < 0.05 {
            smoother.snap(engine.target.x, engine.target.y)   // appear in place
        } else {
            smoother.step(targetX: engine.target.x, targetY: engine.target.y, vx: v.dx, vy: v.dy, decel: engine.decel,
                          age: Self.predictAge(now: now, sensor: engine.lastSensorTime, cap: engine.latencyComp), glide: glide,
                          lead: engine.prediction && engine.hasTarget, dt: dt,
                          halfW: half.width, halfH: half.height)
        }
        let shown = CGPoint(x: smoother.x, y: smoother.y)

        // Fade out when data stops (AirPods out, disconnected, paused).
        let visible = engine.hasTarget && engine.status.isLive && !engine.isStale && !engine.hideDot
        alpha += ((visible ? 1 : 0) - alpha) * CGFloat(min(1, dt / 0.15))
        let glowTarget = CGFloat(DisplaySmoother.smoothstep(60, 600, speed))
        motionGlow += (glowTarget - motionGlow) * CGFloat(min(1, dt / 0.12))

        let s = CGFloat(engine.dotSize)
        let p = CGPoint(x: bounds.midX + shown.x, y: bounds.midY + shown.y)
        func place(_ l: CALayer, _ d: CGFloat) {
            l.frame = CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)
            l.cornerRadius = d / 2
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place(shadowLayer, s); place(ring, s); place(core, s * 0.6)
        place(halo, s * 2.8)
        shadowLayer.opacity = Float(alpha)
        ring.opacity = Float(alpha)
        core.opacity = Float(alpha)
        halo.opacity = Float(alpha * motionGlow)

        let r: CGFloat = 22
        centerRing.path = CGPath(ellipseIn: CGRect(x: bounds.midX - r, y: bounds.midY - r, width: 2 * r, height: 2 * r), transform: nil)
        centerRing.opacity = engine.recenterCountdown > 0 ? 1 : 0
        updateCalibration(dt: dt)
        CATransaction.commit()

        if engine.driveCursor && visible { warpCursor(to: p) }
    }

    /// Predict from when the sensor measured the motion, so the Bluetooth delay
    /// is covered too, up to `cap`. Stale data (a long gap) isn't extrapolated.
    static func predictAge(now: Double, sensor: Double, cap: Double) -> Double {
        let age = now - sensor
        return age > 0.25 ? 0 : min(max(age, 0), cap)
    }

    private func updateCalibration(dt: Double) {
        let running = calibrator.running
        if let r = calibrator.ring {
            let goal = CGPoint(x: bounds.midX + r.x * bounds.width / 2, y: bounds.midY + r.y * bounds.height / 2)
            // Rings that jump (left/right) glide over quickly; the follow ring moves itself.
            let k = CGFloat(1 - exp(-dt / 0.06))
            if targetAlpha < 0.05 { targetPos = goal }
            targetPos.x += (goal.x - targetPos.x) * k
            targetPos.y += (goal.y - targetPos.y) * k
        }
        targetAlpha += ((running && calibrator.ring != nil ? 1 : 0) - targetAlpha) * CGFloat(min(1, dt / 0.15))
        targetRing.position = targetPos
        targetDot.position = targetPos
        targetRing.opacity = Float(targetAlpha)
        targetDot.opacity = Float(targetAlpha)

        banner.opacity = Float(targetAlpha)
        guard running else { return }
        let text = "\(calibrator.phase.step) of 5  ·  \(calibrator.instruction)"
        if (bannerText.string as? String) != text { bannerText.string = text }
        let w: CGFloat = 520, h: CGFloat = 64
        banner.frame = CGRect(x: bounds.midX - w / 2, y: bounds.maxY - 110 - h, width: w, height: h)
        bannerText.frame = CGRect(x: 16, y: 22, width: w - 32, height: 28)
        bannerProgress.frame = CGRect(x: 24, y: 12, width: (w - 48) * CGFloat(calibrator.progress), height: 3)
    }

    /// Moves the real macOS pointer. CG uses a top-left origin on the primary
    /// display, AppKit a bottom-left one, so Y is flipped here.
    private func warpCursor(to local: CGPoint) {
        let global = CGPoint(x: screenFrame.minX + local.x, y: screenFrame.minY + local.y)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        let cg = CGPoint(x: global.x, y: primaryHeight - global.y)
        guard hypot(cg.x - lastWarp.x, cg.y - lastWarp.y) > 0.5 else { return }
        lastWarp = cg
        CGWarpMouseCursorPosition(cg)
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}
