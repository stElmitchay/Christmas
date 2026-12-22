import SwiftUI
import AVFoundation
import ApplicationServices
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
    @Published private(set) var status = "Starting camera…"
    @Published private(set) var selected: WorkspaceApp?
    @Published private(set) var hover: WorkspaceApp?
    @Published var assistantStarted = false
    /// Always on by default so pinching opens apps and controls the Mac immediately.
    @Published var pinchToOpen = true {
        didSet { pinch = PinchSelector() }
    }
    /// Always on by default: controls real macOS cursor, click, drag, 2-finger scroll & 3-finger Spaces in ANY app.
    @Published var airControlEnabled = true {
        didSet {
            if !airControlEnabled {
                airControl.reset()
                airOverlay.hide()
            }
        }
    }
    /// Trackpad-style ballistic relative cursor (smooth precision at low speed, fast travel on flicks).
    @Published var ballisticCursor = true {
        didSet { airControl.useBallisticRelative = ballisticCursor }
    }
    @Published private(set) var minOperatorPalmPx: CGFloat = 68
    @Published private(set) var liveOperatorPalmPx: CGFloat?
    @Published private(set) var ignoredBystanders: Int = 0
    @Published private(set) var accessibilityGranted: Bool = AXIsProcessTrusted() || CGPreflightPostEventAccess()
    @Published private(set) var airSnapshot = AirControlSnapshot()
    @Published private(set) var currentPinchRatio: CGFloat?
    let gestureRecorder = GestureDatasetRecorder()

    // Trained TCN neural network live inference (Task 05)
    @Published var gestureEngine: GestureEngine = .tcn {
        didSet {
            maestro?.stop()
            maestro = nil
            maestroStatus = "Loading"
            livePrediction = nil
            liveExtractor.reset()
            mlGate.reset()
            swipe = PageSwipe()
        }
    }
    var useTrainedMLGestures: Bool { gestureEngine == .tcn }
    @Published private(set) var maestroStatus = "Loading"
    private var maestro: MaestroBridge?
    @Published private(set) var mlModelLoaded = false
    @Published private(set) var mlModelPath: String?
    @Published private(set) var livePrediction: GesturePrediction?
    @Published private(set) var lastMLAction: String = ""

    // Walk-away presence guard (5s away -> Ghost Shield Veil with auto-reveal on sit-back-down, or OS Lock ⌃⌘Q)
    @Published var autoLockAwayEnabled = true {
        didSet {
            walkAway.enabled = autoLockAwayEnabled
            if !autoLockAwayEnabled {
                awayCountdown = nil
                awayOverlay.hide()
            }
        }
    }
    @Published var awayMode: AwayProtectionMode = .privacyVeil {
        didSet { walkAway.mode = awayMode }
    }
    /// Scene 1 live shoulder-surfing guard: raises Ghost Shield LIVE if a 2nd person appears in camera view.
    @Published var liveBystanderShieldEnabled = false
    /// Scene 4 live cross-room body pose detector toggle.
    @Published var liveBodyPoseEnabled = false {
        didSet { camera.setBodyPoseEnabled(liveBodyPoseEnabled) }
    }
    @Published private(set) var operatorPresent = true
    @Published private(set) var detectedFaceCount = 0
    @Published private(set) var awayCountdown: Double?
    @Published private(set) var liveBodyPose: BodyPoseSample?
    @Published private(set) var ownerEnrolledCount: Int = 0
    @Published private(set) var lastOwnerMatch: OwnerMatchResult?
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
    var confirmAssistant: () -> Void = {}

    let veil = DisplayVeil()
    private let speaker = LocalBriefingSpeaker()
    private let airControl = HandControlEngine()
    private let airOverlay = AirControlOverlay()
    private let awayOverlay = AwayWarningOverlay()
    private var walkAway = WalkAwayTracker()
    private var liveCrossRoomDetector = CrossRoomDetector()
    private var bystanderStreak = 0
    private var tcnModel: TCNGestureModel?
    private var liveExtractor = GestureFeatureExtractor()
    private var mlGate = LiveGestureTriggerGate(confidenceThreshold: 0.72, requiredConsecutive: 3, cooldownSeconds: 1.1, requiredNeutralFrames: 2)
    private var mlFrameCounter = 0
    private var returnDetector = ReturnGesture()
    private var palm: (scale: CGFloat, time: Double)?
    private var swipe = PageSwipe()
    private let camera = HandCamera()
    private var recallAfter = 0.0
    private var inputAfter = 0.0
    private var lastAccessCheck = 0.0
    private var userStoppedCamera = false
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

    func reloadTrainedModel() {
        if let model = TCNGestureModel.loadDefault() {
            tcnModel = model
            mlModelLoaded = true
            mlModelPath = model.sourcePath
            mlGate = LiveGestureTriggerGate(
                confidenceThreshold: max(0.72, model.recommendedThreshold),
                requiredConsecutive: 3,
                cooldownSeconds: 1.1,
                requiredNeutralFrames: 2
            )
            liveExtractor.reset()
            result = "Loaded trained TCN gesture model (12 classes)"
        } else {
            tcnModel = nil
            mlModelLoaded = false
            mlModelPath = nil
        }
    }

    func cancelAutoLockWarning() {
        walkAway.cancelWarning(at: ProcessInfo.processInfo.systemUptime)
        awayCountdown = nil
        awayOverlay.hide()
        result = "Auto-lock cancelled · staying unlocked"
    }

    func enrollOwnerFace() {
        guard let crop = frame?.faceCrop, detectedFaceCount == 1 else {
            result = "Sit alone facing the camera, then click Enroll my face (RAM only)"
            return
        }
        let count = camera.ownerMatcher.enroll(faceCrop: crop)
        ownerEnrolledCount = count
        result = "Enrolled owner face in RAM (\(count)/5) — only you can auto-reveal the veil (never saved to disk)"
    }

    func clearOwnerFace() {
        camera.ownerMatcher.clear()
        ownerEnrolledCount = 0
        lastOwnerMatch = nil
        result = "Cleared RAM-only owner face prints · Touch ID required to unlock veil"
    }

    func calibrateDeskDistance() {
        guard let palm = liveOperatorPalmPx, palm >= 50 else {
            result = "Hold your hand at normal desk distance first, then click Calibrate"
            return
        }
        let threshold = max(55, min(145, (palm * 0.68).rounded()))
        minOperatorPalmPx = threshold
        camera.setMinOperatorPalmPx(threshold)
        result = "Desk distance calibrated (min palm \(Int(threshold)) px · distant bystanders ignored)"
    }

    func runMacShortcut(_ action: MacShortcutAction) {
        guard accessibilityGranted else {
            requestAccessibilityPermission()
            return
        }
        airControl.poster.postShortcut(action)
        result = "Sent \(action.rawValue)"
    }

    func refreshAccessibility() {
        accessibilityGranted = AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    func requestAccessibilityPermission() {
        // Trigger native macOS Accessibility + PostEvent trust prompts without referencing non-Sendable C globals.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        _ = CGRequestPostEventAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshAccessibility()
        result = "Toggle Christmas ON in Privacy & Security → Accessibility for system-wide click & scroll"
    }

    private func recallFromBackground() {
        airControl.reset()
        airOverlay.hide()
        returnDetector = ReturnGesture()
        recallAfter = ProcessInfo.processInfo.systemUptime + 1.2
        interruptAssistant()
        show()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        airControl.reset()
        airOverlay.hide()
        returnDetector = ReturnGesture()
        refreshAccessibility()
        inputAfter = ProcessInfo.processInfo.systemUptime + 0.25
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
                self.walkAway.markManualRestore(at: now)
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
                self.inputAfter = now + 0.5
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
            airOverlay.onOpenChristmas = { [weak self] in self?.recallFromBackground() }
            airOverlay.onRequestAccessibility = { [weak self] in self?.requestAccessibilityPermission() }
            airOverlay.onStop = { [weak self] in self?.emergencyStop() }
            awayOverlay.onCancel = { [weak self] in self?.cancelAutoLockWarning() }
            reloadTrainedModel()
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
        refreshAccessibility()
        // Auto-start camera so hands-free control works immediately on launch
        if !running && !userStoppedCamera && !veil.active {
            start()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        swipe = PageSwipe()
        pinch = PinchSelector()
        hover = nil
    }

    // Keep Air Control running in background when window is minimized or closed;
    // explicit Stop / Stop camera / ⇧⌘⎋ halts capture cleanly.
    func windowWillClose(_ notification: Notification) {
        if !airControlEnabled { stop(userInitiated: false) }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if !airControlEnabled { stop(userInitiated: false) }
    }

    func stop(userInitiated: Bool = true) {
        if userInitiated { userStoppedCamera = true }
        airControl.reset()
        airOverlay.hide()
        awayOverlay.hide()
        walkAway.reset()
        awayCountdown = nil
        liveExtractor.reset()
        mlGate.reset()
        livePrediction = nil
        returnDetector = ReturnGesture()
        swipe = PageSwipe()
        generation += 1
        watchdog?.cancel()
        camera.stop()
        maestro?.stop()
        maestro = nil
        maestroStatus = "Loading"
        running = false
        frame = nil
        currentPinchRatio = nil
        pinch = PinchSelector()
        selected = nil
        palm = nil
        hover = nil
        status = "Camera paused"
        if !replayRunning && !officeReplayRunning && !crossRoomRunning {
            evidenceMode = .unverified
        }
    }

    /// Independent emergency stop: halts camera, Air Control, replays, briefings, armed room controls and assistant.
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
        gestureRecorder.stop()
        speaker.stop()
        stop(userInitiated: true)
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
            // Never bypass owner authentication — manual restore ALWAYS prompts Touch ID / Mac password!
            veil.requestAuthenticatedRestore()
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
            liveBodyPoseEnabled = true
            liveCrossRoomDetector.reset()
            result = "Armed \(selectedRoomPreset.rawValue) for \(Int(durationSeconds))s · Live body pose active"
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
            stop(userInitiated: false)
            evidenceMode = mode
            veil.cover(mode: mode, reason: reason, leadTime: leadTime)
            result = "\(reason) (\(mode.rawValue))"
        case .restoreVeil:
            if veil.active { veil.restoreAuthorized() }
        case .stopAutomation:
            speaker.stop()
            armedUntil = nil
            stop(userInitiated: true)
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

    // MARK: Camera & System-Wide Air Control (Scene 3)

    func start() {
        guard !running else { return }
        userStoppedCamera = false
        router.resumeFromStopped()
        running = true
        evidenceMode = .live
        status = "Starting camera…"
        let id = generation
        Task { @MainActor [weak self] in
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard let self, id == self.generation else { return }
            guard granted else {
                self.stop(userInitiated: false)
                self.status = "Allow camera access in System Settings"
                return
            }
            self.camera.start { [weak self] sample in
                guard let self, id == self.generation else { return }
                guard let sample else {
                    self.stop(userInitiated: false)
                    self.status = "Camera unavailable"
                    return
                }
                self.update(sample)
            }
            self.watchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                while !Task.isCancelled, let self, id == self.generation {
                    guard let sample = self.frame,
                          ProcessInfo.processInfo.systemUptime - sample.timestamp < 2.5 else {
                        self.stop(userInitiated: false)
                        self.status = "Camera stalled · click Resume"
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
        // Auto-enable live Vision body pose on Room tab (or while a room preset is armed)
        liveBodyPoseEnabled = (destination == .room) || (armedUntil != nil)
        pinch = PinchSelector()
        inputAfter = ProcessInfo.processInfo.systemUptime + 0.3
        selected = nil
        hover = nil
        result = nil
    }

    func label(_ app: WorkspaceApp) -> String {
        switch page {
        case .desk: app.tool.rawValue
        case .audio: app.audio.title
        case .work: app.workURL.deletingPathExtension().lastPathComponent
        case .apps, .office, .room, .train: app.rawValue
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
        guard page.isCardGrid, !opening, !veil.active else { return }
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
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            let success = error == nil
            Task { @MainActor in
                guard let self else { return }
                self.opening = false
                guard self.generation == id else { return }
                if success && self.running {
                    self.recallAfter = ProcessInfo.processInfo.systemUptime + 0.65
                }
                self.result = success ? "Opened " + title + " · Air Control active" : "Could not open " + title
            }
        }
    }

    private func update(_ sample: HandFrame) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - sample.timestamp < 0.45 else { return }
        if now - lastAccessCheck >= 1.0 {
            lastAccessCheck = now
            refreshAccessibility()
        }
        frame = sample
        liveOperatorPalmPx = sample.operatorPalmPx
        ignoredBystanders = sample.ignoredBystanderCount
        operatorPresent = sample.operatorPresent
        detectedFaceCount = sample.faceCount
        liveBodyPose = sample.bodyPose
        lastOwnerMatch = sample.ownerMatch
        let secondPerson = sample.faceCount >= 2
        let ownerRecognized = (sample.ownerMatch?.matched == true)

        // Update live security feedback directly on the Ghost Shield veil while covered
        if veil.active {
            if secondPerson {
                veil.updateAuthBanner("Second person visible — auto-reveal blocked · Touch ID required", isAlert: true)
            } else if sample.operatorPresent && sample.ownerMatch?.matched == false {
                veil.updateAuthBanner("Unrecognised person detected — Touch ID required to reveal", isAlert: true)
            } else if ownerEnrolledCount == 0 {
                veil.updateAuthBanner("Touch ID required (enroll your face on Desk tab for owner auto-reveal)", isAlert: false)
            } else if walkAway.veiledByAbsence {
                veil.updateAuthBanner("Looking for enrolled owner face… or unlock with Touch ID", isAlert: false)
            } else {
                veil.updateAuthBanner("Owner Touch ID / password required to restore", isAlert: false)
            }
        }

        // 1. Walk-away 5s guard: Veil + owner-verified auto-reveal (or real OS Lock ⌃⌘Q)
        // Runs even while veiled by absence so ONLY the verified owner sitting back down lifts the veil!
        if router.state != .stopped && (!veil.active || walkAway.veiledByAbsence) {
            switch walkAway.update(
                operatorPresent: sample.operatorPresent,
                ownerRecognized: ownerRecognized,
                secondPersonDetected: secondPerson,
                at: sample.timestamp
            ) {
            case .none:
                if awayCountdown != nil {
                    awayCountdown = nil
                    awayOverlay.hide()
                }
            case let .warning(rem):
                awayCountdown = rem
                awayOverlay.update(secondsRemaining: rem, mode: awayMode)
            case .activateAwayVeil:
                awayCountdown = nil
                awayOverlay.hide()
                airControl.reset()
                airOverlay.hide()
                speaker.stop()
                interruptAssistant()
                // Keep camera running so ONLY the verified enrolled owner sitting back down can auto-reveal!
                let subtitle = ownerEnrolledCount > 0
                    ? "Away >5s · Owner face recognition or Touch ID required"
                    : "Away >5s · Touch ID required to unlock"
                veil.cover(mode: .live, reason: subtitle, leadTime: nil)
                result = "Away >5s · Ghost Shield active (owner verification required)"
                return
            case .autoRestoreVeil:
                if veil.active {
                    veil.restoreAuthorized()
                }
                result = "Owner recognised · displays unlocked automatically"
                return
            case .lockOSNow:
                awayCountdown = nil
                awayOverlay.hide()
                airControl.reset()
                airOverlay.hide()
                speaker.stop()
                let outcome = MacScreenLocker.lockScreen(poster: airControl.poster)
                result = "Away >5s: \(outcome.method)"
                return
            }
        } else if awayCountdown != nil {
            awayCountdown = nil
            awayOverlay.hide()
        }

        // If veiled right now (manual, approach, or away), do not run pointer/gesture/room actions
        if veil.active { return }

        // 2. Scene 1 Live Shoulder-Surf / 2nd-Person Ghost Shield (requires owner click to restore)
        if liveBystanderShieldEnabled && router.state != .stopped {
            if secondPerson {
                bystanderStreak += 1
                if bystanderStreak >= 6 { // ~0.2s sustained 2nd face detection
                    bystanderStreak = 0
                    let event = ChristmasEvent(
                        sessionID: "live-presence",
                        sequence: nextManualSequence(),
                        source: .roomCamera,
                        mode: .live,
                        captureTime: sample.timestamp,
                        receiptTime: sample.timestamp,
                        expiresAt: sample.timestamp + 2.0,
                        confidence: 0.90,
                        payload: .manualShield
                    )
                    let effect = router.ingest(event, now: sample.timestamp)
                    if case .activateVeil = effect {
                        applyEffect(.activateVeil(mode: .live, reason: "Second person detected behind desk", leadTime: nil))
                        return
                    }
                }
            } else {
                bystanderStreak = 0
            }
        } else {
            bystanderStreak = 0
        }

        // 3. Scene 4 Live Cross-Room Body Pose (real VNDetectHumanBodyPoseRequest -> CrossRoomDetector -> Policy Router)
        if liveBodyPoseEnabled, !crossRoomRunning, let body = sample.bodyPose, router.state != .stopped {
            let assessment = liveCrossRoomDetector.update(body)
            crossRoomAssessment = assessment
            if case let .triggered(hold, height) = assessment {
                let event = ChristmasEvent(
                    sessionID: "live-room-pose",
                    sequence: nextManualSequence(),
                    source: .roomCamera,
                    mode: .live,
                    captureTime: sample.timestamp,
                    receiptTime: sample.timestamp,
                    expiresAt: sample.timestamp + 2.0,
                    confidence: 0.92,
                    payload: .crossRoomSignal(preset: selectedRoomPreset, holdSeconds: hold, torsoNormalizedHeight: height)
                )
                let effect = router.ingest(event, now: sample.timestamp)
                applyEffect(effect)
                if effect == .none, let reason = router.receipts.first?.reason {
                    result = "Live pose: \(reason)"
                }
            }
        }

        if gestureRecorder.recording {
            gestureRecorder.observe(sample)
        }

        // Live trained TCN neural network inference (~10 Hz when 30 frames buffered)
        var mlFiredGesture: GestureClass?
        if useTrainedMLGestures, let tcnModel, !gestureRecorder.recording {
            if let window = liveExtractor.push(
                points: sample.points,
                palmScalePx: sample.operatorPalmPx ?? sample.palmScale,
                imageWidth: CGFloat(sample.image.width),
                imageHeight: CGFloat(sample.image.height),
                timestamp: sample.timestamp
            ) {
                mlFrameCounter += 1
                if mlFrameCounter % 3 == 0 {
                    let pred = tcnModel.predict(rawWindow: window)
                    livePrediction = pred
                    if useTrainedMLGestures && !veil.active && router.state != .stopped {
                        mlFiredGesture = mlGate.observe(pred, at: sample.timestamp)
                    }
                }
            }
        }

        if let scale = sample.palmScale { palm = (scale, sample.timestamp) }
        if let palm, sample.timestamp - palm.time > 0.9 { self.palm = nil }

        let ratio = sample.pinchRatio(recentPalm: palm?.scale)
        let middleRatio = sample.middlePinchRatio(recentPalm: palm?.scale)
        let scrollAnchor = sample.twoFingerScrollAnchor
        // When trained TCN is active, let the neural network own 3-finger Space/Mission/Exposé/Back commands
        let mlOwnsDiscrete = (mlModelLoaded && useTrainedMLGestures) || gestureEngine == .maestro
        let threeFingerAnchor = mlOwnsDiscrete ? nil : sample.threeFingerNavAnchor
        currentPinchRatio = ratio

        let screenBounds = CGDisplayBounds(CGMainDisplayID())
        let isForeground = (window?.isKeyWindow == true && NSApp.isActive)

        if gestureEngine == .maestro { observeMaestro(sample, foreground: isForeground) }

        // Dispatch discrete commands fired by your trained TCN model
        if let fired = mlFiredGesture, page != .train {
            dispatchTrainedGesture(fired, isForeground: isForeground)
        }

        // OUTSIDE CHRISTMAS WINDOW: Full system-wide Air Control (ballistic cursor, click, drag, 2-finger scroll, 3-finger Spaces)
        guard isForeground else {
            guard airControlEnabled, !veil.active else {
                airOverlay.hide()
                status = "Air Control paused"
                return
            }

            // Open-hand hold recalls Christmas overlay from any app
            let returnProgress: Double
            if sample.timestamp >= recallAfter {
                returnProgress = returnDetector.update(sample.openHandCenter, at: sample.timestamp)
                if returnProgress >= 1.0 {
                    recallFromBackground()
                    return
                }
            } else {
                returnProgress = 0
            }

            // While holding open hand to return, freeze cursor movement so nothing clicks accidentally
            let postEvents = returnProgress < 0.25 && sample.operatorPresent
            let snap = airControl.process(
                tip: sample.stableCursorPoint,
                pinchRatio: ratio,
                middlePinchRatio: middleRatio,
                scrollAnchor: scrollAnchor,
                threeFingerAnchor: threeFingerAnchor,
                time: sample.timestamp,
                screenBounds: screenBounds,
                postSystemEvents: postEvents
            )
            airSnapshot = snap
            airOverlay.update(snap, returnProgress: returnProgress, showOutsideApp: true)
            status = "Air Control · \(snap.mode.rawValue)"
            return
        }

        // INSIDE CHRISTMAS WINDOW
        airOverlay.hide()
        guard sample.timestamp >= inputAfter else { return }

        // Do not accidentally switch pages while recording a gesture training clip
        if gestureEngine != .maestro, !gestureRecorder.recording, swipe.accept(center: sample.openHandCenter, time: sample.timestamp) {
            let pages = WorkspacePage.allCases
            let index = pages.firstIndex(of: page) ?? 0
            switchPage(pages[(index + swipe.direction + pages.count) % pages.count])
            return
        }

        // On card pages: snappy direct pinch opens/runs immediately!
        if page.isCardGrid {
            let target = WorkspaceApp.allCases.first { app in
                guard let tip = sample.tip else { return false }
                return abs(tip.x - app.anchor.x) < 0.145 && abs(tip.y - app.anchor.y) < 0.175
            }
            if let app = pinch.update(time: sample.timestamp, tip: sample.tip, ratio: ratio, target: target) {
                select(app, open: pinchToOpen)
                if running { status = "Opened " + label(app) }
                return
            }
            hover = pinch.locked ?? target
            if let app = pinch.locked {
                status = "Pinching " + label(app)
            } else if sample.ignoredBystanderCount > 0 && sample.tip == nil {
                status = "Distant hand ignored (\(sample.ignoredBystanderCount)) · come closer"
            } else if ratio == nil {
                status = "Show your hand · point & pinch"
            } else if let target {
                status = "Pinch to open " + label(target)
            } else if threeFingerAnchor != nil {
                status = "3-finger Spaces ready (switch to any app)"
            } else if scrollAnchor != nil {
                status = "2-finger scroll ready (switch to any app)"
            } else {
                status = "Point at a card or switch apps for Air Control"
            }
        } else if page == .train {
            hover = nil
            status = gestureRecorder.recording
                ? "Recording \(gestureRecorder.activeLabel.displayName)…"
                : (sample.operatorPalmPx.map { "Desk palm: \(Int($0)) px (gate ≥\(Int(minOperatorPalmPx)) px)" } ?? "Show foreground hand to calibrate or record")
        } else {
            let snap = airControl.process(
                tip: sample.stableCursorPoint,
                pinchRatio: ratio,
                middlePinchRatio: middleRatio,
                scrollAnchor: scrollAnchor,
                threeFingerAnchor: threeFingerAnchor,
                time: sample.timestamp,
                screenBounds: screenBounds,
                postSystemEvents: airControlEnabled && accessibilityGranted
            )
            airSnapshot = snap
            hover = nil
            status = "Air Control · \(snap.mode.rawValue)"
        }
    }

    private func observeMaestro(_ sample: HandFrame, foreground: Bool) {
        guard running, maestroStatus != "Unavailable" else { return }
        if maestro == nil {
            guard let bridge = try? MaestroBridge() else { maestroStatus = "Unavailable"; return }
            maestro = bridge
            bridge.submit(nil) { [weak self, weak bridge] status, _ in
                guard let self, let bridge, self.maestro === bridge else { return }
                self.maestroStatus = status
            }
            return
        }
        guard let bridge = maestro, maestroStatus != "Loading" else { return }
        guard airControlEnabled, !veil.active, router.state != .stopped, !gestureRecorder.recording,
              sample.operatorPresent, sample.faceCount <= 1, sample.foregroundHandCount == 1,
              sample.ignoredBystanderCount == 0, sample.points[.wrist] != nil else {
            bridge.reset()
            if maestroStatus != "Waiting" { maestroStatus = "Waiting" }
            return
        }
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let originalPage = page
        bridge.submit(sample) { [weak self, weak bridge] status, direction in
            guard let self, let bridge, self.maestro === bridge else { return }
            self.maestroStatus = status
            guard let direction, self.running, self.airControlEnabled, !self.veil.active,
                  self.router.state != .stopped, !self.gestureRecorder.recording,
                  self.page == originalPage, self.page != .train, self.operatorPresent,
                  pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  foreground == (self.window?.isKeyWindow == true && NSApp.isActive) else { return }
            if foreground {
                let pages = WorkspacePage.allCases
                guard direction <= 2, let index = pages.firstIndex(of: originalPage) else { return }
                self.switchPage(pages[(index + (direction == 1 ? 1 : -1) + pages.count) % pages.count])
            } else if self.accessibilityGranted {
                let actions: [GestureClass] = [.desktopRight, .desktopLeft, .missionControl, .appExpose]
                self.dispatchTrainedGesture(actions[direction - 1], isForeground: false)
            }
        }
    }

    private func dispatchTrainedGesture(_ gesture: GestureClass, isForeground: Bool) {
        guard airControlEnabled, !veil.active else { return }
        switch gesture {
        case .desktopLeft:
            if accessibilityGranted { airControl.poster.postShortcut(.desktopLeft) }
            lastMLAction = "ML · Desktop Left"
            result = "\(gestureEngine.rawValue) → Desktop Left (⌃←)"
        case .desktopRight:
            if accessibilityGranted { airControl.poster.postShortcut(.desktopRight) }
            lastMLAction = "ML · Desktop Right"
            result = "\(gestureEngine.rawValue) → Desktop Right (⌃→)"
        case .missionControl:
            if accessibilityGranted { airControl.poster.postShortcut(.missionControl) }
            lastMLAction = "ML · Mission Control"
            result = "\(gestureEngine.rawValue) → Mission Control (⌃↑)"
        case .appExpose:
            if accessibilityGranted { airControl.poster.postShortcut(.appExpose) }
            lastMLAction = "ML · App Exposé"
            result = "\(gestureEngine.rawValue) → App Exposé (⌃↓)"
        case .browserBack:
            if accessibilityGranted { airControl.poster.postShortcut(.browserBack) }
            lastMLAction = "ML · Back"
            result = "\(gestureEngine.rawValue) → Browser Back (⌘[)"
        case .openPalmStop:
            lastMLAction = "ML · Open Palm"
            if !isForeground {
                recallFromBackground()
            } else {
                interruptAssistant()
                speaker.stop()
                result = "\(gestureEngine.rawValue) → Open palm stop"
            }
        case .thumbsUpConfirm:
            lastMLAction = "ML · Confirmed 👍"
            confirmAssistant()
            result = "\(gestureEngine.rawValue) → Thumbs-up confirmed 👍"
        case .rightClick:
            if !isForeground && accessibilityGranted {
                airControl.poster.rightClick(at: airSnapshot.screenPoint)
                lastMLAction = "ML · Right Click"
            }
        case .idle, .pinchClick, .pinchDrag, .twoFingerScroll:
            // Continuous cursor, pinch click/drag and 2-finger smooth scroll run at 30fps in HandControlEngine
            break
        }
    }
}

struct HandOverlay: View {
    let frame: HandFrame
    let showMap: Bool
    let pinchRatio: CGFloat?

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
            if showMap { context.stroke(lines, with: .color(.mint.opacity(0.85)), lineWidth: 2) }

            let isPinching = (pinchRatio ?? 1.0) <= 0.38
            if let thumb = points[.thumbTip], let index = points[.indexTip] {
                var pinchLine = Path()
                pinchLine.move(to: thumb)
                pinchLine.addLine(to: index)
                context.stroke(
                    pinchLine,
                    with: .color(isPinching ? .yellow : .mint.opacity(0.6)),
                    lineWidth: isPinching ? 4 : 2
                )
            }

            for (key, p) in points {
                if !showMap && key != .indexTip && key != .thumbTip { continue }
                context.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)), with: .color(.white))
                if key == .indexTip {
                    let ringSize: CGFloat = isPinching ? 22 : 32
                    context.stroke(
                        Path(ellipseIn: CGRect(x: p.x - ringSize / 2, y: p.y - ringSize / 2, width: ringSize, height: ringSize)),
                        with: .color(isPinching ? .yellow : .mint),
                        lineWidth: isPinching ? 5 : 3.5
                    )
                    if isPinching {
                        context.fill(
                            Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)),
                            with: .color(.yellow)
                        )
                    }
                }
            }
        }
    }
}
