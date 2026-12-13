import AppKit
import QuartzCore
import TegiCore

/// Publishes window presentations together on the display clock. App geometry updates cannot advance the animation.
final class Compositor: NSObject {
    private let server: WindowServer
    private let lock = NSLock()
    private var thread: Thread!
    private var link: CADisplayLink?
    // Under the lock: what to present.
    private var screens: [CGRect] = []
    private var excluded: Set<CGWindowID> = []
    private var appOwned: Set<CGWindowID> = []
    private var windows: [WindowID: CGWindowID] = [:]
    private var clips: [CGWindowID: CGRect] = [:]
    private var plan = MotionPlan()
    private var moves: [CGWindowID: WindowServer.Presentation] = [:]
    private var shown: [WindowID: WindowServer.Presentation] = [:]
    private var lastFrame: CFTimeInterval?
    private var presented = 0, missed = 0
    private var running = false
    private var notifying = false
    private var committedIdle = true
    private var committedTime: CFTimeInterval = 0
    var onCommit: (CFTimeInterval, Bool) -> Void = { _, _ in }
    var hasDisplayLink: Bool { link != nil }

    // Main thread only. The compositor can keep presenting the previous complete plan
    // while Accessibility and layout prepare the next one.
    private var staging = false
    private var staged: [WindowID: WindowServer.Presentation] = [:]
    private var stagedPlan: MotionPlan?
    /// Frames presented while something moved, and how many came a vsync or more late.
    var frames: (presented: Int, missed: Int) { lock.withLock { (presented, missed) } }

    init(server: WindowServer) {
        self.server = server
        super.init()
        let started = DispatchSemaphore(value: 0)
        thread = Thread {
            // A port keeps the run loop alive between animations, while the display link is paused.
            RunLoop.current.add(NSMachPort(), forMode: .common)
            started.signal()
            RunLoop.current.run()
        }
        thread.name = "tegi compositor"
        thread.qualityOfService = .userInteractive
        thread.start()
        started.wait()
        // NSScreen belongs to the main thread; the link it makes can tick on any run loop.
        guard let screen = NSScreen.main else { return }
        let link = screen.displayLink(target: self, selector: #selector(step))
        link.preferRefreshRate(of: screen)
        link.isPaused = true
        self.link = link
        perform(#selector(attach), on: thread, with: nil, waitUntilDone: true)
    }

    @objc private func attach() { link?.add(to: .current, forMode: .common) }

    // MARK: Main thread

    func update(world: World, windows: [WindowID: CGWindowID], excluded: Set<CGWindowID> = [],
                clips: [CGWindowID: CGRect] = [:], appOwned: Set<CGWindowID> = [], familiesChanged: Bool = false) {
        let screens = world.monitors.map(\.screen)
        lock.withLock {
            self.screens = screens
            // A horizontal scroll only changes the strip. Reacquiring every window here
            // would block both threads on a synchronous transaction for every input sample.
            guard familiesChanged || windows != self.windows || excluded != self.excluded ||
                  clips != self.clips || appOwned != self.appOwned else { return }
            let managed = Set(windows.values)
            server.manage(managed, excluding: excluded, clips: clips, appOwned: appOwned)
            for (id, window) in self.windows where windows[id] != window { shown[id] = nil; plan.flights[id] = nil }
            moves = moves.filter { managed.contains($0.key) }
            for window in moves.keys { moves[window]?.clip = clips[window] }
            self.windows = windows
            self.clips = clips
            self.excluded = excluded
            self.appOwned = appOwned
        }
    }

    func batch(_ updates: () -> Void) {
        guard !staging else { return updates() }
        staging = true
        updates()
        staging = false
        flush()
    }

    func fly(_ plan: MotionPlan) {
        stagedPlan = plan
        if !staging { flush() }
    }

    func place(_ id: WindowID, frame: CGRect, clip: CGRect?) {
        staged[id] = WindowServer.Presentation(frame: frame, clip: clip)
        if !staging { flush() }
    }

    private func flush() {
        let wakeLink = lock.withLock {
            if let stagedPlan { plan = stagedPlan }
            for (id, presentation) in staged {
                guard let window = windows[id], shown[id] != presentation else { continue }
                clips[window] = presentation.clip
                shown[id] = presentation
                moves[window] = presentation
            }
            // One wake per idle-to-moving transition, even if many retargets
            // arrive before the compositor thread gets to its run loop.
            guard !running, !moves.isEmpty || !plan.flights.isEmpty else { return false }
            running = true
            return true
        }
        staged.removeAll(keepingCapacity: true)
        stagedPlan = nil
        if wakeLink { wake() }
    }

    func endAll() {
        lock.withLock {
            plan = MotionPlan()
            moves = [:]
            shown = [:]
            clips = [:]
            windows = [:]
            lastFrame = nil
            server.releaseAll()
        }
    }

    func release(_ id: WindowID) {
        lock.withLock {
            shown[id] = nil
            plan.flights[id] = nil
            if let window = windows.removeValue(forKey: id) {
                clips[window] = nil
                moves[window] = nil
                server.release([window])
            }
        }
    }

    func origin(of id: WindowID) -> CGPoint? { lock.withLock { shown[id]?.frame.origin } }

    // MARK: Compositor thread

    private func wake() {
        perform(#selector(resume), on: thread, with: nil, waitUntilDone: false)
    }

    /// A paused link's first frame comes up to two vsyncs after the key that started the motion; this one goes now.
    @objc private func resume() {
        guard let link, link.isPaused else { return }
        link.isPaused = false
        if present(at: CACurrentMediaTime() + link.duration, frame: link.duration) { link.isPaused = true }
    }

    @objc private func step(_ link: CADisplayLink) {
        if present(at: link.targetTimestamp, frame: link.duration) { link.isPaused = true }
    }

    /// Returns whether there's nothing left to present.
    @discardableResult private func present(at t: CFTimeInterval, frame duration: CFTimeInterval) -> Bool {
        lock.lock()
        let moving = !plan.flights.isEmpty
        if moving {
            // The immediate first sample can lead the first display callback.
            if let lastFrame, t <= lastFrame { lock.unlock(); return false }
            if let lastFrame, t - lastFrame > duration * 1.5 { missed += 1 }
            presented += 1
            lastFrame = t
        } else {
            lastFrame = nil
        }
        var batch = moves
        moves = [:]
        plan.sample(at: t) { id, flight, frame, done in
            guard let window = windows[id], screens.indices.contains(flight.monitor) else { return }
            let presentation = WindowServer.Presentation(frame: frame, clip: clips[window] ?? screens[flight.monitor], resizeTo: done ? nil : flight.target.size)
            if shown[id] != presentation {
                batch[window] = presentation
                shown[id] = presentation
            }
        }
        if !batch.isEmpty { server.submit(batch) }
        let idle = plan.flights.isEmpty && moves.isEmpty
        var notify = false
        if idle { lastFrame = nil; running = false }
        if moving || !batch.isEmpty {
            committedTime = t
            committedIdle = idle
            if !notifying { notifying = true; notify = true }
        }
        lock.unlock()
        if notify {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let (time, idle) = self.lock.withLock { self.notifying = false; return (self.committedTime, self.committedIdle) }
                onCommit(time, idle)
            }
        }
        return idle
    }
}
