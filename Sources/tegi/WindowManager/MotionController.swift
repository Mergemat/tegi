import AppKit
import QuartzCore
import TegiCore

/// Geometry frozen for a horizontal drag. Keep a snapshot for queries that arrive
/// after a window or display has been removed from the current world.
final class TrackingStrip {
    let world: World
    let monitor: Int
    let geometry: Workspace.ScrollGeometry
    let origin: Double
    let frames: [WindowID: CGRect]

    init?(wm: WindowManager, monitor: Int, view: Double, placements: [WindowID: Placement]) {
        let mon = wm.world.monitors[monitor]
        let ws = mon.workspaces[mon.active]
        let x = mon.area.minX - view
        guard abs(x - x.rounded()) != 0.5, wm.config.gap.rounded() == wm.config.gap else { return nil }
        var frames: [WindowID: CGRect] = [:]
        for column in ws.columns {
            for tile in column.tiles where !column.tabbed || column.activeWindow == tile.id {
                guard let frame = placements[tile.id]?.strip, frame.width.rounded() == frame.width,
                      wm.motion.isFlying(tile.id) else { return nil }
                frames[tile.id] = frame
            }
        }
        guard wm.motion.group(monitor: monitor, count: frames.count) else { return nil }
        world = wm.world
        self.monitor = monitor
        geometry = wm.world.scrollGeometry(monitor: monitor, config: wm.config)
        origin = x.rounded()
        self.frames = frames
    }
}

/// One layout, one spring timeline. The engine owns how those frames reach the screen.
final class MotionController {
    enum Transition {
        case immediate, animated, tracking, fling(velocity: Double, monitor: Int)

        var animates: Bool {
            if case .immediate = self { return false }
            return true
        }

        func velocity(on display: Int, distance: Double, springs: Motion.Springs) -> Double? {
            guard case let .fling(velocity, monitor) = self, monitor == display else { return nil }
            // A release near an edge must not carry the strip past the edge and back.
            let limit = abs(distance) * springs.position.stiffness.squareRoot() / springs.slowdown
            return distance * velocity > 0 ? copysign(min(abs(velocity), limit), velocity) : 0
        }
    }

    private unowned let wm: WindowManager
    private let motion: Motion
    private(set) lazy var direct = DirectMotion(wm)
    private let standard: StandardMotion
    private(set) var engine: MotionMode
    private var lastViews: [Double] = []

    init(_ wm: WindowManager) {
        self.wm = wm
        motion = wm.motion
        standard = StandardMotion(wm)
        engine = standard
        motion.onFlights = { [weak self] plan in self?.engine.publish(plan) }
    }

    func select(direct: Bool) {
        guard engine.presents != direct else { return }
        motion.cancel()
        engine.stop()
        wm.applied.removeAll()
        wm.verified.removeAll()
        wm.unlanded.removeAll()
        // Late AX answers belong to the engine that sent them.
        for id in wm.generation.keys { wm.generation[id, default: 0] += 1 }
        engine = direct ? self.direct : standard
        engine.start()
    }

    func track(_ strip: TrackingStrip) -> Bool {
        let m = strip.monitor
        guard wm.swipe?.axis == .horizontal, wm.swipe?.monitor == m, wm.grab == nil,
              !wm.scenes.values.contains(where: \.isVisible) else { return false }
        let mon = wm.world.monitors[m]
        let view = strip.geometry.activeX + mon.workspaces[mon.active].viewOffset
        let x = mon.area.minX - view
        // Ties round away from zero, so two columns straddling zero can differ by a point.
        guard abs(x - x.rounded()) != 0.5 else { return false }
        let offset = x.rounded() - strip.origin
        guard motion.track(offset, at: max(CACurrentMediaTime(), motion.clock)) else { return false }
        wm.pendingTranslation = (strip, offset)
        lastViews[m] = view
        return true
    }

    func apply(_ placements: [WindowID: Placement], transition: Transition) {
        let now = max(CACurrentMediaTime(), motion.clock)
        let views = wm.world.monitors.indices.map { wm.world.viewPosition(monitor: $0, config: wm.config) }
        engine.sync(familiesChanged: false, placements: placements)
        let previous = wm.homes
        wm.homes = Dictionary(wm.world.monitors.flatMap { $0.workspaces.flatMap { ws in
            ws.columns.flatMap { $0.tiles.map { ($0.id, ws.id) } } + ws.floaters.map { ($0.id, ws.id) }
        } }, uniquingKeysWith: { a, _ in a })
        engine.batch {
            motion.batch {
                for (id, p) in placements {
                    let moved = previous[id].map { $0 != wm.homes[id] } ?? false
                    place(id, p, at: now, views: views, transition: moved ? .immediate : transition)
                }
                motion.forget { placements[$0] == nil }
                if case .tracking = transition, let swipe = wm.swipe, swipe.axis == .horizontal,
                   views.indices.contains(swipe.monitor), motion.isMoving {
                    wm.trackingStrip = TrackingStrip(wm: wm, monitor: swipe.monitor, view: views[swipe.monitor], placements: placements)
                }
            }
        }
        wm.targets = placements
        lastViews = views
        if !engine.presents { wm.watchWindowOrder() }
        if engine.drivesFrames { motion.stopLink() }
        if !motion.isMoving {
            wm.updateRing(at: now)
        } else if !engine.drivesFrames {
            motion.run { [weak self] t in self?.tick(at: t) }
        }
    }

    private func place(_ id: WindowID, _ p: Placement, at now: CFTimeInterval, views: [Double], transition: Transition) {
        guard let win = wm.wins[id], !win.fullScreen, !wm.nativeMoving.contains(id),
              wm.grab?.window != id || wm.grab?.resize == true else { return }
        if win.popup, wm.targets[id].map({ $0.visible == p.visible }) ?? p.visible { return }
        if transition.animates, let to = p.strip,
           let current = motion.current(id, at: now), current.monitor == p.monitor {
            let from = engine.start(id, at: now) ?? current.frame
            if let springs = springs(from: from, to: to, monitor: p.monitor, views: views, transition: transition),
               motion.move(id, from: from, to: to, monitor: p.monitor, at: now,
                           velocity: transition.velocity(on: p.monitor, distance: to.minX - from.minX, springs: springs),
                           springs: springs) {
                engine.flying(id, from: from, to: to)
                return
            }
        }
        motion.stop(id, at: p.strip.map { ($0, p.monitor) })
        wm.send(id, engine.rest(id, p))
    }

    private func springs(from: CGRect, to: CGRect, monitor: Int, views: [Double], transition: Transition) -> Motion.Springs? {
        let a = wm.config.animations
        let scrolled = lastViews.indices.contains(monitor) && views.indices.contains(monitor)
            && abs((from.minX + lastViews[monitor]) - (to.minX + views[monitor])) < 1 && from.minY == to.minY
        let position: SpringParams
        if case .tracking = transition { position = .tracking }
        else if let spring = a.spring(scrolled ? .horizontalViewMovement : .windowMovement) { position = spring }
        else { return nil }
        guard let size = from.size != to.size ? a.spring(.windowResize) : position else { return nil }
        return Motion.Springs(position: position, size: size, slowdown: a.slowdown)
    }

    func tick(at now: CFTimeInterval) {
        guard !wm.paused else { return motion.cancel() }
        var sceneFrames: [UInt32: [WindowID: CGRect]] = [:]
        // Direct motion already sampled the springs on the compositor. Only landings need
        // main-thread work unless a visible scene also needs the intermediate geometry.
        let landingsOnly = engine.drivesFrames && !wm.scenes.values.contains(where: \.isVisible)
        for f in motion.frames(at: now, landingsOnly: landingsOnly) where wm.world.monitors.indices.contains(f.monitor) {
            engine.step(f.id, f.frame, monitor: f.monitor, last: f.last)
            let monitor = wm.world.monitors[f.monitor]
            if engine.liveScenes, wm.scenes[monitor.id]?.isVisible == true {
                let shown = engine.presented(f.id) ?? wm.refusals[f.id]?.apply(to: f.frame) ?? f.frame
                sceneFrames[monitor.id, default: [:]][f.id] = shown.offsetBy(dx: -monitor.area.minX, dy: -monitor.area.minY)
            }
        }
        for (display, frames) in sceneFrames { wm.scenes[display]?.setFrames(frames) }
        wm.updateRing(at: now)
        if !motion.isMoving {
            if let summary = motion.summary() { wm.smoothness = engine.smoothness(summary) }
            wm.onChange()
            wm.scheduleWarmup()
        }
    }
}
