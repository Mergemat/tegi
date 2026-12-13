import AppKit
import QuartzCore
import Testing
import TegiCore
@testable import tegi

// Use an isolated test process with no live apps, Dock grant or IPC socket.
// Measure main-thread work for a continuous drag, including dispatch to the active engine.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["TEGI_BENCH_MOTION"] == "1"))
func benchmarkMotion() throws {
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let worker = AppWorker(.current) { _, _, _ in }
    let element = AXUIElementCreateApplication(getpid())
    for direct in [false, true] {
        for count in [8, 32, 128] {
            var config = Config.builtIn
            config.animations.windowServer = direct
            config.focusRingWidth = 0
            var world = World(monitors: [Monitor(id: 1, screen: screen, area: screen)])
            for id in 1...count { world.insert(id, config: config) }
            world.perform(.focusColumnFirst, config: config)
            let initial = world.layout(config: config)
            let driver = WindowServer.Driver(bounds: { initial[Int($0)]?.strip }, submit: { _, _, _ in })
            let server = WindowServer(driver: driver)
            if direct {
                server.configure(enabled: true)
                _ = server.acceptAuthorization(connection: WindowServer.connectionID)
            }
            let wm = WindowManager(config: config, windowServer: server)
            wm.world = world
            for (id, placement) in initial {
                let info = WindowInfo(windowID: direct ? UInt32(id) : 0, tileable: true, popup: false, floatable: false,
                                      minimized: false, fullscreen: false, frame: placement.strip, title: "test")
                wm.wins[id] = Win(id: id, element: element, worker: worker, info: info, floating: false)
                wm.applied[id] = direct ? placement.strip : placement.frame
                wm.verified.insert(id)
            }
            wm.relayout()
            wm.swipe = Swipe(monitor: 0, origin: 0, axis: .horizontal)
            var samples = [Double]()
            for i in 0..<420 {
                let start = CACurrentMediaTime()
                wm.scrollStrip(monitor: 0, to: Double(i % 200) * 4)
                wm.relayout(transition: .tracking)
                if i >= 20 { samples.append((CACurrentMediaTime() - start) * 1e6) }
            }
            #expect(wm.trackingStrip != nil)
            #expect(wm.targets == wm.layout())
            #expect(wm.motion.isMoving)
            wm.motion.cancel()
            if direct { wm.controller.direct.compositor.endAll() }
            samples.sort()
            print("tracking \(direct ? "direct" : "standard") \(count) windows median \(samples[200]) us p95 \(samples[380]) us")
        }
    }
}
