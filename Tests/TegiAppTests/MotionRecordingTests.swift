import AppKit
import AVFoundation
import ScreenCaptureKit
import Testing
import TegiCore
@testable import tegi

// Opt in with TEGI_RECORD_MOTION=/absolute/output/directory and run this test alone.
// Only the numbered windows owned by this test are included in the capture.
@available(macOS 15, *)
private final class Recorder: NSObject, SCRecordingOutputDelegate {
    let finished = DispatchSemaphore(value: 0)
    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) { finished.signal() }
    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Issue.record(error)
        finished.signal()
    }
}

@MainActor private func makeTile(_ id: Int, frame: CGRect, direct: Bool) -> NSWindow {
    let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.animationBehavior = .none
    window.ignoresMouseEvents = true
    window.title = "tegi motion \(id)"
    let colors = [0.58, 0.035, 0.42, 0.75, 0.115]
    window.backgroundColor = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1)
    let content = window.contentView!
    let color = NSColor(calibratedHue: colors[id - 1], saturation: 0.58, brightness: 1, alpha: 1)
    for (text, size, y) in [("tegi   /   \(direct ? "Direct" : "Standard")", 22.0, 0.82), ("0\(id)", 140.0, 0.41), ("Column \(id) of 5", 22.0, 0.14)] {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: .semibold)
        label.textColor = size > 30 ? color : .white
        label.sizeToFit()
        label.frame.origin = CGPoint(x: 50, y: y * frame.height)
        content.addSubview(label)
    }
    window.setFrame(frame, display: true)
    window.orderBack(nil)
    return window
}

@available(macOS 15, *)
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["TEGI_RECORD_MOTION"] != nil))
func recordMotion() async throws {
    let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["TEGI_RECORD_MOTION"]))
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApp.finishLaunching()
    for direct in [false, true] {
        let name = direct ? "direct" : "standard"
        let url = directory.appendingPathComponent("\(name).mp4")
        try #require(!FileManager.default.fileExists(atPath: url.path))
        let screen = try #require(NSScreen.main)
        let width = min(screen.frame.width, 1440)
        let region = CGRect(x: 0, y: 60, width: width, height: floor(min(width * 9/16, screen.frame.height - 130)))
        var config = Config.builtIn
        config.animations.windowServer = direct
        config.defaultColumnWidth = 0.56
        config.focusRingWidth = 0
        let server = WindowServer()
        // The window server allows a process to present its own windows without a Dock helper.
        if direct {
            server.configure(enabled: true)
            _ = server.acceptAuthorization(connection: WindowServer.connectionID)
        }
        let wm = WindowManager(config: config, windowServer: server)
        wm.world = World(monitors: [Monitor(id: screen.displayID, screen: region, area: region)])
        for id in 1...5 { wm.world.insert(id, config: config) }
        wm.world.perform(.focusColumnFirst, config: config)
        let initial = wm.layout()
        let windows = try (1...5).map { id in
            let frame = try #require(initial[id]?.strip)
            return makeTile(id, frame: CGRect(x: 0, y: 80, width: frame.width, height: frame.height), direct: direct)
        }
        defer {
            wm.motion.cancel()
            if direct { wm.controller.direct.compositor.endAll() }
            windows.forEach { $0.close() }
        }
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(200))
        // Self-directed AX calls have to execute on the main thread on macOS.
        let worker = AppWorker(.current, queue: .main) { _, _, _ in }
        for element in worker.app.windows {
            guard let info = element.info(), let index = windows.firstIndex(where: { $0.windowNumber == info.windowID }) else { continue }
            let id = index + 1
            wm.wins[id] = Win(id: id, element: element, worker: worker, info: info, floating: false)
            wm.cornersOnScreen.insert(id)
        }
        try #require(wm.wins.count == 5)
        let content = try await SCShareableContent.currentProcess
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let ids = Set(windows.map { CGWindowID($0.windowNumber) })
        let tiles = content.windows.filter { ids.contains($0.windowID) }
        try #require(tiles.count == windows.count)
        let filter = SCContentFilter(display: display, including: tiles)
        let settings = SCStreamConfiguration()
        settings.showsCursor = false
        settings.sourceRect = region
        settings.width = Int(region.width)
        settings.height = Int(region.height)
        let background = CGColor(gray: 0.21, alpha: 1)
        defer { withExtendedLifetime(background) {} }
        settings.backgroundColor = background
        settings.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        let stream = SCStream(filter: filter, configuration: settings, delegate: nil)
        let recording = SCRecordingOutputConfiguration()
        recording.outputURL = url
        let recorder = Recorder()
        let output = SCRecordingOutput(configuration: recording, delegate: recorder)
        try stream.addRecordingOutput(output)
        wm.relayout()
        try await Task.sleep(for: .milliseconds(500))
        try await stream.startCapture()
        try await Task.sleep(for: .milliseconds(350))
        let start = CACurrentMediaTime()
        let initialCommits = server.frames
        let right = Command.focusColumnRight, left = Command.focusColumnLeft
        for (command, delay) in [(right, 550), (right, 500), (right, 130), (right, 550), (left, 160),
                                 (left, 120), (left, 450), (right, 110), (left, 500), (left, 550)] {
            wm.world.perform(command, config: config)
            wm.relayout()
            try await Task.sleep(for: .milliseconds(delay))
        }
        // Drag across several columns, reverse twice without releasing, and return.
        wm.scrolled(.began)
        var grouped = 0
        for step in 0..<180 {
            let dx = step < 70 || (110..<130).contains(step) ? -17.0 : 17.0
            wm.scrolled(.changed(dx: dx, dy: 0, time: CACurrentMediaTime()))
            try await Task.sleep(for: .milliseconds(8))
            if wm.trackingStrip != nil { grouped += 1 }
        }
        #expect(grouped > 0)
        #expect(wm.targets == wm.layout())
        try await Task.sleep(for: .milliseconds(200))
        wm.scrolled(.ended(time: CACurrentMediaTime()))
        try await Task.sleep(for: .milliseconds(450))
        print(name, "shared spring samples", grouped, "of 180")
        try await stream.stopCapture()
        let completion = recorder.finished
        let finished = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: completion.wait(timeout: .now() + 5) == .success) }
        }
        try #require(finished)
        let video = AVURLAsset(url: url)
        let duration = try await video.load(.duration)
        #expect(duration.seconds > 3)
        #expect(wm.world.focusedWindow == 1)
        #expect(!wm.motion.isMoving)
        #expect(wm.mode.problem == nil)
        let end = try #require(windowBounds(CGWindowID(windows[0].windowNumber)))
        let target = try #require(initial[1]?.strip)
        #expect(abs(end.minX - target.minX) < 5)
        print(name, CACurrentMediaTime() - start, "seconds", server.frames - initialCommits, "commits", wm.timing ?? "")
        if direct { print("Compositor", wm.controller.direct.compositor.frames) }
    }
}
