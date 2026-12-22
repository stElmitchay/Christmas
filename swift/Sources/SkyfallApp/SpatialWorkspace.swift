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
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 670),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                 backing: .buffered, defer: false)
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
        pinch = PinchSelector()
        palm = nil
        hover = nil
    }

    func windowWillClose(_ notification: Notification) { stop() }
    func windowDidMiniaturize(_ notification: Notification) { stop() }

    func stop() {
        beacon.hide()
        launchedPID = nil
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

    func select(_ app: WorkspaceApp, open: Bool) {
        guard !opening, window?.isKeyWindow == true else { return }
        selected = app
        pinch = PinchSelector()
        result = nil
        guard open else { return }
        opening = true
        result = "Opening " + app.rawValue + "…"
        let id = generation
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: app.url, configuration: configuration) { [weak self] launched, error in
            let pid = launched?.processIdentifier
            let success = error == nil && launched?.bundleURL?.standardizedFileURL.path == app.url.path
            Task { @MainActor in
                guard let self else { return }
                self.opening = false
                guard self.generation == id else { return }
                if success && self.running {
                    self.launchedPID = pid
                    self.recallAfter = ProcessInfo.processInfo.systemUptime + 0.55
                }
                self.result = success ? "Opened " + app.rawValue : "Could not open " + app.rawValue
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
                beacon.observe(sample, screen: window?.screen)
            } else {
                beacon.hide()
                status = "Gestures paused"
            }
            return
        }
        beacon.hide()
        guard sample.timestamp >= inputAfter else { return }
        let target = WorkspaceApp.allCases.first { app in
            guard let tip = sample.tip else { return false }
            return abs(tip.x - app.anchor.x) < 0.115 && abs(tip.y - app.anchor.y) < 0.145
        }
        if let scale = sample.palmScale { palm = (scale, sample.timestamp) }
        if let palm, sample.timestamp - palm.time > 0.8 { self.palm = nil }
        let ratio = sample.pinchRatio(recentPalm: palm?.scale)
        if let app = pinch.update(time: sample.timestamp, tip: sample.tip, ratio: ratio, target: target) {
            select(app, open: pinchToOpen)
            status = "Selected " + app.rawValue
            return
        }
        hover = pinch.locked ?? target
        if let app = pinch.locked {
            status = "Pinching " + app.rawValue
        } else if ratio == nil {
            status = "Show thumb and index finger"
        } else if !pinch.ready {
            status = "Open fingers to rearm"
        } else if let target {
            status = "Pinch for " + target.rawValue
        } else {
            status = "Point at a card"
        }
    }

}

private struct WorkspaceView: View {
    @ObservedObject var workspace: SpatialWorkspace
    private var hint: String {
        if workspace.pinchToOpen { return "Pinch a card to launch. Hold an open hand to return." }
        return "Pinch selects. Click a card to open it."
    }

    private let mint = Color(red: 0.42, green: 0.95, blue: 0.79)

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Image(systemName: "snowflake").foregroundStyle(mint)
                Text("Christmas").font(.title2.bold())
                Spacer()
                Text(workspace.status).font(.callout.monospacedDigit())
                Button(workspace.running ? "Stop camera" : "Start camera") {
                    if workspace.running { workspace.stop() } else { workspace.start() }
                }
            }
            GeometryReader { geo in
                let size = geo.size
                ZStack {
                    RadialGradient(colors: [Color.teal.opacity(0.35), Color.black.opacity(0.5)],
                                   center: .center, startRadius: 0, endRadius: 420)
                    if let frame = workspace.frame {
                        Image(decorative: frame.image, scale: 1).resizable()
                    } else {
                        VStack(spacing: 14) {
                            Image(systemName: "hand.pinch").font(.system(size: 44)).foregroundStyle(mint)
                            Text("Your spatial workspace").font(.title2.bold())
                            Text("Start the camera or click a card.\nVideo stays on this Mac.")
                                .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(WorkspaceApp.allCases, id: \.self) { app in
                        let selected = workspace.selected == app
                        let hover = workspace.hover == app
                        Button { workspace.select(app, open: true) } label: {
                            VStack {
                                Image(nsImage: app.icon).resizable().frame(width: 52, height: 52)
                                Text(app.rawValue).font(.headline)
                            }
                            .frame(width: size.width * 0.23, height: size.height * 0.29)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
                            .overlay(alignment: .topTrailing) {
                                if hover && workspace.progress > 0 {
                                    Circle().trim(from: 0, to: workspace.progress)
                                        .stroke(mint, lineWidth: 4).rotationEffect(.degrees(-90))
                                        .frame(width: 24, height: 24).padding(10)
                                } else if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.title2).foregroundStyle(mint).padding(8)
                                }
                            }
                            .overlay(RoundedRectangle(cornerRadius: 22)
                                .stroke(selected ? mint : .white.opacity(hover ? 0.95 : 0.18), lineWidth: hover || selected ? 3 : 1))
                        }
                        .buttonStyle(.plain)
                        .position(x: size.width * app.anchor.x, y: size.height * app.anchor.y)
                    }
                    if let frame = workspace.frame {
                        HandOverlay(frame: frame).allowsHitTesting(false)
                    }
                }
            }
            .aspectRatio(4/3, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 25))
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(workspace.result ?? workspace.selected.map { $0.rawValue + " selected" } ?? "Point at a card and pinch").font(.headline)
                    Text(hint).foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                Toggle("Pinch to open", isOn: $workspace.pinchToOpen)
                    .toggleStyle(.switch)
                    .help("Launch only the four system apps shown here. Independent of assistant Live mode.")
                if !workspace.assistantStarted {
                    Button("Start assistant") { workspace.startAssistant() }
                }
            }
        }
        .padding(22).frame(minWidth: 640, minHeight: 560)
        .background(Color(red: 0.035, green: 0.07, blue: 0.11))
        .preferredColorScheme(.dark)
    }
}

private struct HandOverlay: View {
    let frame: HandFrame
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
            context.stroke(lines, with: .color(.mint), lineWidth: 2)
            for (key, p) in points {
                context.fill(Path(ellipseIn: CGRect(x: p.x-3, y: p.y-3, width: 6, height: 6)), with: .color(.white))
                if key == .indexTip {
                    context.stroke(Path(ellipseIn: CGRect(x: p.x-15, y: p.y-15, width: 30, height: 30)),
                                   with: .color(.mint), lineWidth: 4)
                }
            }
        }
    }
}
