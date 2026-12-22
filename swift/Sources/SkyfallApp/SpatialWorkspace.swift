import SwiftUI
import AVFoundation
import Vision

enum WorkspaceApp: String, CaseIterable {
    case calculator = "Calculator", clock = "Clock", dictionary = "Dictionary", chess = "Chess"

    var anchor: CGPoint {
        switch self {
        case .calculator: CGPoint(x: 0.16, y: 0.28)
        case .clock: CGPoint(x: 0.16, y: 0.62)
        case .dictionary: CGPoint(x: 0.84, y: 0.28)
        case .chess: CGPoint(x: 0.84, y: 0.62)
        }
    }

    var tool: DeskTool {
        switch self {
        case .calculator: .focus
        case .clock: .rest
        case .dictionary: .overlay
        case .chess: .shield
        }
    }

    var url: URL { URL(fileURLWithPath: "/System/Applications/\(rawValue).app") }

    var icon: NSImage {
        NSWorkspace.shared.icon(forFile: url.path)
    }
}

@MainActor
final class SpatialWorkspace: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var frame: HandFrame?
    @Published private(set) var running = false
    @Published private(set) var status = "Camera off"
    @Published private(set) var selected: WorkspaceApp?
    @Published private(set) var hover: WorkspaceApp?
    @Published var assistantStarted = false
    @Published var pinchToOpen = false {
        didSet { pinch = PinchSelector() }
    }
    @Published private(set) var opening = false
    @Published private(set) var result: String?
    private var palm: (scale: CGFloat, time: Double)?
    var startAssistant: () -> Void = {}
    @Published private(set) var page = WorkspacePage.apps
    var desk: Bool { page == .desk }
    var browserCommand: (String) -> Void = { _ in }
    private var stroke = BrowserStroke()
    @Published private(set) var handMap = true
    @Published private(set) var timerEnd: Date?
    @Published private(set) var timerTool: DeskTool?
    private var swipe = PageSwipe()
    let veil = DisplayVeil()
    private let camera = HandCamera()
    private let beacon = ReturnBeacon()
    private var launchedPID: pid_t?
    private var recallAfter = 0.0
    private var inputAfter = 0.0
    var interruptAssistant: () -> Void = {}

    private func recall() {
        guard running, let launchedPID,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == launchedPID else { return }
        beacon.hide()
        recallAfter = ProcessInfo.processInfo.systemUptime + 1.2
        interruptAssistant()
        show()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        beacon.hide()
        stroke = BrowserStroke()
        launchedPID = nil
        inputAfter = ProcessInfo.processInfo.systemUptime + 0.35
        pinch = PinchSelector()
    }
    private var window: NSWindow?
    private var generation = 0
    private var pinch = PinchSelector()
    var progress: Double { pinch.progress }
    private var watchdog: Task<Void, Never>?

    func show() {
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 700),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                 backing: .buffered, defer: false)
            veil.didRestore = { [weak self] in
                self?.inputAfter = ProcessInfo.processInfo.systemUptime + 0.6
                self?.result = "Displays restored"
                self?.show()
            }
            beacon.recall = { [weak self] in self?.recall() }
            beacon.stop = { [weak self] in self?.stop() }
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            panel.title = "Christmas"
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.sharingType = .none
            panel.contentView = NSHostingView(rootView: WorkspaceView(workspace: self))
            panel.center()
            window = panel
        }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        swipe = PageSwipe()
        pinch = PinchSelector()
        palm = nil
        hover = nil
    }

    func windowWillClose(_ notification: Notification) { stop() }
    func windowDidMiniaturize(_ notification: Notification) { stop() }

    func stop() {
        beacon.hide()
        stroke = BrowserStroke()
        launchedPID = nil
        swipe = PageSwipe()
        generation += 1
        watchdog?.cancel()
        camera.stop()
        running = false
        frame = nil
        pinch = PinchSelector()
        selected = nil
        result = nil
        palm = nil
        pinchToOpen = false
        hover = nil
        status = "Camera off"
    }

    func start() {
        guard !running else { return }
        running = true
        status = "Starting camera…"
        let id = generation
        Task {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard id == generation else { return }
            guard granted else {
                stop()
                status = "Allow camera access in System Settings"
                return
            }
            camera.start { [weak self] sample in
                guard let self, id == self.generation else { return }
                guard let sample else {
                    self.stop()
                    self.status = "Camera unavailable"
                    return
                }
                self.update(sample)
            }
            watchdog = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                while !Task.isCancelled, let self, id == self.generation {
                    guard let sample = self.frame,
                          ProcessInfo.processInfo.systemUptime - sample.timestamp < 2 else {
                        self.stop()
                        self.status = "Camera stalled · try again"
                        return
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    func switchPage(_ destination: WorkspacePage) {
        guard !veil.active, !opening else { return }
        page = destination
        pinch = PinchSelector()
        inputAfter = ProcessInfo.processInfo.systemUptime + 0.4
        selected = nil
        hover = nil
        result = nil
    }

    func label(_ app: WorkspaceApp) -> String {
        switch page {
        case .desk: app.tool.rawValue
        case .audio: app.audio.title
        case .work: app.workURL.deletingPathExtension().lastPathComponent
        case .apps: app.rawValue
        }
    }

    private func runTool(_ tool: DeskTool) {
        switch tool {
        case .focus, .rest:
            if timerTool == tool {
                timerTool = nil
                timerEnd = nil
                result = "Timer cleared"
            } else {
                timerTool = tool
                timerEnd = Date().addingTimeInterval(tool == .focus ? 1500 : 300)
                result = tool.rawValue + " started"
            }
        case .overlay:
            handMap.toggle()
            result = handMap ? "Hand map on" : "Cursor only"
        case .shield:
            interruptAssistant()
            stop()
            veil.cover()
        }
    }

    func select(_ app: WorkspaceApp, open: Bool) {
        guard !opening, !veil.active, window?.isKeyWindow == true else { return }
        selected = app
        pinch = PinchSelector()
        result = nil
        guard open else { return }
        if desk { runTool(app.tool); return }
        if page == .audio { result = app.sendMediaKey(); return }
        let url = page == .work ? app.workURL : app.url
        let title = label(app)
        opening = true
        result = "Opening " + title + "…"
        let id = generation
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] launched, error in
            let pid = launched?.processIdentifier
            let success = error == nil && launched?.bundleIdentifier != nil && launched?.bundleIdentifier == Bundle(url: url)?.bundleIdentifier
            Task { @MainActor in
                guard let self else { return }
                self.opening = false
                guard self.generation == id else { return }
                if success && self.running {
                    self.launchedPID = pid
                    self.recallAfter = ProcessInfo.processInfo.systemUptime + 0.55
                }
                self.result = success ? "Opened " + title : "Could not open " + title
            }
        }
    }

    private func update(_ sample: HandFrame) {
        guard ProcessInfo.processInfo.systemUptime - sample.timestamp < 0.5 else { return }
        frame = sample
        guard window?.isKeyWindow == true && NSApp.isActive else {
            if let launchedPID, sample.timestamp >= recallAfter,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == launchedPID {
                status = "Hold up an open hand to return"
                if pinchToOpen, assistantStarted, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Safari",
                   let command = stroke.command(sample) { browserCommand(command) }
                beacon.observe(sample, screen: window?.screen)
            } else {
                beacon.hide()
                status = "Gestures paused"
            }
            return
        }
        beacon.hide()
        guard sample.timestamp >= inputAfter else { return }
        if swipe.accept(center: sample.openHandCenter, time: sample.timestamp) {
            let pages = WorkspacePage.allCases
            let index = pages.firstIndex(of: page) ?? 0
            switchPage(pages[(index + swipe.direction + pages.count) % pages.count])
            return
        }
        let target = WorkspaceApp.allCases.first { app in
            guard let tip = sample.tip else { return false }
            return abs(tip.x - app.anchor.x) < 0.115 && abs(tip.y - app.anchor.y) < 0.145
        }
        if let scale = sample.palmScale { palm = (scale, sample.timestamp) }
        if let palm, sample.timestamp - palm.time > 0.8 { self.palm = nil }
        let ratio = sample.pinchRatio(recentPalm: palm?.scale)
        if let app = pinch.update(time: sample.timestamp, tip: sample.tip, ratio: ratio, target: target) {
            select(app, open: pinchToOpen)
            if running { status = "Selected " + label(app) }
            return
        }
        hover = pinch.locked ?? target
        if let app = pinch.locked {
            status = "Pinching " + label(app)
        } else if ratio == nil {
            status = "Show thumb and index finger"
        } else if !pinch.ready {
            status = "Open fingers to rearm"
        } else if let target {
            status = "Pinch for " + label(target)
        } else {
            status = "Point at a card"
        }
    }

}

struct HandOverlay: View {
    let frame: HandFrame
    let showMap: Bool
    private static let chains: [[HandFrame.Joint]] = [
        [.wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip],
        [.wrist, .indexMCP, .indexPIP, .indexDIP, .indexTip],
        [.wrist, .middleMCP, .middlePIP, .middleDIP, .middleTip],
        [.wrist, .ringMCP, .ringPIP, .ringDIP, .ringTip],
        [.wrist, .littleMCP, .littlePIP, .littleDIP, .littleTip]
    ]

    var body: some View {
        Canvas { context, size in
            let points = frame.points.mapValues { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
            var lines = Path()
            for chain in Self.chains {
                for (a, b) in zip(chain, chain.dropFirst()) {
                    if let start = points[a], let end = points[b] {
                        lines.move(to: start)
                        lines.addLine(to: end)
                    }
                }
            }
            if showMap { context.stroke(lines, with: .color(.mint), lineWidth: 2) }
            for (key, p) in points {
                if !showMap && key != .indexTip { continue }
                context.fill(Path(ellipseIn: CGRect(x: p.x-3, y: p.y-3, width: 6, height: 6)), with: .color(.white))
                if key == .indexTip {
                    context.stroke(Path(ellipseIn: CGRect(x: p.x-15, y: p.y-15, width: 30, height: 30)),
                                   with: .color(.mint), lineWidth: 4)
                }
            }
        }
    }
}
