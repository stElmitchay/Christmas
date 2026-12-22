#!/usr/bin/env bash
# Deterministic synthetic replay & policy invariant verification across all four scenes.
# Compiles directly with swiftc (works on CommandLineTools without Xcode XCTest).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
src="$root/swift/Sources/SkyfallApp"
tmp="$(mktemp -d /tmp/christmas-verify.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
import CoreGraphics

private var passed = 0
private var failed = 0

@MainActor
private func check(_ condition: Bool, _ label: String) {
    if condition {
        passed += 1
        print("  [PASS] \(label)")
    } else {
        failed += 1
        fputs("  [FAIL] \(label)\n", stderr)
    }
}

print("==> Synthetic replay & policy verification across all 4 scenes (SYNTHETIC ONLY — no live capture)")

// 1. Strict JSON decoder rejects unknown top-level keys
do {
    let badJSON = """
    {
      "sessionID": "s1",
      "sequence": 1,
      "source": "synthetic_replay",
      "mode": "SYNTHETIC",
      "captureTime": 1.0,
      "receiptTime": 1.01,
      "expiresAt": 2.0,
      "confidence": 0.9,
      "payload": { "manualShield": {} },
      "extraField": 123
    }
    """
    var rejected = false
    do {
        _ = try ChristmasEvent.decodeStrict(Data(badJSON.utf8))
    } catch let err as EventValidationError {
        if case .unknownKeys(let keys) = err {
            rejected = keys == ["extraField"]
        }
    } catch {}
    check(rejected, "Strict JSON decoder rejects unknown keys")
}

// 2. Boundary invariants: invalid range, duplicate sequence, stale expiry
do {
    var router = ChristmasRouter()
    let badConf = ChristmasEvent(
        sessionID: "s1", sequence: 1, source: .syntheticReplay, mode: .synthetic,
        captureTime: 1.0, receiptTime: 1.01, expiresAt: 2.0, confidence: 1.4,
        payload: .manualShield
    )
    check(router.ingest(badConf, now: 1.02) == .none && router.receipts.first?.status == .failed,
          "Rejects confidence outside [0, 1]")

    let arm = ChristmasEvent(
        sessionID: "s1", sequence: 2, source: .syntheticReplay, mode: .synthetic,
        captureTime: 1.0, receiptTime: 1.01, expiresAt: 2.0, confidence: 0.9,
        payload: .armRoom(preset: .lightFocus, armExpiresAt: 10.0)
    )
    _ = router.ingest(arm, now: 1.02)
    check(router.state == .armed, "Transitions to armed on valid armRoom event")

    let dup = ChristmasEvent(
        sessionID: "s1", sequence: 2, source: .syntheticReplay, mode: .synthetic,
        captureTime: 1.1, receiptTime: 1.11, expiresAt: 2.5, confidence: 0.9,
        payload: .manualShield
    )
    check(router.ingest(dup, now: 1.12) == .none && !router.shieldActive,
          "Rejects duplicate sequence number")

    let stale = ChristmasEvent(
        sessionID: "s1", sequence: 3, source: .syntheticReplay, mode: .synthetic,
        captureTime: 1.0, receiptTime: 1.01, expiresAt: 1.5, confidence: 0.9,
        payload: .manualShield
    )
    check(router.ingest(stale, now: 2.0) == .none && !router.shieldActive,
          "Rejects stale expired event")
}

// 3. Scene 1 · Ghost Shield GS-01 Walks A, B, C deterministic replay
do {
    let a1 = ChristmasRouter.replayDeterministic(.walkA)
    let a2 = ChristmasRouter.replayDeterministic(.walkA)
    check(a1.velocityTriggerTime == a2.velocityTriggerTime &&
          a1.receipts.map(\.action) == a2.receipts.map(\.action) &&
          a1.receipts.map(\.status) == a2.receipts.map(\.status),
          "Scene 1: Deterministic replay yields identical order and receipts across runs")
    check(abs((a1.velocityTriggerTime ?? -1) - 1.0) < 0.05 &&
          abs((a1.velocityLeadSeconds ?? -1) - 2.0) < 0.05 &&
          a1.finalState == .shielded,
          "Scene 1: Walk A triggers veil at 1.0s with 2.0s predicted lead")

    let b = ChristmasRouter.replayDeterministic(.walkB)
    check(b.velocityTriggerTime == nil && b.distanceBaselineTriggerTime != nil && b.finalState == .idle,
          "Scene 1: Walk B stays quiet on constant-velocity while distance baseline false-alarms")

    let c = ChristmasRouter.replayDeterministic(.walkC)
    check(abs((c.velocityTriggerTime ?? -1) - 1.0) < 0.05 && c.finalState == .shielded,
          "Scene 1: Walk C triggers at 1.0s before future stop at (2, 0.5) is observable")
}

// 4. Independent stop preserves active Ghost Shield veil & suppresses briefings
do {
    var router = ChristmasRouter()
    let shield = ChristmasEvent(
        sessionID: "s1", sequence: 1, source: .manual, mode: .live,
        captureTime: 1.0, receiptTime: 1.0, expiresAt: 5.0, confidence: 1.0,
        payload: .manualShield
    )
    _ = router.ingest(shield, now: 1.0)

    let briefingWhileShielded = ChristmasEvent(
        sessionID: "s1", sequence: 2, source: .manual, mode: .synthetic,
        captureTime: 1.5, receiptTime: 1.5, expiresAt: 5.0, confidence: 1.0,
        payload: .officeBriefingRequest
    )
    check(router.ingest(briefingWhileShielded, now: 1.5) == .none,
          "Walk-up briefing is suppressed while Ghost Shield is active")

    let stop = ChristmasEvent(
        sessionID: "s1", sequence: 3, source: .manual, mode: .live,
        captureTime: 2.0, receiptTime: 2.0, expiresAt: 5.0, confidence: 1.0,
        payload: .manualStop
    )
    let effect = router.ingest(stop, now: 2.0)
    check(effect == .stopAutomation(keepVeil: true) && router.shieldActive && router.state == .shielded,
          "Emergency stop halts automation while preserving active Ghost Shield veil")

    let restore = ChristmasEvent(
        sessionID: "s1", sequence: 4, source: .manual, mode: .live,
        captureTime: 3.0, receiptTime: 3.0, expiresAt: 8.0, confidence: 1.0,
        payload: .manualRestore
    )
    check(router.ingest(restore, now: 3.0) == .restoreVeil && !router.shieldActive && router.state == .idle,
          "Owner restore clears Ghost Shield veil and returns to idle")
}

// 5. Display coverage warning
do {
    var router = ChristmasRouter()
    let shield = ChristmasEvent(
        sessionID: "s1", sequence: 1, source: .manual, mode: .live,
        captureTime: 1.0, receiptTime: 1.0, expiresAt: 5.0, confidence: 1.0,
        payload: .manualShield
    )
    _ = router.ingest(shield, now: 1.0)
    router.recordDisplayCoverage(connected: 2, covered: 1, at: 1.1)
    check(!router.coverageComplete && router.receipts.first?.status == .failed,
          "Incomplete multi-display coverage is flagged honestly")
}

// 6. Scene 2 · Office Intelligence tracker, occlusion & chronological forecast
do {
    var tracker = OfficeTracker(baselineOccupancy: 1, mode: .synthetic)
    let session = OfficeReplayScenario.syntheticSession()
    var sawUnknownDuringOcclusion = false
    for pt in session {
        tracker.ingest(pt)
        if pt.occluded {
            if !tracker.metrics.coverageKnown && tracker.metrics.meetingRoomOccupied == nil {
                sawUnknownDuringOcclusion = true
            }
        }
    }
    check(tracker.metrics.entries == 3 && tracker.metrics.exits == 1,
          "Scene 2: Counts entries (3 including re-entry) and exits (1) accurately")
    check(tracker.metrics.doorwayPausesIgnored >= 1,
          "Scene 2: Ignores doorway hesitation/pause without double-counting")
    check(tracker.metrics.currentOccupancy == 3,
          "Scene 2: Reconciles occupancy from known baseline (1 + 3 - 1 = 3)")
    check(sawUnknownDuringOcclusion && tracker.metrics.coverageKnown && tracker.metrics.meetingRoomOccupied == true,
          "Scene 2: Reports unknown meeting-room availability when obscured and recovers")

    let fc = OfficeForecaster.evaluate(mode: .synthetic)
    check(fc.evalSampleCount == 12 && fc.persistenceMAE.isFinite && fc.laggedRegressionMAE.isFinite,
          "Scene 2: Chronological persistence vs lagged regression forecast evaluates cleanly (n=12)")
    check(fc.unusualTrafficNow,
          "Scene 2: Rolling median/MAD detects synthetic arrival spike")

    let brief = OfficeBriefing.summaryText(metrics: tracker.metrics, forecast: fc)
    check(brief.contains("Synthetic office briefing") && brief.contains("3 entries and 1 exits"),
          "Scene 2: Walk-up briefing matches displayed counts and synthetic label")
}

// 7. Scene 4 · Cross-room torso-normalized pose filter & armed one-shot policy
do {
    // Ordinary stretch ignored
    var stretchDet = CrossRoomDetector()
    var stretchTriggered = false
    var sawStretchIgnored = false
    for s in CrossRoomScenario.ordinaryStretch.samples() {
        let a = stretchDet.update(s)
        if case .triggered = a { stretchTriggered = true }
        if a == .ordinaryStretchIgnored { sawStretchIgnored = true }
    }
    check(!stretchTriggered && sawStretchIgnored,
          "Scene 4: Ordinary wide stretch is ignored and never triggers")

    // Cropped bystander rejected
    var cropDet = CrossRoomDetector()
    var cropTriggered = false
    var sawCropRejected = false
    for s in CrossRoomScenario.croppedBystander.samples() {
        let a = cropDet.update(s)
        if case .triggered = a { cropTriggered = true }
        if a == .rejectedCropped { sawCropRejected = true }
    }
    check(!cropTriggered && sawCropRejected,
          "Scene 4: Cropped upper body without hips is rejected")

    // Multi-person ambiguous frame rejected
    var groupDet = CrossRoomDetector()
    let multi = BodyPoseSample(
        time: 0.1, leftShoulder: CGPoint(x: 0.4, y: 0.4), rightShoulder: CGPoint(x: 0.5, y: 0.4),
        leftHip: CGPoint(x: 0.4, y: 0.65), rightHip: CGPoint(x: 0.5, y: 0.65),
        leftWrist: CGPoint(x: 0.4, y: 0.2), rightWrist: CGPoint(x: 0.5, y: 0.6), personCount: 2
    )
    check(groupDet.update(multi) == .rejectedAmbiguousGroup,
          "Scene 4: Ambiguous multi-person frame is rejected")

    // Deliberate hold triggers once, disarmed signal denied, armed signal executes once & disarms
    var sigDet = CrossRoomDetector()
    var triggers = 0
    var holdCaptured = 0.0
    var heightCaptured = 0.0
    for s in CrossRoomScenario.deliberateSignal.samples() {
        if case let .triggered(h, nh) = sigDet.update(s) {
            triggers += 1
            holdCaptured = h
            heightCaptured = nh
        }
    }
    check(triggers == 1 && holdCaptured >= 1.2,
          "Scene 4: Deliberate single-arm hold triggers exactly once after >=1.2s")

    var router = ChristmasRouter()
    let unArmed = ChristmasEvent(
        sessionID: "r1", sequence: 1, source: .syntheticReplay, mode: .synthetic,
        captureTime: 1.0, receiptTime: 1.01, expiresAt: 3.0, confidence: 0.99,
        payload: .crossRoomSignal(preset: .lightFocus, holdSeconds: holdCaptured, torsoNormalizedHeight: heightCaptured)
    )
    check(router.ingest(unArmed, now: 1.05) == .none,
          "Scene 4: Disarmed signal denied despite 0.99 confidence")

    let arm = ChristmasEvent(
        sessionID: "r1", sequence: 2, source: .manual, mode: .live,
        captureTime: 2.0, receiptTime: 2.0, expiresAt: 5.0, confidence: 1.0,
        payload: .armRoom(preset: .lightFocus, armExpiresAt: 62.0)
    )
    _ = router.ingest(arm, now: 2.0)

    let armedTrigger = ChristmasEvent(
        sessionID: "r1", sequence: 3, source: .syntheticReplay, mode: .synthetic,
        captureTime: 3.0, receiptTime: 3.01, expiresAt: 5.0, confidence: 0.94,
        payload: .crossRoomSignal(preset: .lightFocus, holdSeconds: holdCaptured, torsoNormalizedHeight: heightCaptured)
    )
    check(router.ingest(armedTrigger, now: 3.05) == .executeRoomPreset(preset: .lightFocus, mode: .synthetic) &&
          router.armedPreset == nil,
          "Scene 4: Armed deliberate hold executes once and auto-disarms")

    let repeatSig = ChristmasEvent(
        sessionID: "r1", sequence: 4, source: .syntheticReplay, mode: .synthetic,
        captureTime: 5.0, receiptTime: 5.01, expiresAt: 7.0, confidence: 0.99,
        payload: .crossRoomSignal(preset: .lightFocus, holdSeconds: holdCaptured, torsoNormalizedHeight: heightCaptured)
    )
    check(router.ingest(repeatSig, now: 5.05) == .none,
          "Scene 4: Repeat signal denied after auto-disarm")
}

// 8. Scene 3 · Desk-Proximity Operator Gate, Ballistic Air Control, 3-Finger Spaces & 30x69 Extractor
do {
    // 8a. Desk-proximity filter blocks distant bystander hands
    let filter = OperatorProximityFilter(minPalmPx: 68)
    let distantBystander = OperatorProximityFilter.Candidate(points: [.indexTip: CGPoint(x: 0.4, y: 0.3)], palmPx: 40, centerY: 0.3)
    let deskOperator = OperatorProximityFilter.Candidate(points: [.indexTip: CGPoint(x: 0.5, y: 0.6)], palmPx: 112, centerY: 0.6)
    let onlyFar = filter.selectOperator(from: [distantBystander])
    check(onlyFar.points.isEmpty && onlyFar.ignoredCount == 1 && onlyFar.foregroundCount == 0,
          "Scene 3: Desk-proximity gate blocks distant bystander hand (40px < 68px)")
    let mixed = filter.selectOperator(from: [distantBystander, deskOperator])
    check(mixed.operatorPalmPx == 112 && mixed.ignoredCount == 1 && mixed.foregroundCount == 1,
          "Scene 3: Desk-proximity gate locks onto foreground operator (112px) and ignores bystander")

    // 8b. Ballistic relative cursor, micro-noise rejection, 2-frame debounced click, double-click, drag, right-click, 2-finger scroll & 3-finger Spaces
    final class RecordingPoster: AirInputPosting {
        var isTrusted: Bool = true
        var currentSystemCursor: CGPoint? = CGPoint(x: 720, y: 450)
        var moves: [CGPoint] = []
        var downs: [(CGPoint, Int64)] = []
        var drags: [CGPoint] = []
        var ups: [(CGPoint, Int64)] = []
        var rightClicks: [CGPoint] = []
        var scrolls: [(Int32, Int32)] = []
        var shortcuts: [MacShortcutAction] = []

        func moveCursor(to point: CGPoint) { moves.append(point); currentSystemCursor = point }
        func leftDown(at point: CGPoint, clickCount: Int64) { downs.append((point, clickCount)) }
        func leftDragged(to point: CGPoint) { drags.append(point) }
        func leftUp(at point: CGPoint, clickCount: Int64) { ups.append((point, clickCount)) }
        func rightClick(at point: CGPoint) { rightClicks.append(point) }
        func scroll(dx: Int32, dy: Int32, at point: CGPoint) { scrolls.append((dx, dy)) }
        func postShortcut(_ action: MacShortcutAction) { shortcuts.append(action) }
    }

    let poster = RecordingPoster()
    let engine = HandControlEngine(poster: poster)
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    // Seed from system cursor & verify tiny landmark jitter produces zero cursor drift
    _ = engine.process(tip: CGPoint(x: 0.50, y: 0.50), pinchRatio: 0.7, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 1.00, screenBounds: screen, postSystemEvents: true)
    let seededPt = poster.moves.last ?? .zero
    _ = engine.process(tip: CGPoint(x: 0.5008, y: 0.5008), pinchRatio: 0.7, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 1.033, screenBounds: screen, postSystemEvents: true)
    let afterJitter = poster.moves.last ?? .zero
    check(abs(seededPt.x - 720) < 1 && abs(afterJitter.x - seededPt.x) < 0.01 && abs(afterJitter.y - seededPt.y) < 0.01,
          "Scene 3: Ballistic cursor seeds at system cursor and eliminates micro-jitter")

    // Deliberate movement translates smoothly
    _ = engine.process(tip: CGPoint(x: 0.56, y: 0.50), pinchRatio: 0.7, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 1.066, screenBounds: screen, postSystemEvents: true)
    check((poster.moves.last?.x ?? 0) > 725,
          "Scene 3: Deliberate hand movement drives ballistic relative cursor smoothly")

    // Single-frame pinch glitch does NOT fire click (2-frame debounce)
    _ = engine.process(tip: CGPoint(x: 0.56, y: 0.50), pinchRatio: 0.30, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 1.20, screenBounds: screen, postSystemEvents: true)
    check(poster.downs.isEmpty,
          "Scene 3: Single-frame pinch dip does not misfire click (debounce active)")

    // Sustained 2-frame pinch (>=45ms) fires leftMouseDown + leftMouseUp
    _ = engine.process(tip: CGPoint(x: 0.56, y: 0.50), pinchRatio: 0.30, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 1.26, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.56, y: 0.50), pinchRatio: 0.65, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 1.32, screenBounds: screen, postSystemEvents: true)
    check(poster.downs.count == 1 && poster.downs[0].1 == 1 && poster.ups.count == 1,
          "Scene 3: Debounced pinch posts leftMouseDown + leftMouseUp click")

    // Second quick pinch within 0.45s -> double-click
    _ = engine.process(tip: CGPoint(x: 0.56, y: 0.50), pinchRatio: 0.30, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 1.44, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.56, y: 0.50), pinchRatio: 0.30, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 1.50, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.56, y: 0.50), pinchRatio: 0.65, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 1.56, screenBounds: screen, postSystemEvents: true)
    check(poster.downs.count == 2 && poster.downs[1].1 == 2,
          "Scene 3: Rapid second pinch posts double-click (clickCount=2)")

    // Hold pinch and move -> drag
    _ = engine.process(tip: CGPoint(x: 0.56, y: 0.50), pinchRatio: 0.30, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 2.00, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.56, y: 0.50), pinchRatio: 0.30, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 2.06, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.66, y: 0.55), pinchRatio: 0.30, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 2.42, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.66, y: 0.55), pinchRatio: 0.65, middlePinchRatio: 0.8,
                       scrollAnchor: nil, time: 2.50, screenBounds: screen, postSystemEvents: true)
    check(!poster.drags.isEmpty && poster.ups.count == 3,
          "Scene 3: Pinch-and-hold movement posts leftMouseDragged and releases on open")

    // Thumb + middle pinch -> right-click
    _ = engine.process(tip: CGPoint(x: 0.66, y: 0.55), pinchRatio: 0.65, middlePinchRatio: 0.25,
                       scrollAnchor: nil, time: 3.10, screenBounds: screen, postSystemEvents: true)
    check(poster.rightClicks.count == 1,
          "Scene 3: Thumb + middle pinch posts right-click")

    // Two-finger vertical move -> smooth pixel scroll
    _ = engine.process(tip: CGPoint(x: 0.5, y: 0.5), pinchRatio: 0.70, middlePinchRatio: 0.70,
                       scrollAnchor: CGPoint(x: 0.5, y: 0.5), time: 4.00, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.5, y: 0.42), pinchRatio: 0.70, middlePinchRatio: 0.70,
                       scrollAnchor: CGPoint(x: 0.5, y: 0.42), time: 4.06, screenBounds: screen, postSystemEvents: true)
    check(poster.scrolls.count == 1 && poster.scrolls[0].1 < 0,
          "Scene 3: Two-finger vertical motion posts smooth pixel scroll events")

    // Three-finger swipes -> Desktop Right & Mission Control
    _ = engine.process(tip: CGPoint(x: 0.65, y: 0.5), pinchRatio: 0.75, middlePinchRatio: 0.75,
                       scrollAnchor: nil, threeFingerAnchor: CGPoint(x: 0.65, y: 0.5),
                       time: 5.00, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.45, y: 0.5), pinchRatio: 0.75, middlePinchRatio: 0.75,
                       scrollAnchor: nil, threeFingerAnchor: CGPoint(x: 0.45, y: 0.5),
                       time: 5.15, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.5, y: 0.65), pinchRatio: 0.75, middlePinchRatio: 0.75,
                       scrollAnchor: nil, threeFingerAnchor: CGPoint(x: 0.5, y: 0.65),
                       time: 6.10, screenBounds: screen, postSystemEvents: true)
    _ = engine.process(tip: CGPoint(x: 0.5, y: 0.45), pinchRatio: 0.75, middlePinchRatio: 0.75,
                       scrollAnchor: nil, threeFingerAnchor: CGPoint(x: 0.5, y: 0.45),
                       time: 6.25, screenBounds: screen, postSystemEvents: true)
    check(poster.shortcuts == [.desktopRight, .missionControl],
          "Scene 3: 3-finger swipes dispatch Desktop Right and Mission Control shortcuts")

    // 8c. Task 05 30x69 wrist-centered feature extractor
    var extractor = GestureFeatureExtractor()
    let sampleJoints: [HandFrame.Joint: CGPoint] = [
        .wrist: CGPoint(x: 0.50, y: 0.70),
        .middleMCP: CGPoint(x: 0.50, y: 0.50),
        .thumbTip: CGPoint(x: 0.44, y: 0.46),
        .indexTip: CGPoint(x: 0.46, y: 0.44)
    ]
    var latestWindow: [[Double]]?
    for step in 0..<30 {
        latestWindow = extractor.push(
            points: sampleJoints, palmScalePx: 96, imageWidth: 640, imageHeight: 480,
            timestamp: 10.0 + Double(step) * 0.033
        )
    }
    let validShape = (latestWindow?.count == 30) && (latestWindow?.allSatisfy { $0.count == 69 && $0.allSatisfy(\.isFinite) } == true)
    let wristCentered = (latestWindow?.last?[0] == 0.0 && latestWindow?.last?[1] == 0.0 && latestWindow?.last?[2] == 1.0)
    check(validShape && wristCentered,
          "Task 05: GestureFeatureExtractor emits valid wrist-centered 30x69 finite windows")
}

// 9. Trained TCN Trigger Gate & 10-second Walk-Away Auto-Lock invariants
do {
    // 9a. LiveGestureTriggerGate requires 3 consecutive frames, cooldown & neutral rearm
    var gate = LiveGestureTriggerGate(confidenceThreshold: 0.72, requiredConsecutive: 3, cooldownSeconds: 1.1, requiredNeutralFrames: 2)
    let low = GesturePrediction(label: .desktopLeft, confidence: 0.65, topScores: [], inferenceMs: 0.1)
    let hi = GesturePrediction(label: .desktopLeft, confidence: 0.91, topScores: [], inferenceMs: 0.1)
    let idle = GesturePrediction(label: .idle, confidence: 0.95, topScores: [], inferenceMs: 0.1)

    check(gate.observe(low, at: 1.0) == nil, "Task 05: LiveGestureTriggerGate rejects below-threshold prediction")
    check(gate.observe(hi, at: 1.1) == nil && gate.observe(hi, at: 1.2) == nil,
          "Task 05: LiveGestureTriggerGate waits for 3 consecutive agreeing frames")
    check(gate.observe(hi, at: 1.3) == .desktopLeft,
          "Task 05: LiveGestureTriggerGate fires once on 3rd consecutive high-confidence frame")
    check(gate.observe(hi, at: 1.4) == nil && gate.observe(hi, at: 3.0) == nil,
          "Task 05: LiveGestureTriggerGate blocks repeat trigger until neutral rearm")
    _ = gate.observe(idle, at: 3.1)
    _ = gate.observe(idle, at: 3.2)
    _ = gate.observe(hi, at: 3.3)
    _ = gate.observe(hi, at: 3.4)
    check(gate.observe(hi, at: 3.5) == .desktopLeft,
          "Task 05: LiveGestureTriggerGate rearms cleanly after 2 neutral frames and cooldown")

    // 9b. WalkAwayTracker: 5s privacy veil + STRICT owner-only auto-reveal (rejects strangers & 2nd person) + OS Lock mode
    var away = WalkAwayTracker()
    check(away.update(operatorPresent: false, ownerRecognized: false, at: 1.0) == .none &&
          away.update(operatorPresent: false, ownerRecognized: false, at: 20.0) == .none,
          "Away 5s: Never activates before seeing operator seated at least once")
    check(away.update(operatorPresent: true, ownerRecognized: true, at: 21.0) == .none,
          "Away 5s: Arms once seated operator is seen")
    check(away.update(operatorPresent: false, ownerRecognized: false, at: 22.0) == .none &&
          away.update(operatorPresent: false, ownerRecognized: false, at: 24.0) == .none,
          "Away 5s: Stays silent for first 2.4s of absence")
    let warn = away.update(operatorPresent: false, ownerRecognized: false, at: 25.0)
    var warned = false
    if case let .warning(rem) = warn { warned = rem > 1.5 && rem < 2.5 }
    check(warned, "Away 5s: Emits countdown warning after 2.5s absent")
    check(away.update(operatorPresent: true, ownerRecognized: true, at: 26.0) == .none && away.absentSeconds == 0,
          "Away 5s: Returning before 5s cleanly cancels countdown")
    _ = away.update(operatorPresent: false, ownerRecognized: false, at: 30.0)
    check(away.update(operatorPresent: false, ownerRecognized: false, at: 35.0) == .activateAwayVeil && away.veiledByAbsence,
          "Away 5s: Activates Ghost Shield veil at 5.0s continuous absence")
    // Unrecognised stranger sitting down NEVER reveals the veil!
    check(away.update(operatorPresent: true, ownerRecognized: false, secondPersonDetected: false, at: 36.0) == .none &&
          away.update(operatorPresent: true, ownerRecognized: false, secondPersonDetected: false, at: 37.0) == .none &&
          away.veiledByAbsence,
          "Away 5s: Stranger sitting down does NOT lift veil (owner recognition required)")
    // Auto-restore blocked if a second person is in view alongside owner
    check(away.update(operatorPresent: true, ownerRecognized: true, secondPersonDetected: true, at: 37.5) == .none &&
          away.update(operatorPresent: true, ownerRecognized: true, secondPersonDetected: true, at: 38.5) == .none,
          "Away 5s: Does NOT auto-reveal veil while a second person is visible")
    // Auto-restore succeeds ONLY once verified owner sits back down alone for 0.6s
    check(away.update(operatorPresent: true, ownerRecognized: true, secondPersonDetected: false, at: 39.0) == .none,
          "Away 5s: Waits 0.6s steady owner return before lifting veil")
    check(away.update(operatorPresent: true, ownerRecognized: true, secondPersonDetected: false, at: 39.7) == .autoRestoreVeil && !away.veiledByAbsence,
          "Away 5s: Automatically lifts away veil ONLY when verified owner sits back down")

    // OS Lock mode locks at 5s and enforces 15s cooldown (never claims auto-unlock)
    var osAway = WalkAwayTracker(mode: .osLock)
    _ = osAway.update(operatorPresent: true, ownerRecognized: true, at: 1.0)
    _ = osAway.update(operatorPresent: false, ownerRecognized: false, at: 2.0)
    check(osAway.update(operatorPresent: false, ownerRecognized: false, at: 7.0) == .lockOSNow,
          "Away 5s (OS Lock mode): Triggers macOS ⌃⌘Q lock at 5.0s absence")
    check(osAway.update(operatorPresent: false, ownerRecognized: false, at: 15.0) == .none,
          "Away 5s (OS Lock mode): Enforces post-lock cooldown and requires operator return")
}

print("==> Summary: \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
SWIFT

sed -n '/^final class OverlayPanel:/,/^}/p; /^final class EventForwardingHostingView/,/^}/p' "$src/App.swift" > "$tmp/panel_stub.swift"
{ echo 'import AppKit'; echo 'import SwiftUI'; cat "$tmp/panel_stub.swift"; } > "$tmp/panel_stub_imports.swift"

swiftc -swift-version 6 \
    -module-cache-path /tmp/christmas-clang-cache \
    "$tmp/panel_stub_imports.swift" \
    "$src/ChristmasPolicy.swift" \
    "$src/OfficeIntelligence.swift" \
    "$src/CrossRoomControl.swift" \
    "$src/OwnerVerifier.swift" \
    "$src/HandCamera.swift" \
    "$src/HandControlEngine.swift" \
    "$src/GestureRecorder.swift" \
    "$root/experiments/baselines/"*.swift \
    "$src/PresenceLock.swift" \
    "$tmp/main.swift" \
    -o "$tmp/verify_replay"

"$tmp/verify_replay"
