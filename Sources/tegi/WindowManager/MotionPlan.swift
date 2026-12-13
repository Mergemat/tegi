import CoreGraphics
import TegiCore

/// While fingers move a rigid strip, a single spring translates all its original
/// targets. The main thread and compositor can share the immutable flight table.
struct MotionPlan {
    var flights: [WindowID: Flight] = [:]
    private(set) var translation: Spring?

    mutating func group(monitor: Int, count: Int) -> Bool {
        guard count == flights.count, let first = flights.values.first else { return false }
        let x = first.x
        let delta = x.from - x.to
        for f in flights.values {
            guard f.monitor == monitor, f.x.params == .tracking, f.x.start == x.start,
                  f.x.slowdown == x.slowdown, f.x.velocity == x.velocity, f.x.from - f.x.to == delta,
                  f.y.isDone(at: x.start), f.w.isDone(at: x.start), f.h.isDone(at: x.start) else { return false }
        }
        translation = Spring(from: delta, to: 0, velocity: x.velocity, start: x.start,
                             params: x.params, slowdown: x.slowdown)
        return true
    }

    mutating func track(_ offset: Double, at time: Double) {
        guard let translation, translation.to != offset else { return }
        self.translation = translation.retargeted(to: offset, at: time)
    }

    /// Preserve position and velocity when a release, resize or removal breaks up the strip.
    mutating func ungroup() {
        guard let x = translation else { return }
        translation = nil
        for (id, flight) in flights {
            let base = flight.x.to
            flights[id]?.x = Spring(from: base + x.from, to: base + x.to, velocity: x.velocity,
                                    start: x.start, params: x.params, slowdown: x.slowdown)
        }
    }

    func current(_ id: WindowID, at time: Double) -> (frame: CGRect, monitor: Int)? {
        guard let f = flights[id] else { return nil }
        if let x = translation { return (f.target.offsetBy(dx: x.value(at: time), dy: 0), f.monitor) }
        return (f.frame(at: time), f.monitor)
    }

    /// Each consumer owns its landing state. A compositor frame may precede the main-thread callback.
    mutating func sample(at time: Double, landingsOnly: Bool = false,
                         _ visit: (WindowID, Flight, CGRect, Bool) -> Void) {
        let finished = translation?.isDone(at: time)
        if landingsOnly && finished == false { return }
        let dx = translation?.value(at: time).rounded()
        for (id, f) in flights {
            let done = finished ?? f.isDone(at: time)
            if landingsOnly && !done { continue }
            let frame: CGRect
            if let dx { frame = f.target.offsetBy(dx: dx, dy: 0) }
            else { frame = done ? f.target : f.frame(at: time) }
            visit(id, f, frame.roundedToPoints, done)
            if done && finished == nil { flights[id] = nil }
        }
        if finished == true { self = MotionPlan() }
    }
}
