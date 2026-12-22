import Foundation
import Testing
@testable import SkyfallApp

@Suite("Christmas Policy & Ghost Shield Synthetic Replay")
struct ChristmasPolicyTests {

    @Test("Strict JSON decoder rejects unknown top-level keys")
    func rejectsUnknownKeys() {
        let json = """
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
          "unexpectedField": true
        }
        """
        #expect(throws: EventValidationError.unknownKeys(["unexpectedField"])) {
            _ = try ChristmasEvent.decodeStrict(Data(json.utf8))
        }
    }

    @Test("Router rejects invalid ranges, duplicates, out-of-order and stale events")
    func guardsBoundaryInvariants() {
        var router = ChristmasRouter()

        // Invalid confidence (> 1)
        let badConf = ChristmasEvent(
            sessionID: "s1", sequence: 1, source: .syntheticReplay, mode: .synthetic,
            captureTime: 1.0, receiptTime: 1.01, expiresAt: 2.0, confidence: 1.5,
            payload: .manualShield
        )
        #expect(router.ingest(badConf, now: 1.02) == .none)
        #expect(router.receipts.first?.status == .failed)

        // Valid event at seq 2
        let ok = ChristmasEvent(
            sessionID: "s1", sequence: 2, source: .syntheticReplay, mode: .synthetic,
            captureTime: 1.0, receiptTime: 1.01, expiresAt: 2.0, confidence: 0.9,
            payload: .armRoom(preset: .lightFocus, armExpiresAt: 10.0)
        )
        _ = router.ingest(ok, now: 1.02)
        #expect(router.state == .armed)

        // Duplicate sequence 2 rejected
        let dup = ChristmasEvent(
            sessionID: "s1", sequence: 2, source: .syntheticReplay, mode: .synthetic,
            captureTime: 1.1, receiptTime: 1.11, expiresAt: 2.5, confidence: 0.9,
            payload: .manualShield
        )
        #expect(router.ingest(dup, now: 1.12) == .none)
        #expect(!router.shieldActive)
        #expect(router.receipts.first?.status == .failed)

        // Stale event rejected
        let stale = ChristmasEvent(
            sessionID: "s1", sequence: 3, source: .syntheticReplay, mode: .synthetic,
            captureTime: 1.0, receiptTime: 1.01, expiresAt: 1.5, confidence: 0.9,
            payload: .manualShield
        )
        #expect(router.ingest(stale, now: 2.0) == .none)
        #expect(!router.shieldActive)
        #expect(router.receipts.first?.status == .failed)
    }

    @Test("GS-01 Walks A, B, C deterministic replay matches geometry and baseline comparison")
    func ghostShieldWalksDeterministic() {
        let a1 = ChristmasRouter.replayDeterministic(.walkA)
        let a2 = ChristmasRouter.replayDeterministic(.walkA)
        #expect(a1.velocityTriggerTime == a2.velocityTriggerTime)
        #expect(a1.velocityLeadSeconds == a2.velocityLeadSeconds)
        #expect(a1.receipts.map(\.action) == a2.receipts.map(\.action))
        #expect(a1.receipts.map(\.status) == a2.receipts.map(\.status))

        // Walk A: velocity triggers at t = 1.0s with 2.0s lead
        #expect(abs((a1.velocityTriggerTime ?? -1) - 1.0) < 0.05)
        #expect(abs((a1.velocityLeadSeconds ?? -1) - 2.0) < 0.05)
        #expect(a1.finalState == .shielded)

        // Walk B: constant-velocity stays quiet while fixed-distance baseline false-alarms
        let b = ChristmasRouter.replayDeterministic(.walkB)
        #expect(b.velocityTriggerTime == nil)
        #expect(b.distanceBaselineTriggerTime != nil)
        #expect(b.finalState == .idle)

        // Walk C: identical to A at t = 1.0s before stop at (2, 0.5), so constant-velocity triggers at 1.0s
        let c = ChristmasRouter.replayDeterministic(.walkC)
        #expect(abs((c.velocityTriggerTime ?? -1) - 1.0) < 0.05)
        #expect(c.finalState == .shielded)
    }

    @Test("Emergency stop halts automation while preserving active Ghost Shield veil")
    func stopPreservesVeil() {
        var router = ChristmasRouter()
        let shieldEvent = ChristmasEvent(
            sessionID: "s1", sequence: 1, source: .manual, mode: .live,
            captureTime: 1.0, receiptTime: 1.0, expiresAt: 5.0, confidence: 1.0,
            payload: .manualShield
        )
        let e1 = router.ingest(shieldEvent, now: 1.0)
        #expect(e1 == .activateVeil(mode: .live, reason: "Manual Ghost Shield", leadTime: nil))
        #expect(router.shieldActive)

        let stopEvent = ChristmasEvent(
            sessionID: "s1", sequence: 2, source: .manual, mode: .live,
            captureTime: 2.0, receiptTime: 2.0, expiresAt: 5.0, confidence: 1.0,
            payload: .manualStop
        )
        let e2 = router.ingest(stopEvent, now: 2.0)
        #expect(e2 == .stopAutomation(keepVeil: true))
        #expect(router.shieldActive)
        #expect(router.state == .shielded)

        // Only explicit owner restore clears the veil
        let restoreEvent = ChristmasEvent(
            sessionID: "s1", sequence: 3, source: .manual, mode: .live,
            captureTime: 3.0, receiptTime: 3.0, expiresAt: 8.0, confidence: 1.0,
            payload: .manualRestore
        )
        let e3 = router.ingest(restoreEvent, now: 3.0)
        #expect(e3 == .restoreVeil)
        #expect(!router.shieldActive)
        #expect(router.state == .idle)
    }

    @Test("High model confidence never bypasses arming or expiry policy")
    func confidenceCannotGrantAuthority() {
        var router = ChristmasRouter()
        // Disarmed signal with 0.99 confidence must be denied
        let unArmed = ChristmasEvent(
            sessionID: "s1", sequence: 1, source: .syntheticReplay, mode: .synthetic,
            captureTime: 1.0, receiptTime: 1.01, expiresAt: 3.0, confidence: 0.99,
            payload: .crossRoomSignal(preset: .lightFocus, holdSeconds: 1.5, torsoNormalizedHeight: 0.8)
        )
        #expect(router.ingest(unArmed, now: 1.05) == .none)
        #expect(router.receipts.first?.status == .failed)

        // Arming allows one-shot execution, then disarms automatically
        let arm = ChristmasEvent(
            sessionID: "s1", sequence: 2, source: .manual, mode: .live,
            captureTime: 2.0, receiptTime: 2.0, expiresAt: 5.0, confidence: 1.0,
            payload: .armRoom(preset: .lightFocus, armExpiresAt: 62.0)
        )
        _ = router.ingest(arm, now: 2.0)
        #expect(router.state == .armed)

        let first = ChristmasEvent(
            sessionID: "s1", sequence: 3, source: .syntheticReplay, mode: .synthetic,
            captureTime: 3.0, receiptTime: 3.01, expiresAt: 5.0, confidence: 0.95,
            payload: .crossRoomSignal(preset: .lightFocus, holdSeconds: 1.4, torsoNormalizedHeight: 0.7)
        )
        #expect(router.ingest(first, now: 3.05) == .executeRoomPreset(preset: .lightFocus, mode: .synthetic))
        #expect(router.armedPreset == nil)

        // Second signal without re-arming must be denied
        let repeatSignal = ChristmasEvent(
            sessionID: "s1", sequence: 4, source: .syntheticReplay, mode: .synthetic,
            captureTime: 5.0, receiptTime: 5.01, expiresAt: 7.0, confidence: 0.99,
            payload: .crossRoomSignal(preset: .lightFocus, holdSeconds: 1.5, torsoNormalizedHeight: 0.8)
        )
        #expect(router.ingest(repeatSignal, now: 5.05) == .none)
        #expect(router.receipts.first?.status == .failed)
    }

    @Test("Incomplete display coverage emits warning receipt")
    func incompleteDisplayCoverageFlagged() {
        var router = ChristmasRouter()
        let shield = ChristmasEvent(
            sessionID: "s1", sequence: 1, source: .manual, mode: .live,
            captureTime: 1.0, receiptTime: 1.0, expiresAt: 5.0, confidence: 1.0,
            payload: .manualShield
        )
        _ = router.ingest(shield, now: 1.0)
        router.recordDisplayCoverage(connected: 2, covered: 1, at: 1.1)
        #expect(!router.coverageComplete)
        #expect(router.receipts.first?.status == .failed)
    }
}
