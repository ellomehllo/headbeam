import SwiftUI
import AppKit

struct ControlPanel: View {
    @ObservedObject var engine: PointerEngine
    @ObservedObject var calibrator: Calibrator

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Circle().fill(statusColor).frame(width: 10, height: 10).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(engine.status.title).font(.headline)
                        Text(engine.status.detail).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if engine.status == .denied {
                    Button("Open Privacy & Security") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Motion")!)
                    }
                }
                HStack {
                    Button(engine.recenterCountdown > 0 ? "Look at the ring... \(engine.recenterCountdown)" : "Recenter in 3 s") {
                        engine.recenterAfterCountdown()
                    }
                    Button("Recenter now") { engine.recenter() }
                    Spacer()
                    Button(engine.paused ? "Resume" : "Pause") { engine.paused.toggle() }
                }
            }

            Section("Tune to me") {
                if calibrator.running {
                    HStack {
                        Text("Step \(calibrator.phase.step) of 5: \(calibrator.instruction)")
                        Spacer()
                        Button("Cancel") { calibrator.cancel() }
                    }
                    ProgressView(value: calibrator.progress)
                } else {
                    Text("A 35-second test: hold still, look at a few rings, then follow one. It sets the stillness lock, reach, direction and responsiveness from how your head actually moves.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Start test") { calibrator.start() }
                }
                if let failed = calibrator.failed {
                    Text(failed).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                if !calibrator.running && !calibrator.summary.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(calibrator.summary, id: \.self) { Text($0).font(.callout) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("Reach and feel") {
                slider("Head turn to reach edge", value: $engine.edgeAngle, range: 6...45, format: "%.0f°",
                       hint: "Smaller = less head movement, less precision")
                slider("Vertical boost", value: $engine.verticalGain, range: 0.6...3.0, format: "%.2fx",
                       hint: "Nodding has less range than turning")
                slider("Steadiness when still", value: $engine.minCutoff, range: 0.1...3, format: "%.2f Hz",
                       hint: "Lower = steadier when still, softer when moving slowly")
                Toggle("Freeze dot when head is still", isOn: $engine.stillLock)
                slider("Stillness lock size", value: $engine.stillRadiusDeg, range: 0.03...0.5, format: "%.2f°",
                       hint: "Head drift ignored while frozen. Set by the test")
                slider("Still below (gyro)", value: $engine.stillSpeedDeg, range: 0.3...5, format: "%.1f°/s",
                       hint: "Turning slower than this counts as still; twice this unfreezes instantly. Set by the test")
                slider("Responsiveness (per gyro speed)", value: $engine.beta, range: 0...0.4, format: "%.3f",
                       hint: "Higher = less lag during fast turns")
                slider("Glide", value: $engine.glide, range: 0.004...0.05, format: "%.0f ms",
                       hint: "Higher = silkier, slightly more lag", scale: 1000)
                slider("Latency compensation", value: $engine.latencyComp, range: 0...0.12, format: "%.0f ms",
                       hint: "Predicts ahead to cover the AirPods' Bluetooth delay (about 43 ms). Too high overshoots", scale: 1000)
                slider("Dot size", value: $engine.dotSize, range: 6...28, format: "%.0f pt", hint: nil)
                Toggle("Predict between samples", isOn: $engine.prediction)
                Button("Reset tuning") { engine.resetTuning() }
            }

            Section("Direction") {
                Toggle("Invert left / right", isOn: $engine.invertX)
                Toggle("Invert up / down", isOn: $engine.invertY)
                Picker("Rotation frame", selection: $engine.frameOrder) {
                    ForEach(FrameOrder.allCases) { Text($0.label).tag($0) }
                }
                Text("Switch the frame only if nodding also moves the dot sideways after you turn your chair.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Pointer") {
                Toggle("Move the real mouse pointer", isOn: $engine.driveCursor)
                Toggle("Simulated head (no AirPods)", isOn: $engine.simulate)
            }

            Section("Live sensor") {
                LabeledContent("Yaw / Pitch / Roll") {
                    Text(String(format: "%+6.1f°  %+6.1f°  %+6.1f°", engine.readout.yaw, engine.readout.pitch, engine.readout.roll))
                        .monospacedDigit()
                }
                LabeledContent("CoreMotion raw (absolute)") {
                    Text(String(format: "%+6.1f°  %+6.1f°  %+6.1f°", engine.appleAngles.yaw, engine.appleAngles.pitch, engine.appleAngles.roll))
                        .monospacedDigit()
                }
                LabeledContent("Sample rate") { Text(engine.sampleHz > 0 ? String(format: "%.0f Hz", engine.sampleHz) : "-").monospacedDigit() }
                LabeledContent("Sensor") { Text(engine.sensorSide) }
                LabeledContent("Gyro convention") { Text(engine.gyroMode == 0 ? "Body frame (as documented)" : "Alternate \(engine.gyroMode)") }
            }

            Section("Shortcuts (work from any app)") {
                LabeledContent("Recenter", value: "Control-Option-C")
                LabeledContent("Pause / resume", value: "Control-Option-P")
                LabeledContent("Mouse pointer on / off", value: "Control-Option-M")
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .frame(minHeight: 560)
    }

    private var statusColor: Color {
        switch engine.status {
        case .tracking, .simulated: return .green
        case .paused, .waitingForPermission, .waitingForAirPods, .noData: return .orange
        case .denied, .unsupported: return .red
        }
    }

    @ViewBuilder
    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String, hint: String?, scale: Double = 1) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue * scale)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
            if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
