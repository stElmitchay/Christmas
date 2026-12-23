import Foundation

enum EvidenceMode: String, Codable, Sendable, CaseIterable {
    case live = "LIVE"
    case stagedReplay = "STAGED REPLAY"
    case synthetic = "SYNTHETIC"
    case unverified = "UNVERIFIED"
}

enum EventSource: String, Codable, Sendable, CaseIterable {
    case deskCamera = "desk_camera"
    case roomCamera = "room_camera"
    case syntheticReplay = "synthetic_replay"
    case voice = "voice"
    case manual = "manual"
    case system = "system"
}

enum PolicyState: String, Codable, Sendable {
    case idle = "Idle"
    case armed = "Armed"
    case confirming = "Confirming"
    case executing = "Executing"
    case shielded = "Shielded"
    case stopped = "Stopped"
}

enum ReceiptStatus: String, Codable, Sendable {
    case requested = "Requested"
    case executed = "Executed"
    case failed = "Failed"
    case unknown = "Unknown"
}

enum RoomPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case lightFocus = "Desk lamp · Focus"
    case meetingStatus = "Status · In meeting"
    case focusTimer = "Local · 25m focus"
    case ghostShield = "Local · Ghost Shield"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .lightFocus: "lamp.desk.fill"
        case .meetingStatus: "person.crop.circle.badge.clock"
        case .focusTimer: "timer"
        case .ghostShield: "shield.lefthalf.filled"
        }
    }

    var adapterStatus: String {
        switch self {
        case .lightFocus, .meetingStatus: "SIMULATED"
        case .focusTimer, .ghostShield: "LIVE LOCAL"
        }
    }
}

enum EventPayload: Codable, Sendable, Equatable {
    case approach(x: Double, y: Double, trackID: Int)
    case manualShield
    case manualRestore
    case manualStop
    case armRoom(preset: RoomPreset, armExpiresAt: Double)
    case disarmRoom
    case crossRoomSignal(preset: RoomPreset, holdSeconds: Double, torsoNormalizedHeight: Double)
    case officeBriefingRequest
}

enum EventValidationError: Error, LocalizedError, Equatable {
    case unknownKeys([String])
    case invalidField(String)

    var errorDescription: String? {
        switch self {
        case .unknownKeys(let keys): "Unknown event keys: \(keys.sorted().joined(separator: ", "))"
        case .invalidField(let reason): reason
        }
    }
}

struct ChristmasEvent: Codable, Sendable, Equatable {
    let sessionID: String
    let sequence: UInt64
    let source: EventSource
    let mode: EvidenceMode
    let captureTime: Double
    let receiptTime: Double
    let expiresAt: Double
    let confidence: Double
    let payload: EventPayload

    private static let allowedTopLevelKeys: Set<String> = [
        "sessionID", "sequence", "source", "mode",
        "captureTime", "receiptTime", "expiresAt", "confidence", "payload"
    ]

    func validate() throws {
        guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EventValidationError.invalidField("empty sessionID")
        }
        guard captureTime.isFinite, captureTime >= 0 else {
            throw EventValidationError.invalidField("invalid captureTime")
        }
        guard receiptTime.isFinite, receiptTime >= captureTime else {
            throw EventValidationError.invalidField("receiptTime precedes captureTime")
        }
        guard expiresAt.isFinite, expiresAt > captureTime else {
            throw EventValidationError.invalidField("expiresAt must exceed captureTime")
        }
        guard confidence.isFinite, (0.0...1.0).contains(confidence) else {
            throw EventValidationError.invalidField("confidence out of [0, 1]")
        }
        switch payload {
        case let .approach(x, y, trackID):
            guard x.isFinite, y.isFinite, (-20.0...40.0).contains(x), (-20.0...40.0).contains(y), trackID >= 0 else {
                throw EventValidationError.invalidField("approach coordinates or trackID out of range")
            }
        case let .armRoom(_, armExpiresAt):
            guard armExpiresAt.isFinite, armExpiresAt > captureTime else {
                throw EventValidationError.invalidField("armExpiresAt must exceed captureTime")
            }
        case let .crossRoomSignal(_, holdSeconds, torsoNormalizedHeight):
            guard holdSeconds.isFinite, holdSeconds >= 0, holdSeconds <= 30,
                  torsoNormalizedHeight.isFinite, torsoNormalizedHeight >= -2, torsoNormalizedHeight <= 4 else {
                throw EventValidationError.invalidField("cross-room signal metrics out of range")
            }
        case .manualShield, .manualRestore, .manualStop, .disarmRoom, .officeBriefingRequest:
            break
        }
    }

    /// Strict boundary decoder: rejects unknown top-level keys and validates all ranges.
    static func decodeStrict(_ data: Data) throws -> ChristmasEvent {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EventValidationError.invalidField("top-level JSON must be an object")
        }
        let unknown = Set(object.keys).subtracting(allowedTopLevelKeys)
        if !unknown.isEmpty {
            throw EventValidationError.unknownKeys(Array(unknown))
        }
        let event = try JSONDecoder().decode(ChristmasEvent.self, from: data)
        try event.validate()
        return event
    }
}

struct ActionReceipt: Identifiable, Sendable, Equatable {
    let id: UUID
    let sequence: UInt64
    let action: String
    let source: EventSource
    let mode: EvidenceMode
    let status: ReceiptStatus
    let reason: String
    let timestamp: Double
    let leadTimeSeconds: Double?

    init(
        id: UUID = UUID(),
        sequence: UInt64,
        action: String,
        source: EventSource,
        mode: EvidenceMode,
        status: ReceiptStatus,
        reason: String,
        timestamp: Double,
        leadTimeSeconds: Double? = nil
    ) {
        self.id = id
        self.sequence = sequence
        self.action = action
        self.source = source
        self.mode = mode
        self.status = status
        self.reason = reason
        self.timestamp = timestamp
        self.leadTimeSeconds = leadTimeSeconds
    }
}

struct ApproachEvaluation: Sendable, Equatable {
    let x: Double
    let y: Double
    let speed: Double?
    let timeToDesk: Double?
    let distanceToDesk: Double
    let velocityShouldShield: Bool
    let distanceBaselineAlert: Bool
}

/// Constant-velocity approach forecaster paired with a fixed-distance baseline.
/// Desk boundary matches GS-01: x in [0, 1] m, y in [0, 1] m.
struct ApproachPredictor: Sendable {
    let deskMinX: Double
    let deskMaxX: Double
    let deskMinY: Double
    let deskMaxY: Double
    var leadWindowSeconds: Double
    var distanceThreshold: Double
    private var history: [Int: [(time: Double, x: Double, y: Double)]] = [:]

    init(
        deskMinX: Double = 0, deskMaxX: Double = 1,
        deskMinY: Double = 0, deskMaxY: Double = 1,
        leadWindowSeconds: Double = 2.0,
        distanceThreshold: Double = 2.5
    ) {
        self.deskMinX = deskMinX
        self.deskMaxX = deskMaxX
        self.deskMinY = deskMinY
        self.deskMaxY = deskMaxY
        self.leadWindowSeconds = leadWindowSeconds
        self.distanceThreshold = distanceThreshold
    }

    mutating func reset() { history.removeAll() }

    mutating func update(trackID: Int, time: Double, x: Double, y: Double) -> ApproachEvaluation {
        var samples = history[trackID, default: []]
        samples.append((time, x, y))
        if samples.count > 60 { samples.removeFirst(samples.count - 60) }
        history[trackID] = samples

        let dxRect = max(deskMinX - x, 0, x - deskMaxX)
        let dyRect = max(deskMinY - y, 0, y - deskMaxY)
        let dist = hypot(dxRect, dyRect)
        let distanceAlert = dist <= distanceThreshold + 1e-8

        let targetLookback = time - 1.0
        guard let first = samples.first, time - first.time >= 1.0 - 1e-6 else {
            return ApproachEvaluation(
                x: x, y: y, speed: nil, timeToDesk: nil,
                distanceToDesk: dist, velocityShouldShield: false, distanceBaselineAlert: distanceAlert
            )
        }
        let ref = samples.min { abs($0.time - targetLookback) < abs($1.time - targetLookback) } ?? first
        let dt = time - ref.time
        guard dt > 1e-4 else {
            return ApproachEvaluation(
                x: x, y: y, speed: nil, timeToDesk: nil,
                distanceToDesk: dist, velocityShouldShield: false, distanceBaselineAlert: distanceAlert
            )
        }
        let vx = (x - ref.x) / dt
        let vy = (y - ref.y) / dt
        let speed = hypot(vx, vy)
        let tHit = firstIntersectionTime(x: x, y: y, vx: vx, vy: vy)
        let shouldShield = tHit.map { $0 <= leadWindowSeconds + 1e-6 } ?? false

        return ApproachEvaluation(
            x: x, y: y, speed: speed, timeToDesk: tHit,
            distanceToDesk: dist, velocityShouldShield: shouldShield, distanceBaselineAlert: distanceAlert
        )
    }

    private func firstIntersectionTime(x: Double, y: Double, vx: Double, vy: Double) -> Double? {
        if (deskMinX...deskMaxX).contains(x) && (deskMinY...deskMaxY).contains(y) {
            return 0
        }
        guard hypot(vx, vy) > 1e-4 else { return nil }
        var tMin = 0.0
        var tMax = Double.infinity

        if abs(vx) < 1e-9 {
            guard (deskMinX...deskMaxX).contains(x) else { return nil }
        } else {
            let tx1 = (deskMinX - x) / vx
            let tx2 = (deskMaxX - x) / vx
            tMin = max(tMin, min(tx1, tx2))
            tMax = min(tMax, max(tx1, tx2))
        }

        if abs(vy) < 1e-9 {
            guard (deskMinY...deskMaxY).contains(y) else { return nil }
        } else {
            let ty1 = (deskMinY - y) / vy
            let ty2 = (deskMaxY - y) / vy
            tMin = max(tMin, min(ty1, ty2))
            tMax = min(tMax, max(ty1, ty2))
        }

        guard tMax >= tMin, tMax >= 0 else { return nil }
        return max(0, tMin)
    }
}

enum RouterEffect: Sendable, Equatable {
    case none
    case activateVeil(mode: EvidenceMode, reason: String, leadTime: Double?)
    case restoreVeil
    case stopAutomation(keepVeil: Bool)
    case executeRoomPreset(preset: RoomPreset, mode: EvidenceMode)
    case speakBriefing(mode: EvidenceMode)
}

/// Deterministic policy router. Owns state, expiry, sequence monotonicity and action receipts.
/// Models never dispatch actions directly; every candidate passes through here.
struct ChristmasRouter: Sendable {
    private(set) var state: PolicyState = .idle
    private(set) var shieldActive = false
    private(set) var shieldMode: EvidenceMode?
    private(set) var shieldLeadTime: Double?
    private(set) var armedPreset: (preset: RoomPreset, expiresAt: Double)?
    private(set) var lastApproach: ApproachEvaluation?
    private(set) var receipts: [ActionReceipt] = []
    private(set) var connectedDisplays = 1
    private(set) var coveredDisplays = 0
    private(set) var coverageComplete = true

    var predictor = ApproachPredictor()
    private var lastSequenceByStream: [String: UInt64] = [:]

    mutating func resetForReplay() {
        state = .idle
        shieldActive = false
        shieldMode = nil
        shieldLeadTime = nil
        armedPreset = nil
        lastApproach = nil
        receipts.removeAll()
        predictor.reset()
        lastSequenceByStream.removeAll()
    }

    mutating func recordDisplayCoverage(connected: Int, covered: Int, at time: Double) {
        connectedDisplays = connected
        coveredDisplays = covered
        coverageComplete = connected > 0 && covered >= connected
        if shieldActive && !coverageComplete {
            appendReceipt(ActionReceipt(
                sequence: 0,
                action: "Ghost Shield coverage check",
                source: .system,
                mode: shieldMode ?? .live,
                status: .failed,
                reason: "Incomplete display coverage (\(covered)/\(connected)) — do not rely as access control",
                timestamp: time
            ))
        }
    }

    @discardableResult
    mutating func ingest(_ event: ChristmasEvent, now: Double) -> RouterEffect {
        do {
            try event.validate()
        } catch {
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Validate event",
                source: event.source,
                mode: event.mode,
                status: .failed,
                reason: error.localizedDescription,
                timestamp: now
            ))
            return .none
        }

        let streamKey = "\(event.sessionID)::\(event.source.rawValue)"
        if let lastSeq = lastSequenceByStream[streamKey], event.sequence <= lastSeq {
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Sequence guard",
                source: event.source,
                mode: event.mode,
                status: .failed,
                reason: "Rejected duplicate or out-of-order sequence \(event.sequence) <= \(lastSeq)",
                timestamp: now
            ))
            return .none
        }
        lastSequenceByStream[streamKey] = event.sequence

        if now > event.expiresAt {
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Freshness guard",
                source: event.source,
                mode: event.mode,
                status: .failed,
                reason: "Rejected stale event (expired at \(String(format: "%.2f", event.expiresAt))s)",
                timestamp: now
            ))
            return .none
        }

        if let armed = armedPreset, now > armed.expiresAt {
            armedPreset = nil
            if state == .armed { state = .idle }
        }

        switch event.payload {
        case .manualStop:
            armedPreset = nil
            state = shieldActive ? .shielded : .stopped
            let msg = shieldActive ? "Automation stopped · veil kept active" : "Automation stopped"
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Emergency stop",
                source: event.source,
                mode: event.mode,
                status: .executed,
                reason: msg,
                timestamp: now
            ))
            return .stopAutomation(keepVeil: shieldActive)

        case .manualRestore:
            guard shieldActive else {
                appendReceipt(ActionReceipt(
                    sequence: event.sequence,
                    action: "Restore displays",
                    source: event.source,
                    mode: event.mode,
                    status: .unknown,
                    reason: "No active veil to restore",
                    timestamp: now
                ))
                return .none
            }
            shieldActive = false
            shieldMode = nil
            shieldLeadTime = nil
            state = .idle
            predictor.reset()
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Restore displays",
                source: event.source,
                mode: event.mode,
                status: .executed,
                reason: "Owner restored displays",
                timestamp: now
            ))
            return .restoreVeil

        case .manualShield:
            let reason = event.source == .roomCamera ? "Live camera privacy guard" : "Manual Ghost Shield"
            armedPreset = nil
            shieldActive = true
            shieldMode = event.mode
            shieldLeadTime = nil
            state = .shielded
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Ghost Shield",
                source: event.source,
                mode: event.mode,
                status: .requested,
                reason: reason,
                timestamp: now
            ))
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Ghost Shield",
                source: event.source,
                mode: event.mode,
                status: .executed,
                reason: "Veil dispatched · " + reason,
                timestamp: now
            ))
            return .activateVeil(mode: event.mode, reason: reason, leadTime: nil)

        case let .approach(x, y, trackID):
            guard state != .stopped else {
                appendReceipt(ActionReceipt(
                    sequence: event.sequence,
                    action: "Approach evaluation",
                    source: event.source,
                    mode: event.mode,
                    status: .failed,
                    reason: "Ignored while stopped",
                    timestamp: now
                ))
                return .none
            }
            let eval = predictor.update(trackID: trackID, time: event.captureTime, x: x, y: y)
            lastApproach = eval
            guard !shieldActive, eval.velocityShouldShield else { return .none }
            guard event.confidence >= 0.6 else {
                appendReceipt(ActionReceipt(
                    sequence: event.sequence,
                    action: "Ghost Shield",
                    source: event.source,
                    mode: event.mode,
                    status: .failed,
                    reason: "Approach confidence below policy floor (0.60)",
                    timestamp: now,
                    leadTimeSeconds: eval.timeToDesk
                ))
                return .none
            }
            armedPreset = nil
            shieldActive = true
            shieldMode = event.mode
            shieldLeadTime = eval.timeToDesk
            state = .shielded
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Ghost Shield",
                source: event.source,
                mode: event.mode,
                status: .requested,
                reason: "Constant-velocity entry predicted",
                timestamp: now,
                leadTimeSeconds: eval.timeToDesk
            ))
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Ghost Shield",
                source: event.source,
                mode: event.mode,
                status: .executed,
                reason: "Veil activated with \(String(format: "%.1f", eval.timeToDesk ?? 0))s predicted lead",
                timestamp: now,
                leadTimeSeconds: eval.timeToDesk
            ))
            return .activateVeil(mode: event.mode, reason: "Approach predicted", leadTime: eval.timeToDesk)

        case let .armRoom(preset, armExpiresAt):
            guard !shieldActive, state != .stopped else {
                appendReceipt(ActionReceipt(
                    sequence: event.sequence,
                    action: "Arm room signal",
                    source: event.source,
                    mode: event.mode,
                    status: .failed,
                    reason: shieldActive ? "Blocked while shielded" : "Blocked while stopped",
                    timestamp: now
                ))
                return .none
            }
            guard armExpiresAt > now else {
                appendReceipt(ActionReceipt(
                    sequence: event.sequence,
                    action: "Arm room signal",
                    source: event.source,
                    mode: event.mode,
                    status: .failed,
                    reason: "Arm expiry is already in the past",
                    timestamp: now
                ))
                return .none
            }
            armedPreset = (preset, armExpiresAt)
            state = .armed
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Arm room signal",
                source: event.source,
                mode: event.mode,
                status: .executed,
                reason: "Armed \(preset.rawValue) (\(preset.adapterStatus))",
                timestamp: now
            ))
            return .none

        case .disarmRoom:
            armedPreset = nil
            if !shieldActive && state == .armed { state = .idle }
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Disarm room signal",
                source: event.source,
                mode: event.mode,
                status: .executed,
                reason: "Room preset disarmed",
                timestamp: now
            ))
            return .none

        case let .crossRoomSignal(preset, holdSeconds, _):
            guard !shieldActive, state != .stopped else {
                appendReceipt(ActionReceipt(
                    sequence: event.sequence,
                    action: preset.rawValue,
                    source: event.source,
                    mode: event.mode,
                    status: .failed,
                    reason: shieldActive ? "Blocked while shielded" : "Blocked while stopped",
                    timestamp: now
                ))
                return .none
            }
            guard let armed = armedPreset, armed.preset == preset, now <= armed.expiresAt else {
                appendReceipt(ActionReceipt(
                    sequence: event.sequence,
                    action: preset.rawValue,
                    source: event.source,
                    mode: event.mode,
                    status: .failed,
                    reason: "Denied: preset not armed or arming expired",
                    timestamp: now
                ))
                return .none
            }
            guard holdSeconds >= 1.15, event.confidence >= 0.7 else {
                appendReceipt(ActionReceipt(
                    sequence: event.sequence,
                    action: preset.rawValue,
                    source: event.source,
                    mode: event.mode,
                    status: .failed,
                    reason: "Denied: signal did not meet hold/confidence policy",
                    timestamp: now
                ))
                return .none
            }
            // One-shot disarm prevents accidental repeats.
            armedPreset = nil
            if preset == .ghostShield {
                shieldActive = true
                shieldMode = event.mode
                shieldLeadTime = nil
                state = .shielded
            } else {
                state = .idle
            }
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: preset.rawValue,
                source: event.source,
                mode: event.mode,
                status: .requested,
                reason: "Deliberate cross-room hold (\(String(format: "%.1f", holdSeconds))s)",
                timestamp: now
            ))
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: preset.rawValue,
                source: event.source,
                mode: event.mode,
                status: .executed,
                reason: "\(preset.adapterStatus) executed · disarmed after trigger",
                timestamp: now
            ))
            if preset == .ghostShield {
                return .activateVeil(mode: event.mode, reason: "Cross-room Ghost Shield", leadTime: nil)
            }
            return .executeRoomPreset(preset: preset, mode: event.mode)

        case .officeBriefingRequest:
            guard !shieldActive, state != .stopped else {
                appendReceipt(ActionReceipt(
                    sequence: event.sequence,
                    action: "Walk-up briefing",
                    source: event.source,
                    mode: event.mode,
                    status: .failed,
                    reason: shieldActive ? "Suppressed while shielded" : "Blocked while stopped",
                    timestamp: now
                ))
                return .none
            }
            appendReceipt(ActionReceipt(
                sequence: event.sequence,
                action: "Walk-up briefing",
                source: event.source,
                mode: event.mode,
                status: .executed,
                reason: "Local 5-second briefing started",
                timestamp: now
            ))
            return .speakBriefing(mode: event.mode)
        }
    }

    mutating func resumeFromStopped() {
        if state == .stopped && !shieldActive {
            state = .idle
        }
    }

    private mutating func appendReceipt(_ receipt: ActionReceipt) {
        receipts.insert(receipt, at: 0)
        if receipts.count > 40 {
            receipts.removeLast(receipts.count - 40)
        }
    }
}

enum GhostShieldScenario: String, CaseIterable, Identifiable, Sendable {
    case walkA = "Walk A · Approach"
    case walkB = "Walk B · Walk past"
    case walkC = "Walk C · Stop short"

    var id: String { rawValue }

    var summary: String {
        switch self {
        case .walkA: "Moves (4, 0.5) → (0, 0.5) at 1 m/s · enters desk at 3.0s"
        case .walkB: "Moves (4, 1.2) → (0, 1.2) at 1 m/s · passes outside desk"
        case .walkC: "Follows A, then stops at (2, 0.5) · never enters desk"
        }
    }

    func events(sessionID: String = "gs01-synthetic") -> [ChristmasEvent] {
        var list: [ChristmasEvent] = []
        let y = self == .walkB ? 1.2 : 0.5
        for step in 0...40 {
            let t = Double(step) * 0.1
            let x = max(self == .walkC ? 2.0 : 0.0, 4.0 - t)
            list.append(ChristmasEvent(
                sessionID: sessionID,
                sequence: UInt64(step + 1),
                source: .syntheticReplay,
                mode: .synthetic,
                captureTime: t,
                receiptTime: t + 0.02,
                expiresAt: t + 0.5,
                confidence: 0.92,
                payload: .approach(x: x, y: y, trackID: 1)
            ))
        }
        return list
    }
}

struct GhostShieldReplaySummary: Sendable, Equatable {
    let scenario: GhostShieldScenario
    let velocityTriggerTime: Double?
    let velocityLeadSeconds: Double?
    let distanceBaselineTriggerTime: Double?
    let finalState: PolicyState
    let receiptCount: Int
    let receipts: [ActionReceipt]
}

extension ChristmasRouter {
    /// Pure deterministic replay with external actions disabled.
    static func replayDeterministic(_ scenario: GhostShieldScenario) -> GhostShieldReplaySummary {
        var router = ChristmasRouter()
        var velocityTrigger: Double?
        var velocityLead: Double?
        var distanceTrigger: Double?
        for event in scenario.events() {
            let effect = router.ingest(event, now: event.receiptTime)
            if distanceTrigger == nil, router.lastApproach?.distanceBaselineAlert == true {
                distanceTrigger = event.captureTime
            }
            if velocityTrigger == nil, case let .activateVeil(_, _, lead) = effect {
                velocityTrigger = event.captureTime
                velocityLead = lead
            }
        }
        return GhostShieldReplaySummary(
            scenario: scenario,
            velocityTriggerTime: velocityTrigger,
            velocityLeadSeconds: velocityLead,
            distanceBaselineTriggerTime: distanceTrigger,
            finalState: router.state,
            receiptCount: router.receipts.count,
            receipts: router.receipts
        )
    }
}
