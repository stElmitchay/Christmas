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
    @Published private(set) var page = WorkspacePage.apps
    @Published private(set) var handMap = true
    @Published private(set) var timerEnd: Date?
    @Published private(set) var timerTool: DeskTool?

    // Policy router & Ghost Shield vertical slice state (Scene 1)
    @Published private(set) var router = ChristmasRouter()
    @Published private(set) var evidenceMode: EvidenceMode = .unverified
    @Published var selectedScenario: GhostShieldScenario = .walkA
    @Published private(set) var replayRunning = false
    @Published private(set) var replayClock: Double = 0
    @Published private(set) var comparisonSummaries: [GhostShieldReplaySummary] = []

    // Office intelligence & walk-up briefing state (Scene 2)
    @Published private(set) var officeTracker = OfficeTracker()
    @Published private(set) var officeForecast = OfficeForecaster.evaluate()
    @Published private(set) var officeReplayRunning = false
    @Published private(set) var briefingText: String?

    // Cross-room signal & physical actions state (Scene 4)
    @Published var selectedRoomPreset: RoomPreset = .lightFocus
    @Published private(set) var roomAdapter = RoomAdapterState()
    @Published private(set) var crossRoomAssessment: CrossRoomAssessment = .idle
    @Published private(set) var crossRoomRunning = false
    @Published private(set) var armedUntil: Date?

    var desk: Bool { page == .desk }
    var startAssistant: () -> Void = {}
    var browserCommand: (String) -> Void = { _ in }
    var interruptAssistant: () -> Void = {}

    let veil = DisplayVeil()
    private let speaker = LocalBriefingSpeaker()
    private var palm: (scale: CGFloat, time: Double)?
    private var stroke = BrowserStroke()
    private var swipe = PageSwipe()
    private let camera = HandCamera()
    private let beacon = ReturnBeacon()
    private var launchedPID: pid_t?
    private var recallAfter = 0.0
    private var inputAfter = 0.0
    private var window: NSWindow?
    private var generation = 0
    private var pinch = PinchSelector()
    var progress: Double { pinch.progress }
    private var watchdog: Task<Void, Never>?
    private var replayTask: Task<Void, Never>?
    private var officeTask: Task<Void, Never>?
    private var roomTask: Task<Void, Never>?
    private var manualSequence: UInt64 = 0

    private func nextManualSequence() -> UInt64 {
        manualSequence += 1
        return manualSequence
    }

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

    func show() {
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 760),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                 backing: .buffered, defer: false)
            veil.didRestore = { [weak self] in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.router.shieldActive {
                    let event = ChristmasEvent(
                        sessionID: "manual-control",
                        sequence: self.nextManualSequence(),
                        source: .manual,
                        mode: .live,
                        captureTime: now,
                        receiptTime: now,
                        expiresAt: now + 5,
                        confidence: 1.0,
                        payload: .manualRestore
                    )
                    _ = self.router.ingest(event, now: now)
                }
                self.inputAfter = now + 0.6
                self.result = "Displays restored"
                self.show()
            }
            veil.onCoverageChange = { [weak self] connected, covered in
                guard let self else { return }
                self.router.recordDisplayCoverage(
                    connected: connected,
                    covered: covered,
                    at: ProcessInfo.processInfo.systemUptime
                )
            }
            beacon.recall = { [weak self] in self?.recall() }
            beacon.stop = { [weak self] in self?.emergencyStop() }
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
        if !replayRunning && !officeReplayRunning && !crossRoomRunning {
            evidenceMode = .unverified
        }
    }

    /// Independent emergency stop: halts camera, replays, briefings, armed room controls and assistant.
    /// Deliberately preserves any active Ghost Shield veil until owner restoration.
    func emergencyStop() {
        replayTask?.cancel()
        replayTask = nil
        replayRunning = false
        officeTask?.cancel()
        officeTask = nil
        officeReplayRunning = false
        roomTask?.cancel()
        roomTask = nil
        crossRoomRunning = false
        armedUntil = nil
        speaker.stop()
        stop()
        interruptAssistant()
        let now = ProcessInfo.processInfo.systemUptime
        let event = ChristmasEvent(
            sessionID: "manual-control",
            sequence: nextManualSequence(),
            source: .manual,
            mode: .live,
            captureTime: now,
            receiptTime: now,
            expiresAt: now + 5,
            confidence: 1.0,
            payload: .manualStop
        )
        _ = router.ingest(event, now: now)
        result = veil.active ? "Stopped automation · Ghost Shield kept active" : "Emergency stop executed"
    }

    func activateManualShield() {
        let now = ProcessInfo.processInfo.systemUptime
        let event = ChristmasEvent(
            sessionID: "manual-control",
            sequence: nextManualSequence(),
            source: .manual,
            mode: .live,
            captureTime: now,
            receiptTime: now,
            expiresAt: now + 5,
            confidence: 1.0,
            payload: .manualShield
        )
        let effect = router.ingest(event, now: now)
        applyEffect(effect)
    }

    func restoreVeil() {
        if veil.active {
            veil.restore()
        } else {
            let now = ProcessInfo.processInfo.systemUptime
            let event = ChristmasEvent(
                sessionID: "manual-control",
                sequence: nextManualSequence(),
                source: .manual,
                mode: .live,
                captureTime: now,
                receiptTime: now,
                expiresAt: now + 5,
                confidence: 1.0,
                payload: .manualRestore
            )
            _ = router.ingest(event, now: now)
        }
    }

    // MARK: Scene 1 · Ghost Shield synthetic replay

    func runComparisonDryRun() {
        evidenceMode = .synthetic
        comparisonSummaries = GhostShieldScenario.allCases.map { ChristmasRouter.replayDeterministic($0) }
        result = "Synthetic replay compared Walks A, B and C (no live actions)"
    }

    func startGhostShieldReplay(_ scenario: GhostShieldScenario, activateVeil: Bool) {
        replayTask?.cancel()
        router.resumeFromStopped()
        router.predictor.reset()
        selectedScenario = scenario
        replayRunning = true
        replayClock = 0
        evidenceMode = .synthetic
        result = "Replaying \(scenario.rawValue) (SYNTHETIC)…"
        let sessionID = "gs01-\(UUID().uuidString.prefix(8))"
        let events = scenario.events(sessionID: sessionID)
        replayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for event in events {
                if Task.isCancelled { break }
                self.replayClock = event.captureTime
                let effect = self.router.ingest(event, now: event.receiptTime)
                if case .activateVeil = effect {
                    if activateVeil {
                        self.applyEffect(effect)
                    } else {
                        self.result = "\(scenario.rawValue): predicted shield at \(String(format: "%.1f", event.captureTime))s (dry run)"
                    }
                    break
                }
                try? await Task.sleep(for: .milliseconds(70))
            }
            self.replayRunning = false
            if !self.veil.active, !Task.isCancelled {
                self.result = "\(scenario.rawValue) complete · veil stayed quiet (SYNTHETIC)"
            }
        }
    }

    // MARK: Scene 2 · Office intelligence & walk-up briefing

    func startOfficeReplay() {
        officeTask?.cancel()
        router.resumeFromStopped()
        officeTracker.reset()
        officeForecast = OfficeForecaster.evaluate(mode: .synthetic)
        officeReplayRunning = true
        evidenceMode = .synthetic
        briefingText = nil
        result = "Replaying synthetic room session (anonymous tracks)…"
        let points = OfficeReplayScenario.syntheticSession()
        officeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for point in points {
                if Task.isCancelled { break }
                self.officeTracker.ingest(point)
                try? await Task.sleep(for: .milliseconds(160))
            }
            self.officeReplayRunning = false
            if !Task.isCancelled {
                self.result = "Synthetic room session complete · \(self.officeTracker.metrics.entries) entries, \(self.officeTracker.metrics.exits) exits"
            }
        }
    }

    func requestWalkUpBriefing() {
        router.resumeFromStopped()
        let now = ProcessInfo.processInfo.systemUptime
        let event = ChristmasEvent(
            sessionID: "manual-control",
            sequence: nextManualSequence(),
            source: .manual,
            mode: officeTracker.metrics.mode,
            captureTime: now,
            receiptTime: now,
            expiresAt: now + 5,
            confidence: 1.0,
            payload: .officeBriefingRequest
        )
        let effect = router.ingest(event, now: now)
        applyEffect(effect)
    }

    // MARK: Scene 4 · Cross-room signal & physical actions

    func armSelectedRoomPreset(durationSeconds: Double = 60) {
        router.resumeFromStopped()
        let now = ProcessInfo.processInfo.systemUptime
        let event = ChristmasEvent(
            sessionID: "manual-control",
            sequence: nextManualSequence(),
            source: .manual,
            mode: .live,
            captureTime: now,
            receiptTime: now,
            expiresAt: now + 5,
            confidence: 1.0,
            payload: .armRoom(preset: selectedRoomPreset, armExpiresAt: now + durationSeconds)
        )
        _ = router.ingest(event, now: now)
        if router.armedPreset != nil {
            armedUntil = Date().addingTimeInterval(durationSeconds)
            result = "Armed \(selectedRoomPreset.rawValue) for \(Int(durationSeconds))s"
        } else {
            result = router.receipts.first?.reason ?? "Could not arm preset"
        }
    }

    func disarmRoomPreset() {
        let now = ProcessInfo.processInfo.systemUptime
        let event = ChristmasEvent(
            sessionID: "manual-control",
            sequence: nextManualSequence(),
            source: .manual,
            mode: .live,
            captureTime: now,
            receiptTime: now,
            expiresAt: now + 5,
            confidence: 1.0,
            payload: .disarmRoom
        )
        _ = router.ingest(event, now: now)
        armedUntil = nil
        result = "Cross-room preset disarmed"
    }

    func runCrossRoomScenario(_ scenario: CrossRoomScenario) {
        roomTask?.cancel()
        crossRoomRunning = true
        crossRoomAssessment = .idle
        evidenceMode = .synthetic
        result = "Replaying cross-room pose: \(scenario.rawValue) (SYNTHETIC)…"
        let samples = scenario.samples()
        let preset = selectedRoomPreset
        let sessionID = "room-\(UUID().uuidString.prefix(8))"
        roomTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var detector = CrossRoomDetector()
            var seq: UInt64 = 0
            for sample in samples {
                if Task.isCancelled { break }
                let assessment = detector.update(sample)
                self.crossRoomAssessment = assessment
                if case let .triggered(hold, height) = assessment {
                    seq += 1
                    let now = ProcessInfo.processInfo.systemUptime
                    let event = ChristmasEvent(
                        sessionID: sessionID,
                        sequence: seq,
                        source: .syntheticReplay,
                        mode: .synthetic,
                        captureTime: now,
                        receiptTime: now,
                        expiresAt: now + 2.0,
                        confidence: 0.94,
                        payload: .crossRoomSignal(preset: preset, holdSeconds: hold, torsoNormalizedHeight: height)
                    )
                    let effect = self.router.ingest(event, now: now)
                    self.applyEffect(effect)
                    if effect == .none, let reason = self.router.receipts.first?.reason {
                        self.result = reason
                    }
                    break
                }
                try? await Task.sleep(for: .milliseconds(70))
            }
            self.crossRoomRunning = false
            if !Task.isCancelled {
                switch self.crossRoomAssessment {
                case .ordinaryStretchIgnored:
                    self.result = "Ordinary stretch ignored — no action taken (SYNTHETIC)"
                case .rejectedCropped:
                    self.result = "Cropped upper body rejected — no action taken (SYNTHETIC)"
                case .rejectedAmbiguousGroup:
                    self.result = "Ambiguous multi-person frame rejected (SYNTHETIC)"
                default:
                    break
                }
            }
        }
    }

    // MARK: Effect dispatch (owned exclusively by router output)

    func applyEffect(_ effect: RouterEffect) {
        switch effect {
        case .none:
            break
        case let .activateVeil(mode, reason, leadTime):
            replayTask?.cancel()
            replayTask = nil
            replayRunning = false
            officeTask?.cancel()
            officeTask = nil
            officeReplayRunning = false
            roomTask?.cancel()
            roomTask = nil
            crossRoomRunning = false
            armedUntil = nil
            speaker.stop()
            interruptAssistant()
            stop()
            evidenceMode = mode
            veil.cover(mode: mode, reason: reason, leadTime: leadTime)
            result = "\(reason) (\(mode.rawValue))"
        case .restoreVeil:
            if veil.active { veil.restore() }
        case .stopAutomation:
            speaker.stop()
            armedUntil = nil
            stop()
            interruptAssistant()
        case let .executeRoomPreset(preset, mode):
            armedUntil = nil
            roomAdapter.lastPresetExecuted = preset
            switch preset {
            case .lightFocus:
                roomAdapter.simulatedLampOn.toggle()
                roomAdapter.simulatedLampLabel = roomAdapter.simulatedLampOn
                    ? "Warm Focus 65% (SIMULATED)" : "Off (SIMULATED)"
            case .meetingStatus:
                roomAdapter.simulatedMeetingStatus = "In meeting · 30m (SIMULATED — local only)"
            case .focusTimer:
                timerTool = .focus
                timerEnd = Date().addingTimeInterval(1500)
            case .ghostShield:
                break
            }
            result = "\(preset.rawValue) executed (\(mode.rawValue)) · disarmed"
        case .speakBriefing:
            let text = OfficeBriefing.summaryText(metrics: officeTracker.metrics, forecast: officeForecast)
            briefingText = text
            speaker.speak(text)
            result = "Playing local 5s walk-up briefing"
        }
    }

    // MARK: Camera & gesture workspace (Scene 3)

    func start() {
        guard !running else { return }
        router.resumeFromStopped()
        running = true
        evidenceMode = .live
        status = "Starting camera…"
        let id = generation
        Task { @MainActor [weak self] in
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard let self, id == self.generation else { return }
            guard granted else {
                self.stop()
                self.status = "Allow camera access in System Settings"
                return
            }
            self.camera.start { [weak self] sample in
                guard let self, id == self.generation else { return }
                guard let sample else {
                    self.stop()
                    self.status = "Camera unavailable"
                    return
                }
                self.update(sample)
            }
            self.watchdog = Task { @MainActor [weak self] in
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
        case .apps, .office, .room: app.rawValue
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
            activateManualShield()
        }
    }

    func select(_ app: WorkspaceApp, open: Bool) {
        guard page.isCardGrid, !opening, !veil.active, window?.isKeyWindow == true else { return }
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
                if pinchToOpen, assistantStarted, !veil.active,
                   NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Safari",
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
        guard page.isCardGrid else {
            hover = nil
            status = "Swipe open hand to switch scenes"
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
