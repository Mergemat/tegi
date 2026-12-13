import AppKit
import QuartzCore
import TegiCore

final class Motion: NSObject {
    struct Springs {
        var position: SpringParams
        var size: SpringParams
        var slowdown: Double
    }

    private var plan = MotionPlan()
    private var batching = false
    /// Each change to what's flying, for the compositor to present. Flights that land aren't announced: it lands them
    /// itself, on the same springs.
    var onFlights: (MotionPlan) -> Void = { _ in }
    private var resting: [WindowID: (frame: CGRect, monitor: Int)] = [:]
    private var link: CADisplayLink?
    private var onFrame: (CFTimeInterval) -> Void = { _ in }
    private var stats: (ticks: Int, start: Double, windows: [WindowID: (app: String, sent: Int, landed: Int)])?

    var isMoving: Bool { !plan.flights.isEmpty }
    /// The latest time a frame was shown for; the display link runs ahead of the clock, and a press between
    /// two frames mustn't send windows back to where they were a frame ago.
    private(set) var clock: CFTimeInterval = 0

    func isFlying(_ id: WindowID) -> Bool { plan.flights[id] != nil }

    /// A strip moves as a unit; the compositor must not see only half its windows retargeted.
    func batch(_ updates: () -> Void) {
        plan.ungroup()
        let wasBatching = batching
        batching = true
        defer { batching = wasBatching; publish() }
        updates()
    }

    private func publish() {
        guard !batching else { return }
        if plan.flights.isEmpty {
            stats = nil
            stopLink()
        }
        onFlights(plan)
    }

    func current(_ id: WindowID, at t: Double) -> (frame: CGRect, monitor: Int)? {
        plan.current(id, at: t) ?? resting[id]
    }

    func group(monitor: Int, count: Int) -> Bool { plan.group(monitor: monitor, count: count) }

    func track(_ offset: Double, at time: Double) -> Bool {
        guard plan.translation != nil else { return false }
        if plan.translation?.to != offset {
            plan.track(offset, at: time)
            publish()
        }
        return true
    }

    func move(_ id: WindowID, from: CGRect, to: CGRect, monitor: Int, at t: Double, velocity: Double? = nil,
              springs: Springs) -> Bool {
        plan.ungroup()
        if var f = plan.flights[id] {
            if f.target != to { f.retarget(to: to, at: t) }
            // Fingers taking over a window still on its way, or letting it go, bring their own spring.
            if f.x.params != springs.position {
                f.x = f.x.retargeted(to: to.minX, at: t, params: springs.position)
                f.y = f.y.retargeted(to: to.minY, at: t, params: springs.position)
            }
            if let velocity {
                f.x = Spring(from: f.x.value(at: t), to: to.minX, velocity: velocity, start: t,
                             params: springs.position, slowdown: f.x.slowdown)
            }
            plan.flights[id] = f
            publish()
            return true
        }
        guard from != to else { return false }
        plan.flights[id] = Flight(from: from, to: to, monitor: monitor, velocity: velocity, at: t,
                             position: springs.position, size: springs.size, slowdown: springs.slowdown)
        resting[id] = nil
        if stats == nil { stats = (0, t, [:]) }
        publish()
        return true
    }

    func republish() { publish() }

    func stop(_ id: WindowID, at rest: (CGRect, Int)?) {
        plan.ungroup()
        if plan.flights.removeValue(forKey: id) != nil { publish() }
        resting[id] = rest
    }

    func forget(where gone: (WindowID) -> Bool) {
        plan.ungroup()
        let before = plan.flights.count
        for id in plan.flights.keys where gone(id) { plan.flights[id] = nil }
        for id in resting.keys where gone(id) { resting[id] = nil }
        if plan.flights.count != before { publish() }
    }

    func cancel() {
        plan.ungroup()
        for (id, f) in plan.flights { resting[id] = (f.target, f.monitor) }
        plan.flights = [:]
        publish()
    }

    func frames(at t: Double, landingsOnly: Bool = false) -> [(id: WindowID, frame: CGRect, monitor: Int, last: Bool)] {
        var out: [(WindowID, CGRect, Int, Bool)] = []
        guard t >= clock, t > clock || stats?.ticks == 0 else { return out }
        out.reserveCapacity(landingsOnly ? 0 : plan.flights.count)
        if stats?.ticks == 0 { stats?.start = t }
        stats?.ticks += 1
        clock = t
        plan.sample(at: t, landingsOnly: landingsOnly) { id, f, frame, done in
            out.append((id, frame, f.monitor, done))
            if done { resting[id] = (frame, f.monitor) }
        }
        if plan.flights.isEmpty { stopLink() }
        return out
    }

    func run(_ onFrame: @escaping (CFTimeInterval) -> Void) {
        self.onFrame = onFrame
        guard link == nil, let screen = NSScreen.main else { return }
        let link = screen.displayLink(target: self, selector: #selector(step))
        link.preferRefreshRate(of: screen)
        link.add(to: .main, forMode: .common)
        self.link = link
        // Prime only an idle display link. Retargeting between vsyncs must never emit
        // an extra AX frame or push the timeline ahead of the next display callback.
        onFrame(max(clock, CACurrentMediaTime() + 1 / Double(max(1, screen.maximumFramesPerSecond))))
    }

    @objc private func step(_ link: CADisplayLink) {
        let time = link.targetTimestamp
        guard time > clock else { return }
        // AX moves siblings one at a time. Starting right at refresh can split a strip
        // across two frames. Keep the first response immediate and shift subsequent
        // writes inside the interval, sampling the original display timestamp.
        let delay = min(0.002, max(0, time - link.timestamp) / 4)
        scheduleFrame(at: time, after: delay)
    }

    func scheduleFrame(at time: CFTimeInterval, after delay: CFTimeInterval) {
        guard let link else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.link === link, time > clock else { return }
            onFrame(time)
        }
    }

    func stopLink() {
        link?.invalidate()
        link = nil
    }

    func sent(_ id: WindowID, app: String) {
        guard stats != nil else { return }
        stats?.windows[id, default: (app, 0, 0)].sent += 1
    }

    func landed(_ id: WindowID) {
        guard stats?.windows[id] != nil else { return }
        stats?.windows[id]?.landed += 1
    }

    func summary() -> String? {
        guard let s = stats else { return nil }
        stats = nil
        let elapsed = clock - s.start
        guard s.ticks > 1, elapsed > 0 else { return nil }
        let cadence = String(format: "Motion at %.0f Hz", Double(s.ticks - 1) / elapsed)
        let kept = s.windows.values.filter { $0.sent >= 5 }.map { (app: $0.app, share: Double($0.landed) / Double($0.sent)) }
        guard let slowest = kept.min(by: { $0.share < $1.share }) else { return cadence }
        return String(format: "%@ · %@ kept up with %.0f%% of frames", cadence, slowest.app, min(1, slowest.share) * 100)
    }
}

extension CGRect {
    var roundedToPoints: CGRect {
        CGRect(x: minX.rounded(), y: minY.rounded(), width: width.rounded(), height: height.rounded())
    }
}

extension CADisplayLink {
    func preferRefreshRate(of screen: NSScreen) {
        let hz = Float(screen.maximumFramesPerSecond)
        guard hz > 0 else { return }
        preferredFrameRateRange = CAFrameRateRange(minimum: min(60, hz), maximum: hz, preferred: hz)
    }
}
