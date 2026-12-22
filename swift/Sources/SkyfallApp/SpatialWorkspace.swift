import SwiftUI
import AVFoundation
import Vision

enum WorkspaceApp: String, CaseIterable {
    case calculator = "Calculator", clock = "Clock", dictionary = "Dictionary", chess = "Chess"

    var anchor: CGPoint {
        switch self {
        case .calculator: CGPoint(x: 0.16, y: 0.28)
        case .clock: CGPoint(x: 0.16, y: 0.72)
        case .dictionary: CGPoint(x: 0.84, y: 0.28)
        case .chess: CGPoint(x: 0.84, y: 0.72)
        }
    }

    var icon: NSImage {
        NSWorkspace.shared.icon(forFile: "/System/Applications/\(rawValue).app")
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
    @Published var live = false
    var startAssistant: () -> Void = {}
    var submit: (WorkspaceApp) -> Bool = { _ in false }
    private let camera = HandCamera()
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
            panel.title = "Christmas"
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.sharingType = .none
            panel.contentView = NSHostingView(rootView: WorkspaceView(workspace: self))
            panel.center()
            window = panel
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        pinch = PinchSelector()
        hover = nil
    }

    func windowWillClose(_ notification: Notification) { stop() }
    func windowDidMiniaturize(_ notification: Notification) { stop() }

    func stop() {
        generation += 1
        watchdog?.cancel()
        camera.stop()
        running = false
        frame = nil
        pinch = PinchSelector()
        selected = nil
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

    func select(_ app: WorkspaceApp) {
        selected = app
        pinch = PinchSelector()
    }

    private func update(_ sample: HandFrame) {
        guard ProcessInfo.processInfo.systemUptime - sample.timestamp < 0.5 else { return }
        frame = sample
        guard window?.isKeyWindow == true else {
            status = "Click here to resume gestures"
            return
        }
        let target = WorkspaceApp.allCases.first { app in
            guard let tip = sample.tip else { return false }
            return abs(tip.x - app.anchor.x) < 0.115 && abs(tip.y - app.anchor.y) < 0.145
        }
        let ratio = sample.pinchRatio
        if let app = pinch.update(time: sample.timestamp, tip: sample.tip, ratio: ratio, target: target) {
            select(app)
            status = "Selected " + app.rawValue
            return
        }
        hover = pinch.locked ?? target
        if let app = pinch.locked {
            status = "Pinching " + app.rawValue
        } else if ratio == nil {
            status = "Show thumb, index and palm"
        } else if !pinch.ready {
            status = "Open fingers to rearm"
        } else if let target {
            status = "Pinch for " + target.rawValue
        } else {
            status = "Point at a card"
        }
    }

    func sendSelection() {
        guard let selected, window?.isKeyWindow == true else { return }
        if submit(selected) { self.selected = nil }
    }
}

private struct WorkspaceView: View {
    @ObservedObject var workspace: SpatialWorkspace
    private var hint: String {
        guard workspace.selected != nil else { return "Hold until the checkmark appears, then release." }
        guard workspace.assistantStarted else { return "Start the assistant to preview or open the app." }
        return workspace.live ? "Confirm with Request open." : "Preview only. Enable Live mode to open apps."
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
                        Button { workspace.select(app) } label: {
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
                    Text(workspace.selected.map { $0.rawValue + " selected" } ?? "Point at a card and pinch").font(.headline)
                    Text(hint).foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                if workspace.assistantStarted {
                    Button(workspace.live ? "Request open" : "Preview request") { workspace.sendSelection() }
                        .disabled(workspace.selected == nil)
                } else {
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
