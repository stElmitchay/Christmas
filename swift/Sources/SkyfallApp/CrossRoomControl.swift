import Foundation
import CoreGraphics

struct BodyPoseSample: Sendable, Equatable {
    let time: Double
    let leftShoulder: CGPoint?
    let rightShoulder: CGPoint?
    let leftHip: CGPoint?
    let rightHip: CGPoint?
    let leftWrist: CGPoint?
    let rightWrist: CGPoint?
    let personCount: Int
}

enum CrossRoomAssessment: Sendable, Equatable {
    case idle
    case holding(elapsed: Double, required: Double)
    case triggered(holdSeconds: Double, normalizedHeight: Double)
    case ordinaryStretchIgnored
    case rejectedCropped
    case rejectedAmbiguousGroup
}

/// Torso-normalized cross-room pose signal filter (Task 09 & 14).
/// Coordinates use top-left origin (y increases downward, matching HandFrame/SwiftUI).
/// Rejects cropped frames, ambiguous multi-person frames, and wide/brief stretches.
struct CrossRoomDetector: Sendable {
    let requiredHoldSeconds: Double
    let minNormalizedHeight: Double
    let maxStretchSpan: Double
    let maxDrift: Double

    private var holdStart: Double?
    private var holdAnchor: CGPoint?
    private var lastTime: Double = 0
    private var needsRearm = false

    init(
        requiredHoldSeconds: Double = 1.2,
        minNormalizedHeight: Double = 0.45,
        maxStretchSpan: Double = 1.85,
        maxDrift: Double = 0.14
    ) {
        self.requiredHoldSeconds = requiredHoldSeconds
        self.minNormalizedHeight = minNormalizedHeight
        self.maxStretchSpan = maxStretchSpan
        self.maxDrift = maxDrift
    }

    mutating func reset() {
        holdStart = nil
        holdAnchor = nil
        lastTime = 0
        needsRearm = false
    }

    mutating func update(_ sample: BodyPoseSample) -> CrossRoomAssessment {
        if sample.time - lastTime > 0.35 || sample.time < lastTime {
            holdStart = nil
            holdAnchor = nil
        }
        lastTime = sample.time

        guard sample.personCount == 1 else {
            holdStart = nil
            holdAnchor = nil
            return sample.personCount > 1 ? .rejectedAmbiguousGroup : .idle
        }
        guard let ls = sample.leftShoulder, let rs = sample.rightShoulder,
              let lh = sample.leftHip, let rh = sample.rightHip else {
            holdStart = nil
            holdAnchor = nil
            return .rejectedCropped
        }

        let shoulderMid = CGPoint(x: (ls.x + rs.x) * 0.5, y: (ls.y + rs.y) * 0.5)
        let hipMid = CGPoint(x: (lh.x + rh.x) * 0.5, y: (lh.y + rh.y) * 0.5)
        let torsoHeight = hypot(shoulderMid.x - hipMid.x, shoulderMid.y - hipMid.y)
        guard torsoHeight >= 0.08 else {
            holdStart = nil
            holdAnchor = nil
            return .rejectedCropped
        }

        let wrists = [sample.leftWrist, sample.rightWrist].compactMap { $0 }
        guard !wrists.isEmpty else {
            holdStart = nil
            holdAnchor = nil
            needsRearm = false
            return .idle
        }

        // Reject wide two-arm stretches (classic false positive when stretching at a desk/across room)
        if let lw = sample.leftWrist, let rw = sample.rightWrist {
            let leftAbove = (shoulderMid.y - lw.y) / torsoHeight
            let rightAbove = (shoulderMid.y - rw.y) / torsoHeight
            let lateralSpan = abs(lw.x - rw.x) / torsoHeight
            if leftAbove > 0.2 && rightAbove > 0.2 && lateralSpan > maxStretchSpan {
                holdStart = nil
                holdAnchor = nil
                return .ordinaryStretchIgnored
            }
        }

        // Highest wrist relative to shoulder midpoint, normalized by torso height
        let bestWrist = wrists.min { $0.y < $1.y }!
        let normalizedHeight = (shoulderMid.y - bestWrist.y) / torsoHeight

        if normalizedHeight < minNormalizedHeight * 0.5 {
            holdStart = nil
            holdAnchor = nil
            needsRearm = false
            return .idle
        }

        guard normalizedHeight >= minNormalizedHeight else {
            holdStart = nil
            holdAnchor = nil
            return .idle
        }

        if needsRearm {
            return .idle
        }

        if let anchor = holdAnchor,
           hypot(anchor.x - bestWrist.x, anchor.y - bestWrist.y) > maxDrift {
            holdStart = sample.time
            holdAnchor = bestWrist
            return .holding(elapsed: 0, required: requiredHoldSeconds)
        }

        if holdStart == nil {
            holdStart = sample.time
            holdAnchor = bestWrist
        }
        let elapsed = sample.time - (holdStart ?? sample.time)
        if elapsed >= requiredHoldSeconds {
            needsRearm = true
            holdStart = nil
            holdAnchor = nil
            return .triggered(holdSeconds: elapsed, normalizedHeight: normalizedHeight)
        }
        return .holding(elapsed: elapsed, required: requiredHoldSeconds)
    }
}

enum CrossRoomScenario: String, CaseIterable, Identifiable, Sendable {
    case ordinaryStretch = "Ordinary stretch"
    case croppedBystander = "Cropped body"
    case deliberateSignal = "Deliberate hold"

    var id: String { rawValue }

    var summary: String {
        switch self {
        case .ordinaryStretch: "Wide two-arm stretch for 1.6s — must be ignored"
        case .croppedBystander: "Upper body only (missing hips) — must be rejected"
        case .deliberateSignal: "Single raised arm held steady for 1.5s — triggers armed preset once"
        }
    }

    func samples() -> [BodyPoseSample] {
        var result: [BodyPoseSample] = []
        let ls = CGPoint(x: 0.44, y: 0.42)
        let rs = CGPoint(x: 0.56, y: 0.42)
        let lh = CGPoint(x: 0.45, y: 0.66)
        let rh = CGPoint(x: 0.55, y: 0.66) // torsoHeight = 0.24
        for step in 0...16 {
            let t = Double(step) * 0.1
            switch self {
            case .ordinaryStretch:
                // Both wrists high and wide apart (span 0.62 / 0.24 = 2.58 > 1.85)
                result.append(BodyPoseSample(
                    time: t, leftShoulder: ls, rightShoulder: rs, leftHip: lh, rightHip: rh,
                    leftWrist: CGPoint(x: 0.19, y: 0.28),
                    rightWrist: CGPoint(x: 0.81, y: 0.28),
                    personCount: 1
                ))
            case .croppedBystander:
                result.append(BodyPoseSample(
                    time: t, leftShoulder: ls, rightShoulder: rs, leftHip: nil, rightHip: nil,
                    leftWrist: CGPoint(x: 0.44, y: 0.22),
                    rightWrist: CGPoint(x: 0.58, y: 0.58),
                    personCount: 1
                ))
            case .deliberateSignal:
                // Single raised arm held steady (height = (0.42 - 0.24) / 0.24 = 0.75 >= 0.45)
                result.append(BodyPoseSample(
                    time: t, leftShoulder: ls, rightShoulder: rs, leftHip: lh, rightHip: rh,
                    leftWrist: CGPoint(x: 0.43, y: 0.24),
                    rightWrist: CGPoint(x: 0.58, y: 0.64),
                    personCount: 1
                ))
            }
        }
        return result
    }
}

struct RoomAdapterState: Sendable, Equatable {
    var simulatedLampOn = false
    var simulatedLampLabel = "Off (SIMULATED)"
    var simulatedMeetingStatus = "Available (SIMULATED)"
    var lastPresetExecuted: RoomPreset?
}
