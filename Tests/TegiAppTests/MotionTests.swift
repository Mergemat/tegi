import CoreGraphics
import Testing
import TegiCore
@testable import tegi

private let springs = Motion.Springs(position: .view, size: .view, slowdown: 1)

@Test func releasingASwipeDuringAMoveDoesNotJumpBackToTheOldSpringOrigin() {
    let motion = Motion()
    let from = CGRect(x: 0, y: 0, width: 100, height: 100)
    let to = from.offsetBy(dx: 500, dy: 0)
    _ = motion.move(1, from: from, to: to, monitor: 0, at: 0, springs: springs)
    let before = motion.current(1, at: 0.03)!.frame
    _ = motion.move(1, from: before, to: to, monitor: 0, at: 0.03, velocity: 1000, springs: springs)
    #expect(abs(motion.current(1, at: 0.03)!.frame.minX - before.minX) < 0.001)
}

@Test func aDelayedDisplayCallbackCannotRewindTheStrip() throws {
    let motion = Motion()
    let start = CGRect(x: 10, y: 20, width: 400, height: 300)
    let end = start.offsetBy(dx: 750, dy: 0)
    _ = motion.move(1, from: start, to: end, monitor: 0, at: 1, springs: springs)
    let first = try #require(motion.frames(at: 1.05).first)
    #expect(motion.frames(at: 1.03).isEmpty)
    #expect(motion.clock == 1.05)
    let next = try #require(motion.frames(at: 1.06).first)
    #expect(next.frame.minX > first.frame.minX)
}

@Test func directModeOnlySendsTheLandingToAccessibility() throws {
    let motion = Motion()
    let start = CGRect(x: 10, y: 20, width: 400, height: 300)
    let end = start.offsetBy(dx: 750, dy: 0)
    _ = motion.move(1, from: start, to: end, monitor: 0, at: 1, springs: springs)
    for i in 1...25 { #expect(motion.frames(at: 1 + Double(i) / 120, landingsOnly: true).isEmpty) }
    #expect(motion.isMoving)
    let landing = try #require(motion.frames(at: 2, landingsOnly: true).first)
    #expect(landing.last && landing.frame == end)
    #expect(motion.frames(at: 3, landingsOnly: true).isEmpty)
    #expect(!motion.isMoving)
}

@Test func horizontalInputDoesNotExtendAResizeOrVerticalFlight() {
    let start = CGRect(x: 0, y: 0, width: 360, height: 100)
    let end = CGRect(x: 100, y: 200, width: 700, height: 600)
    var flight = Flight(from: start, to: end, monitor: 0, velocity: nil, at: 1,
                        position: .view, size: .view, slowdown: 1)
    let original = flight
    for i in 1...30 {
        flight.retarget(to: end.offsetBy(dx: CGFloat(i), dy: 0), at: 1 + Double(i) / 120)
    }
    #expect(flight.w == original.w && flight.h == original.h && flight.y == original.y)
    #expect(flight.frame(at: 1.33).size == end.size)
    #expect(!flight.isDone(at: 1.33))
}

@MainActor @Test func aQueuedStandardFrameCannotReachANewDisplayLink() async throws {
    let motion = Motion()
    defer { motion.cancel() }
    var stale = false
    let sentinel = Double.greatestFiniteMagnitude
    motion.run { _ in }
    motion.scheduleFrame(at: sentinel, after: 0)
    motion.cancel()
    motion.run { if $0 == sentinel { stale = true } }
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
    #expect(!stale)
}

@Test func interruptingTheLastFlightResetsTheCadenceMeasurement() {
    let motion = Motion()
    let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    _ = motion.move(1, from: frame, to: frame.offsetBy(dx: 300, dy: 0), monitor: 0, at: 1, springs: springs)
    _ = motion.frames(at: 1.01)
    _ = motion.frames(at: 1.02)
    motion.stop(1, at: (frame, 0))
    #expect(motion.summary() == nil)
}

@Test func aSharedStripMatchesIndividualSpringsThroughReversalsAndRelease() throws {
    var plan = MotionPlan()
    for id in 1...8 {
        let frame = CGRect(x: id * 400, y: 20, width: 384, height: 600)
        plan.flights[id] = Flight(from: frame, to: frame.offsetBy(dx: -10, dy: 0), monitor: 0,
                                  velocity: nil, at: 1, position: .tracking, size: .view, slowdown: 1)
    }
    let original = plan.flights
    var individual = original
    let grouped = plan.group(monitor: 0, count: 8)
    try #require(grouped)
    for (i, offset) in [-35.0, -175, -365, 280, -15, 340].enumerated() {
        let t = 1 + Double(i + 1) / 60
        plan.track(offset, at: t)
        for (id, f) in original {
            individual[id]?.retarget(to: f.target.offsetBy(dx: offset, dy: 0), at: t)
        }
        plan.sample(at: t + 0.005) { id, _, frame, done in
            #expect(!done)
            #expect(frame == individual[id]?.frame(at: t + 0.005).roundedToPoints)
        }
    }
    var compositor = plan
    plan.ungroup()
    for (id, f) in plan.flights {
        let expected = try #require(individual[id])
        #expect(f.target == expected.target)
        #expect(abs(f.x.velocity(at: 1.11) - expected.x.velocity(at: 1.11)) < 0.000001)
        #expect(abs(f.x.value(at: 1.11) - expected.x.value(at: 1.11)) < 0.000001)
    }
    var landed = 0
    compositor.sample(at: 2) { id, _, frame, done in
        #expect(done && frame == individual[id]?.target)
        landed += 1
    }
    #expect(landed == 8 && compositor.flights.isEmpty)
    #expect(plan.flights.count == 8)
}

@Test func aResizingWindowCannotJoinARigidStrip() {
    let start = CGRect(x: 100, y: 20, width: 300, height: 400)
    var plan = MotionPlan()
    plan.flights[1] = Flight(from: start, to: CGRect(x: 50, y: 20, width: 350, height: 400),
                             monitor: 0, velocity: nil, at: 0, position: .tracking, size: .view, slowdown: 1)
    let grouped = plan.group(monitor: 0, count: 1)
    #expect(!grouped)
    #expect(plan.translation == nil)
}
