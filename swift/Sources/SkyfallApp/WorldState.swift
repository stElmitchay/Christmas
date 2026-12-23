import Foundation

/// Short-lived, anonymous motion evidence on the Office floor map.
struct DeskMotion {
    private var paths: [Int: ApproachPredictor] = [:]
    private var timestamp: Double?
    private var arrival: Double?

    mutating func observe(_ metrics: OfficeMetrics, at time: Double) {
        guard metrics.mode == .live, metrics.coverageKnown, time.isFinite else {
            self = DeskMotion()
            return
        }
        if let timestamp {
            guard time > timestamp else { return }
            if time - timestamp > 0.4 { paths.removeAll() }
        }
        timestamp = time
        arrival = nil
        var current: [Int: ApproachPredictor] = [:]
        for track in metrics.activeTracks where track.lastSeen == time {
            guard (0...6).contains(track.x), (0...4).contains(track.y) else { continue }
            var path = paths[track.id] ?? ApproachPredictor(deskMaxX: 1.2, deskMaxY: 1.2)
            let estimate = path.update(trackID: track.id, time: time, x: track.x, y: track.y)
            current[track.id] = path
            if let eta = estimate.timeToDesk, eta > 0, estimate.velocityShouldShield {
                arrival = min(arrival ?? .infinity, time + eta)
            }
        }
        paths = current
    }

    func secondsToDesk(at now: Double) -> Double? {
        guard let timestamp, (0...0.4).contains(now - timestamp),
              let arrival, arrival > now else { return nil }
        return arrival - now
    }
}

/// Advisory only. No action or permission is produced by this layer.
struct WorldState {
    enum Desk { case unknown, absent, occupied, multiple }
    enum Advice: Equatable {
        case shielded, stopped, replay, unavailable, multiple, away
        case approaching(Double)
        case ambiguousPose, roomSignal, hand, observing

        var title: String {
            switch self {
            case .shielded: "Shield active"
            case .stopped: "Automation stopped"
            case .replay: "Replay · live advice paused"
            case .unavailable: "Waiting for desk camera"
            case .multiple: "Privacy check · multiple faces"
            case .away: "Operator out of view"
            case .approaching(let seconds): String(format: "Desk occupied · possible approach in %.1f s", seconds)
            case .ambiguousPose: "Room signal ambiguous"
            case .roomSignal: "Room signal · armed"
            case .hand: "Hand control active"
            case .observing: "Operator in view"
            }
        }
    }

    var shielded = false
    var stopped = false
    var replay = false
    var desk: Desk = .unknown
    var approach: Double?
    var pose: CrossRoomAssessment = .idle
    var armed = false
    var handActive = false

    var advice: Advice {
        if shielded { return .shielded }
        if stopped { return .stopped }
        if replay { return .replay }
        switch desk {
        case .unknown: return .unavailable
        case .multiple: return .multiple
        case .absent: return .away
        case .occupied: break
        }
        if let approach { return .approaching(approach) }
        switch pose {
        case .rejectedAmbiguousGroup, .rejectedCropped: return .ambiguousPose
        case .holding, .triggered: if armed { return .roomSignal }
        default: break
        }
        return handActive ? .hand : .observing
    }
}
