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
    @Published var airControlEnabled = true {
        didSet {
            restartMaestro()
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
    let gestureRecorder = GestureDatasetRecorder()

    @Published private(set) var maestroStatus = "Loading"
    private var maestro: MaestroBridge?
    private var pointedAt = -Double.infinity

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
    private let airControl = MaestroInput()
    private let airOverlay = AirControlOverlay()
    private let awayOverlay = AwayWarningOverlay()
    private var walkAway = WalkAwayTracker()
    private var liveCrossRoomDetector = CrossRoomDetector()
    private var bystanderStreak = 0
    private let camera = HandCamera()
    private var recallAfter = 0.0
    private var inputAfter = 0.0
    private var lastAccessCheck = 0.0
    private var userStoppedCamera = false
    private var window: NSWindow?
    private var generation = 0
    private var watchdog: Task<Void, Never>?
    private var replayTask: Task<Void, Never>?
    private var officeTask: Task<Void, Never>?
    private var roomTask: Task<Void, Never>?
    private var manualSequence: UInt64 = 0

    private func nextManualSequence() -> UInt64 {
        manualSequence += 1
        return manualSequence
    }

    func restartMaestro() {
        maestro?.stop()
        maestro = nil
        maestroStatus = airControlEnabled ? "Loading" : "Paused"
        clearInput()
    }

    private func clearInput() {
        maestro?.reset()
        airControl.reset()
        airOverlay.hide()
        hover = nil
        pointedAt = -.infinity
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
        recallAfter = ProcessInfo.processInfo.systemUptime + 1.2
        interruptAssistant()
        show()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        airControl.reset()
        airOverlay.hide()
        refreshAccessibility()
        inputAfter = ProcessInfo.processInfo.systemUptime + 0.25
        clearInput()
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
        clearInput()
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
        generation += 1
        watchdog?.cancel()
        camera.stop()
        maestro?.stop()
        maestro = nil
        maestroStatus = "Loading"
        running = false
        frame = nil
        clearInput()
        selected = nil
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
        clearInput()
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
        clearInput()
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
        if veil.active { clearInput(); return }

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

        guard running, airControlEnabled, !veil.active, router.state != .stopped,
              !gestureRecorder.recording, !opening, sample.timestamp >= inputAfter else {
            clearInput()
            return
        }
        observeMaestro(sample, foreground: window?.isKeyWindow == true && NSApp.isActive)
    }

    private func observeMaestro(_ sample: HandFrame, foreground: Bool) {
        guard maestroStatus != "Unavailable" else { return }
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
              sample.ignoredBystanderCount == 0, sample.points[.wrist] != nil, sample.ownerMatch?.matched != false else {
            clearInput()
            if maestroStatus != "Waiting" { maestroStatus = "Waiting" }
            return
        }
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let originalPage = page
        bridge.submit(sample) { [weak self, weak bridge] status, direction in
            guard let self, let bridge, self.maestro === bridge else { return }
            self.maestroStatus = status
            if status == "Unavailable" { self.clearInput(); return }
            guard self.running, self.airControlEnabled, !self.veil.active, !self.opening,
                  self.router.state != .stopped, !self.gestureRecorder.recording,
                  self.page == originalPage, self.operatorPresent,
                  pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  foreground == (self.window?.isKeyWindow == true && NSApp.isActive) else {
                self.clearInput()
                return
            }
            if foreground && self.page == .train { return }
            guard let direction else { return }
            self.handleMaestro(direction, sample: sample, foreground: foreground)
        }
    }

    private func handleMaestro(_ gesture: MaestroGesture, sample: HandFrame, foreground: Bool) {
        if foreground && (gesture == .left || gesture == .right) {
            let pages = WorkspacePage.allCases
            guard let index = pages.firstIndex(of: page) else { return }
            switchPage(pages[(index + (gesture == .left ? 1 : -1) + pages.count) % pages.count])
            return
        }
        if foreground && page.isCardGrid {
            if gesture == .point {
                hover = WorkspaceApp.allCases.first { app in
                    guard let tip = sample.tip else { return false }
                    return abs(tip.x - app.anchor.x) < 0.145 && abs(tip.y - app.anchor.y) < 0.175
                }
                pointedAt = sample.timestamp
            } else if gesture == .fist, let target = hover, sample.timestamp - pointedAt < 0.85 {
                select(target, open: true)
                return
            } else if gesture != .unknown || sample.timestamp - pointedAt >= 0.85 {
                hover = nil
            }
            status = hover.map { "Make a fist to open " + label($0) } ?? "Point at a card"
            return
        }
        if !foreground && gesture == .zoomOut && sample.timestamp >= recallAfter {
            recallFromBackground()
            return
        }
        guard accessibilityGranted else { clearInput(); return }
        let snap = airControl.apply(gesture, frame: sample)
        airSnapshot = snap
        if !foreground {
            airOverlay.update(snap, returnProgress: 0, showOutsideApp: true)
            let shortcuts: [MaestroGesture: MacShortcutAction] = [
                .left: .desktopRight, .right: .desktopLeft, .up: .missionControl, .down: .appExpose
            ]
            if let shortcut = shortcuts[gesture] { airControl.poster.postShortcut(shortcut) }
        }
        status = "Maestro · " + snap.mode.rawValue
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
            if showMap { context.stroke(lines, with: .color(.mint.opacity(0.85)), lineWidth: 2) }

            for (key, p) in points {
                if !showMap && key != .indexTip && key != .thumbTip { continue }
                context.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)), with: .color(.white))
                if key == .indexTip {
                    let ringSize: CGFloat = 32
                    context.stroke(
                        Path(ellipseIn: CGRect(x: p.x - ringSize / 2, y: p.y - ringSize / 2, width: ringSize, height: ringSize)),
                        with: .color(.mint),
                        lineWidth: 3.5
                    )
                }
            }
        }
    }
}
