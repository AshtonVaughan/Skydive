import CoreGraphics
import Foundation
import MachCore
import QuartzCore

/// Offline checks for the cursor motion model: minimum-jerk easing, the tilt
/// spring, comet ribbon geometry, intent pill clamping and per-tick cost.
/// Pure math only; no windows, files or other resources are created.
@MainActor
package enum SmoothCursorCheck {
    package static func run() throws {
        try checkEasing()
        try checkLaunchedQuintic()
        try checkFlights()
        try checkTiltSpring()
        try checkRibbon()
        try checkPillClamping()
        let tick = try checkFrameBudget()
        print("Smooth cursor checks passed for minimum-jerk boundaries, monotonic easing, launched quintic, "
              + "tilt bounds, comet taper, pill clamping and frame cost (\(String(format: "%.4f", tick)) ms/tick).")
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw AgentError(message) }
    }

    private static func near(_ a: CGFloat, _ b: CGFloat, _ tolerance: CGFloat = 1e-9) -> Bool {
        abs(a - b) <= tolerance
    }

    // MARK: - Easing

    private static func checkEasing() throws {
        let f = CursorMotion.minimumJerk
        try expect(f(0) == 0 && f(1) == 1 && near(f(0.5), 0.5), "Minimum-jerk must map 0, 0.5 and 1 onto themselves.")
        try expect(f(-1) == 0 && f(2) == 1, "Minimum-jerk must clamp outside 0…1.")
        try expect(near(CursorMotion.minimumJerkSlope(0), 0) && near(CursorMotion.minimumJerkSlope(1), 0),
                   "Minimum-jerk must start and end at zero velocity.")
        try expect(near(CursorMotion.minimumJerkCurvature(0), 0) && near(CursorMotion.minimumJerkCurvature(1), 0),
                   "Minimum-jerk must start and end at zero acceleration.")
        try expect(near(CursorMotion.minimumJerkSlope(0.5), 1.875), "Peak minimum-jerk slope must be 15/8.")

        // Numeric derivatives agree with the closed forms at the ends.
        let h: CGFloat = 1e-4
        try expect(abs((f(h) - f(0)) / h) < 1e-6 && abs((f(1) - f(1 - h)) / h) < 1e-6,
                   "Finite-difference endpoint velocity must vanish.")
        var previous: CGFloat = -1
        for i in 0...2000 {
            let t = CGFloat(i) / 2000
            let value = f(t)
            try expect(value >= previous, "Minimum-jerk must be monotonic (t=\(t)).")
            try expect(near(value + f(1 - t), 1, 1e-12), "Minimum-jerk must be point-symmetric about ½.")
            let numeric = (f(min(1, t + h)) - f(max(0, t - h))) / (min(1, t + h) - max(0, t - h))
            try expect(abs(numeric - CursorMotion.minimumJerkSlope(t)) < 1e-3, "Slope must match the derivative.")
            previous = value
        }
    }

    private static func checkLaunchedQuintic() throws {
        for launch in stride(from: CGFloat(0), through: CursorMotion.maxLaunch, by: 0.25) {
            try expect(CursorMotion.quintic(0, launch: launch) == 0 && near(CursorMotion.quintic(1, launch: launch), 1),
                       "Launched quintic must start at 0 and end at 1.")
            try expect(near(CursorMotion.quinticSlope(0, launch: launch), launch) &&
                       near(CursorMotion.quinticSlope(1, launch: launch), 0, 1e-9) &&
                       near(CursorMotion.quinticCurvature(0, launch: launch), 0) &&
                       near(CursorMotion.quinticCurvature(1, launch: launch), 0, 1e-9),
                       "Launched quintic must honour its slope and arrive at rest.")
            var previous: CGFloat = -1
            for i in 0...1000 {
                let value = CursorMotion.quintic(CGFloat(i) / 1000, launch: launch)
                try expect(value >= previous - 1e-12 && value <= 1 + 1e-9,
                           "Launched quintic must be monotonic without overshoot (launch \(launch)).")
                previous = value
            }
        }
        try expect(CursorMotion.quintic(0.37, launch: 0) == CursorMotion.minimumJerk(0.37),
                   "A resting launch must be exactly minimum-jerk.")
        try expect(CursorFlight(start: .zero, control: .zero, end: .zero, duration: 1, launch: 9).launch
                   == CursorMotion.maxLaunch, "Launch speed must be clamped.")
    }

    // MARK: - Flights and tilt

    private static let tiltLimit: CGFloat = 6 * .pi / 180

    private static func checkFlights() throws {
        let flights = [
            CursorFlight(start: CGPoint(x: 40, y: 540), control: CGPoint(x: 960, y: 640),
                         end: CGPoint(x: 1880, y: 540), duration: 0.35),
            CursorFlight(start: CGPoint(x: 1800, y: 1000), control: CGPoint(x: 700, y: 900),
                         end: CGPoint(x: 60, y: 40), duration: 0.18, launch: 1.4),
            CursorFlight(start: CGPoint(x: 500, y: 500), control: CGPoint(x: 500, y: 500),
                         end: CGPoint(x: 503, y: 498), duration: 0.07),
            CursorFlight(start: CGPoint(x: 900, y: 500), control: CGPoint(x: 900, y: 500),
                         end: CGPoint(x: 900, y: 500), duration: 0)
        ]
        for fps in [60.0, 75.0, 120.0] {
            for flight in flights {
                for click in [false, true] {
                    let frames = CursorMotion.frames(for: flight, fps: fps, click: click, reduced: false)
                    let flightFrames = flight.duration > 0 ? Int((flight.duration * fps).rounded(.up)) : 0
                    guard let first = frames.first, let last = frames.last else {
                        throw AgentError("A flight must produce frames.")
                    }
                    try expect(frames.count >= flightFrames + 1, "Every native tick of the flight must be sampled.")
                    try expect(first.position == flight.start || flight.duration == 0,
                               "A flight must begin exactly at its start.")
                    try expect(last.position == flight.end && last.angle == 0 && last.scale == 1,
                               "A flight must end exactly at rest on its target.")
                    if flightFrames > 0 {
                        let spacing = flight.duration / Double(flightFrames)
                        try expect(abs(spacing - 1 / fps) < 1 / fps / Double(flightFrames) + 1e-9,
                                   "Flight frames must stay on the display cadence.")
                        try expect(frames[flightFrames].position == flight.end, "Arrival must land on the target.")
                    }
                    var time = -1.0
                    for frame in frames {
                        try expect(frame.time > time, "Frame times must increase.")
                        try expect(abs(frame.angle) <= tiltLimit, "Tilt must stay within ±6° (got \(frame.angle)).")
                        try expect(frame.scale <= 1 && frame.scale >= 0.879, "Press must dip no lower than 0.88.")
                        time = frame.time
                    }
                    try expect(last.time <= flight.duration + CursorMotion.maxSettle + 1 / fps + 1e-9,
                               "Settling must be bounded.")
                    if click {
                        let dip = frames.map(\.scale).min() ?? 1
                        try expect(dip < 0.9, "A click must visibly dip the pointer.")
                    }
                }
            }
            let reduced = CursorMotion.frames(for: flights[0], fps: fps, click: true, reduced: true)
            try expect(reduced.allSatisfy { $0.angle == 0 && $0.scale == 1 },
                       "Reduce Motion must disable tilt and press scaling.")
        }
        // A fast rightward sweep leans clockwise; a leftward one counterclockwise.
        let right = CursorMotion.frames(for: flights[0], fps: 120, click: false, reduced: false)
        try expect((right.map(\.angle).min() ?? 0) < -CursorMotion.maxTilt * 0.5,
                   "A fast horizontal move must visibly lean into travel.")
        let left = CursorFlight(start: flights[0].end, control: flights[0].control, end: flights[0].start, duration: 0.35)
        try expect((CursorMotion.frames(for: left, fps: 120, click: false, reduced: false).map(\.angle).max() ?? 0) > 0,
                   "Leftward travel must lean the other way.")
        try expect(CursorMotion.clickScale(0) == 1 && near(CursorMotion.clickScale(0.055), 0.88, 1e-9)
                   && CursorMotion.clickScale(CursorMotion.clickSettle) == 1,
                   "Press must spring 1 → 0.88 → 1.")
    }

    private static func checkTiltSpring() throws {
        var spring = TiltSpring()
        // Extreme, alternating targets at several frame steps cannot escape the bounds.
        for i in 0..<2000 {
            let target: CGFloat = i % 7 < 3 ? 10 : -10
            spring.step(toward: target, dt: [1.0 / 120, 1.0 / 75, 1.0 / 30, 0.5][i % 4])
            try expect(abs(spring.angle) <= tiltLimit && spring.angle.isFinite && spring.rate.isFinite,
                       "Tilt spring must remain bounded.")
        }
        spring = TiltSpring(angle: CursorMotion.maxTilt, rate: 0)
        var previous = spring.angle
        for _ in 0..<120 {
            spring.step(toward: 0, dt: 1.0 / 120)
            try expect(spring.angle <= previous + 1e-12 && spring.angle >= -1e-9,
                       "A critically damped spring must settle without overshoot.")
            previous = spring.angle
        }
        try expect(abs(spring.angle) < 0.001, "Tilt must settle back to 0° within a second.")
        spring.step(toward: .nan, dt: 1.0 / 120)
        try expect(spring.angle == 0 && spring.rate == 0, "A non-finite target must reset the spring.")
        try expect(abs(CursorMotion.tiltTarget(velocity: CGVector(dx: 1e9, dy: 0),
                                               acceleration: CGVector(dx: 0, dy: 1e12))) <= CursorMotion.maxTilt,
                   "Tilt target must saturate at ±5°.")
    }

    // MARK: - Comet

    private static func checkRibbon() throws {
        let flight = CursorFlight(start: CGPoint(x: 100, y: 100), control: CGPoint(x: 600, y: 300),
                                  end: CGPoint(x: 1100, y: 100), duration: 0.18)
        let segments = CursorMotion.trailSegments
        func halfWidth(_ points: [CGPoint], _ j: Int) -> CGFloat {
            let l = points[j], r = points[segments + 1 + j]
            return hypot(l.x - r.x, l.y - r.y) / 2
        }
        let mid = CursorMotion.ribbon(for: flight, at: 0.09)
        try expect(mid.count == 2 * (segments + 1), "Ribbon must keep a fixed vertex count for interpolation.")
        try expect(halfWidth(mid, 0) < 1e-6 && halfWidth(mid, segments) > 1,
                   "Ribbon must taper from a point at the tail to a visible head mid-flight.")
        let rest = CursorMotion.ribbon(for: flight, at: flight.duration + CursorMotion.trailWindow)
        try expect((0...segments).allSatisfy { halfWidth(rest, $0) < 1e-6 }
                   && rest.allSatisfy { hypot($0.x - flight.end.x, $0.y - flight.end.y) < 1e-6 },
                   "Ribbon must fully collapse onto the target ~140 ms after arrival.")
    }

    // MARK: - Pill

    private static func checkPillClamping() throws {
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let safe = display.insetBy(dx: 8, dy: 8)
        let sizes = [CGSize(width: 120, height: 32), CGSize(width: 328, height: 32), CGSize(width: 1904, height: 32)]
        var tips: [CGPoint] = []
        for x in stride(from: CGFloat(0), through: 1920, by: 64) {
            for y in stride(from: CGFloat(0), through: 1080, by: 54) { tips.append(CGPoint(x: x, y: y)) }
        }
        tips += [CGPoint(x: 1919.5, y: 0.5), CGPoint(x: 1920, y: 1080), CGPoint(x: -40, y: -40), CGPoint(x: 2400, y: 1300)]
        for size in sizes {
            for tip in tips {
                let frame = CursorMotion.pillFrame(tip: tip, size: size, in: display)
                try expect(frame.size == size, "Clamping must never resize the pill.")
                try expect(frame.minX >= safe.minX - 0.5 && frame.maxX <= safe.maxX + 0.5 &&
                           frame.minY >= safe.minY - 0.5 && frame.maxY <= safe.maxY + 0.5,
                           "Pill \(size) at \(tip) clipped the display: \(frame).")
                try expect(frame.minX == frame.minX.rounded() && frame.minY == frame.minY.rounded(),
                           "Pill origin must be pixel aligned.")
            }
        }
        // Default placement is below-right of the tip when there is room.
        let open = CursorMotion.pillFrame(tip: CGPoint(x: 400, y: 600), size: sizes[1], in: display)
        try expect(open.minX == 426 && open.maxY == 580, "Pill must sit below-right of the tip by default.")
        let corner = CursorMotion.pillFrame(tip: CGPoint(x: 1910, y: 6), size: sizes[1], in: display)
        try expect(corner.maxX <= 1910 && corner.minY > 6, "Pill must flip left and up in the bottom-right corner.")
    }

    // MARK: - Budget

    /// Returns the measured cost of one tick in milliseconds.
    private static func checkFrameBudget() throws -> Double {
        let flight = CursorFlight(start: CGPoint(x: 80, y: 900), control: CGPoint(x: 900, y: 1040),
                                  end: CGPoint(x: 1840, y: 120), duration: CursorSpeed.deliberate.glideDuration,
                                  launch: 0.6)
        var ticks = 0
        var sink: CGFloat = 0
        let begin = CACurrentMediaTime()
        for _ in 0..<60 {
            let frames = CursorMotion.frames(for: flight, fps: 120, click: true, reduced: false)
            for frame in frames {
                // The comet ribbon is computed on every tick alongside the pose.
                let ribbon = CursorMotion.ribbon(for: flight, at: frame.time)
                sink += frame.angle + (ribbon.last?.x ?? 0)
            }
            ticks += frames.count
        }
        let perTick = (CACurrentMediaTime() - begin) * 1000 / Double(max(1, ticks))
        try expect(sink.isFinite && ticks > 0, "Frame benchmark produced no frames.")
        try expect(perTick < 0.5, "Frame step took \(perTick) ms; the budget is 0.5 ms (120 Hz frame is 8.3 ms).")
        return perTick
    }
}
