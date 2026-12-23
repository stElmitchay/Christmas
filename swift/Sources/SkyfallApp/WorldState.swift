import Foundation

/// Short-lived, anonymous motion evidence on the Office floor map.
struct DeskMotion {
    enum Observation: Equatable {
        case approaching(seconds: Double, continuing: Bool)
        case reached, noLongerProjected

        var title: String {
            switch self {
            case let .approaching(seconds, continuing):
                let label = continuing ? "Continuing approach" : "Possible approach"
                return String(format: "%@ · %.1f s to desk", label, seconds)
            case .reached: return "Approach reached the desk zone"
            case .noLongerProjected: return "Earlier path no longer projects desk entry within 2 s"
            }
        }

        var explanation: String {
            switch self {
            case .approaching:
                "The desk is occupied. A tracked path intersects the desk zone at its current velocity. The camera may be tracking you."
            case .reached:
                "The same anonymous track crossed into the mapped desk zone after an approach warning."
            case .noLongerProjected:
                "The track is still visible, but its speed or direction changed. This does not establish intent."
            }
        }
    }

    private struct Path {
        var predictor = ApproachPredictor(deskMaxX: 1.2, deskMaxY: 1.2)
        var started: Double?
        var arrival: Double?
        var outcome: (event: Observation, time: Double)?

        mutating func observe(_ track: AnonymousTrackState, at time: Double) {
            let estimate = predictor.update(trackID: track.id, time: time, x: track.x, y: track.y)
            let atDesk = estimate.distanceToDesk < 1e-8
            if !atDesk, let eta = estimate.timeToDesk, eta > 0, estimate.velocityShouldShield {
                if started == nil { started = time }
                arrival = time + eta
                outcome = nil
                return
            }

            if let outcome, time - outcome.time >= 2 { self.outcome = nil }
            if started != nil {
                outcome = (atDesk ? .reached : .noLongerProjected, time)
            } else if outcome?.event == .noLongerProjected, atDesk {
                outcome = (.reached, time)
            }
            started = nil
            arrival = nil
        }
    }

    private var paths: [Int: Path] = [:]
    private var timestamp: Double?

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
        var current: [Int: Path] = [:]
        for track in metrics.activeTracks where track.lastSeen == time {
            guard (0...6).contains(track.x), (0...4).contains(track.y) else { continue }
            var path = paths[track.id] ?? Path()
            path.observe(track, at: time)
            current[track.id] = path
        }
        paths = current
    }

    func observation(at now: Double) -> Observation? {
        guard let timestamp, (0...0.4).contains(now - timestamp) else { return nil }
        // A current prediction takes priority over a recently resolved path.
        let approaching = paths.values.compactMap { path -> (arrival: Double, start: Double)? in
            guard let arrival = path.arrival, arrival > now, let start = path.started else { return nil }
            return (arrival, start)
        }.min { ($0.arrival, $0.start) < ($1.arrival, $1.start) }
        if let approaching {
            return .approaching(seconds: approaching.arrival - now, continuing: timestamp - approaching.start >= 0.5)
        }
        return paths.values.compactMap(\.outcome)
            .filter { now - $0.time < 2 }
            .max { ($0.time, $0.event == .reached ? 1 : 0) < ($1.time, $1.event == .reached ? 1 : 0) }?.event
    }
}

/// Advisory only. No action or permission is produced by this layer.
struct WorldState {
    enum Desk { case unknown, absent, occupied, multiple }
    enum Advice: Equatable {
        case shielded, stopped, replay, unavailable, multiple, away
        case motion(DeskMotion.Observation)
        case ambiguousPose, roomSignal, hand, observing

        var title: String {
            switch self {
            case .shielded: "Shield active"
            case .stopped: "Automation stopped"
            case .replay: "Replay · live advice paused"
            case .unavailable: "Waiting for desk camera"
            case .multiple: "Privacy check · multiple faces"
            case .away: "Operator out of view"
            case .motion(let observation): observation.title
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
    var approach: DeskMotion.Observation?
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
        if let approach, case .approaching = approach { return .motion(approach) }
        switch pose {
        case .rejectedAmbiguousGroup, .rejectedCropped: return .ambiguousPose
        case .holding, .triggered: if armed { return .roomSignal }
        default: break
        }
        if let approach { return .motion(approach) }
        return handActive ? .hand : .observing
    }
}
