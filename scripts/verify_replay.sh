#!/usr/bin/env bash
# Deterministic synthetic replay & policy invariant verification.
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

print("==> Synthetic replay & policy verification (SYNTHETIC ONLY — no live capture)")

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

// 3. GS-01 Walks A, B, C deterministic replay
do {
    let a1 = ChristmasRouter.replayDeterministic(.walkA)
    let a2 = ChristmasRouter.replayDeterministic(.walkA)
    check(a1.velocityTriggerTime == a2.velocityTriggerTime &&
          a1.receipts.map(\.action) == a2.receipts.map(\.action) &&
          a1.receipts.map(\.status) == a2.receipts.map(\.status),
          "Deterministic replay yields identical order and receipts across runs")
    check(abs((a1.velocityTriggerTime ?? -1) - 1.0) < 0.05 &&
          abs((a1.velocityLeadSeconds ?? -1) - 2.0) < 0.05 &&
          a1.finalState == .shielded,
          "Walk A triggers veil at 1.0s with 2.0s predicted lead")

    let b = ChristmasRouter.replayDeterministic(.walkB)
    check(b.velocityTriggerTime == nil && b.distanceBaselineTriggerTime != nil && b.finalState == .idle,
          "Walk B stays quiet on constant-velocity while distance baseline false-alarms")

    let c = ChristmasRouter.replayDeterministic(.walkC)
    check(abs((c.velocityTriggerTime ?? -1) - 1.0) < 0.05 && c.finalState == .shielded,
          "Walk C triggers at 1.0s before future stop at (2, 0.5) is observable")
}

// 4. Emergency stop preserves active Ghost Shield veil
do {
    var router = ChristmasRouter()
    let shield = ChristmasEvent(
        sessionID: "s1", sequence: 1, source: .manual, mode: .live,
        captureTime: 1.0, receiptTime: 1.0, expiresAt: 5.0, confidence: 1.0,
        payload: .manualShield
    )
    _ = router.ingest(shield, now: 1.0)

    let stop = ChristmasEvent(
        sessionID: "s1", sequence: 2, source: .manual, mode: .live,
        captureTime: 2.0, receiptTime: 2.0, expiresAt: 5.0, confidence: 1.0,
        payload: .manualStop
    )
    let effect = router.ingest(stop, now: 2.0)
    check(effect == .stopAutomation(keepVeil: true) && router.shieldActive && router.state == .shielded,
          "Emergency stop halts automation while preserving active Ghost Shield veil")

    let restore = ChristmasEvent(
        sessionID: "s1", sequence: 3, source: .manual, mode: .live,
        captureTime: 3.0, receiptTime: 3.0, expiresAt: 8.0, confidence: 1.0,
        payload: .manualRestore
    )
    check(router.ingest(restore, now: 3.0) == .restoreVeil && !router.shieldActive && router.state == .idle,
          "Owner restore clears Ghost Shield veil and returns to idle")
}

// 5. High confidence cannot bypass arming; one-shot disarm prevents repeats
do {
    var router = ChristmasRouter()
    let unArmed = ChristmasEvent(
        sessionID: "s1", sequence: 1, source: .syntheticReplay, mode: .synthetic,
        captureTime: 1.0, receiptTime: 1.01, expiresAt: 3.0, confidence: 0.99,
        payload: .crossRoomSignal(preset: .lightFocus, holdSeconds: 1.5, torsoNormalizedHeight: 0.8)
    )
    check(router.ingest(unArmed, now: 1.05) == .none,
          "Disarmed cross-room signal denied despite 0.99 confidence")

    let arm = ChristmasEvent(
        sessionID: "s1", sequence: 2, source: .manual, mode: .live,
        captureTime: 2.0, receiptTime: 2.0, expiresAt: 5.0, confidence: 1.0,
        payload: .armRoom(preset: .lightFocus, armExpiresAt: 62.0)
    )
    _ = router.ingest(arm, now: 2.0)

    let first = ChristmasEvent(
        sessionID: "s1", sequence: 3, source: .syntheticReplay, mode: .synthetic,
        captureTime: 3.0, receiptTime: 3.01, expiresAt: 5.0, confidence: 0.95,
        payload: .crossRoomSignal(preset: .lightFocus, holdSeconds: 1.4, torsoNormalizedHeight: 0.7)
    )
    check(router.ingest(first, now: 3.05) == .executeRoomPreset(preset: .lightFocus, mode: .synthetic) &&
          router.armedPreset == nil,
          "Armed deliberate hold executes once and disarms automatically")

    let repeatSig = ChristmasEvent(
        sessionID: "s1", sequence: 4, source: .syntheticReplay, mode: .synthetic,
        captureTime: 5.0, receiptTime: 5.01, expiresAt: 7.0, confidence: 0.99,
        payload: .crossRoomSignal(preset: .lightFocus, holdSeconds: 1.5, torsoNormalizedHeight: 0.8)
    )
    check(router.ingest(repeatSig, now: 5.05) == .none,
          "Repeat cross-room signal denied after automatic disarm")
}

// 6. Display coverage warning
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

print("==> Summary: \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
SWIFT

swiftc -swift-version 6 \
    -module-cache-path /tmp/christmas-clang-cache \
    "$src/ChristmasPolicy.swift" \
    "$tmp/main.swift" \
    -o "$tmp/verify_replay"

"$tmp/verify_replay"
