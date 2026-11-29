# HeadBeam

An invisible laser from your forehead: a draft macOS app (it builds as HeadPointer.app) in which AirPods head motion moves a dot (optionally the real mouse pointer) to wherever your forehead is aimed.

## Run

    ./build.sh run      # real AirPods
    ./build.sh demo     # simulated head, no AirPods or permission needed
    ./build.sh test     # headless math + filter self-test

Requires macOS 14+, Xcode command-line tools, and AirPods connected to this Mac.
On first run, allow Motion & Fitness access. If you denied it: System Settings > Privacy & Security > Motion & Fitness.

## Shortcuts (global)

- Control-Option-C: recenter (look at the screen centre first)
- Control-Option-P: pause / resume
- Control-Option-M: drive the real mouse pointer on / off

## How it works

Measured on AirPods 4: about 50 samples/s, delivered in bursts, each about 43 ms old on arrival (Bluetooth).

- **Calibration:** the head pose at connect (or recenter) becomes "centre". Rotation is taken relative to it in the head's own frame (q0^-1 * q), so recentering also clears yaw drift.
- **Projection:** the head's forward axis is intersected with a virtual screen plane (true perspective), sized so "head turn to reach edge" lands on the side edge. No edge distortion; roll is ignored.
- **Gyro-led tracking (AR/VR style):** `rotationRate` gives the head's angular rate directly, converted to screen speed by projecting a tiny rotation step. The body-frame convention was confirmed on hardware (agreement 1.00, scale 0.98).
  - The position filter is driven by gyro speed: heavy smoothing below the gyro noise floor, opening instantly on the first sample of a real move. The gyro also carries the estimate forward, so slow moves don't trail.
  - Prediction to display time uses the gyro speed over the time since the sensor measured it (covering the Bluetooth delay, capped by Latency compensation), and backs off while decelerating.
  - The stillness freeze engages only when the gyro sits at its noise floor and the position is steady. It releases on the first sample above threshold, on slow creeping, or on more than 2x the lock radius of drift, and blends out without a jump.
- **Tune to me:** a 35 s guided test measures stillness (gyro + wobble), natural reach, nod range, direction and follow speed, then sets the thresholds (capped in screen points). Each run saves `logs/tune-*.csv`.
- **States:** unsupported, waiting for permission, denied, waiting for AirPods, connected but no data, tracking, paused. The dot fades out when samples stop.
- `--log` writes every sample to `logs/samples.csv`; `./build.sh test` runs the math, filter and full-pipeline simulations.

## Not yet verified on hardware

Stillness on a real head hasn't been measured yet (the logged sessions had no deliberately still stretch); run Tune to me and replay its CSV. Axis direction is set by the test; Invert toggles and Rotation frame remain as manual overrides.
