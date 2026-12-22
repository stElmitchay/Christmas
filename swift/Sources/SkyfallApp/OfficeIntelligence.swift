import Foundation
import AVFoundation

enum FloorZone: String, Sendable, Equatable {
    case outside = "Outside"
    case corridor = "Corridor"
    case desk = "Desk"
    case meetingRoom = "Meeting room"
    case openFloor = "Open floor"
}

struct RoomTrackPoint: Sendable, Equatable {
    let time: Double
    let trackID: Int
    let x: Double // 0...6 m (doorway threshold at x = 5.0 m)
    let y: Double // 0...4 m
    let occluded: Bool
}

struct AnonymousTrackState: Identifiable, Sendable, Equatable {
    let id: Int
    var x: Double
    var y: Double
    var lastSeen: Double
    var zone: FloorZone
    var trail: [CGPoint]
}

struct OfficeMetrics: Sendable, Equatable {
    var entries: Int = 0
    var exits: Int = 0
    var visitCrossings: Int = 0
    var doorwayPausesIgnored: Int = 0
    var currentOccupancy: Int = 0
    var meetingRoomOccupied: Bool? = false // nil when coverage unknown
    var coverageKnown: Bool = true
    var activeTracks: [AnonymousTrackState] = []
    var mode: EvidenceMode = .synthetic
}

/// Anonymous bottom-center room tracker & doorway crossing counter.
/// Distinguishes visit crossings from unique people, ignores threshold pauses,
/// resets stale tracks after long gaps, and exposes unknown coverage during occlusion.
struct OfficeTracker: Sendable {
    private enum DoorSide: Sendable { case outside, inside }

    private struct InternalTrack: Sendable {
        var x: Double
        var y: Double
        var lastSeen: Double
        var stableSide: DoorSide?
        var pendingSide: DoorSide?
        var pendingSince: Double
        var enteredOnce: Bool
        var trail: [CGPoint]
    }

    let doorwayX: Double
    let hysteresis: Double
    let stableDuration: Double
    let staleGapSeconds: Double
    let baselineOccupancy: Int

    private var tracks: [Int: InternalTrack] = [:]
    private(set) var metrics: OfficeMetrics

    init(
        doorwayX: Double = 5.0,
        hysteresis: Double = 0.2,
        stableDuration: Double = 0.35,
        staleGapSeconds: Double = 4.0,
        baselineOccupancy: Int = 1,
        mode: EvidenceMode = .synthetic
    ) {
        self.doorwayX = doorwayX
        self.hysteresis = hysteresis
        self.stableDuration = stableDuration
        self.staleGapSeconds = staleGapSeconds
        self.baselineOccupancy = baselineOccupancy
        self.metrics = OfficeMetrics(
            currentOccupancy: baselineOccupancy,
            meetingRoomOccupied: false,
            coverageKnown: true,
            mode: mode
        )
    }

    mutating func reset() {
        tracks.removeAll()
        metrics = OfficeMetrics(
            currentOccupancy: baselineOccupancy,
            meetingRoomOccupied: false,
            coverageKnown: true,
            mode: metrics.mode
        )
    }

    static func classifyZone(x: Double, y: Double, doorwayX: Double = 5.0) -> FloorZone {
        if x > doorwayX { return .outside }
        if (0.0...1.2).contains(x) && (0.0...1.2).contains(y) { return .desk }
        if (0.5...2.8).contains(x) && (2.4...3.8).contains(y) { return .meetingRoom }
        if x >= 3.5 { return .corridor }
        return .openFloor
    }

    mutating func ingest(_ sample: RoomTrackPoint) {
        if sample.occluded {
            metrics.coverageKnown = false
            metrics.meetingRoomOccupied = nil
            return
        }
        metrics.coverageKnown = true

        // Expire stale tracks so a returning visitor starts fresh.
        let expiredIDs = tracks.compactMap { id, track in
            (sample.time - track.lastSeen > staleGapSeconds) ? id : nil
        }
        for id in expiredIDs { tracks.removeValue(forKey: id) }

        let measuredSide: DoorSide?
        if sample.x > doorwayX + hysteresis {
            measuredSide = .outside
        } else if sample.x < doorwayX - hysteresis {
            measuredSide = .inside
        } else {
            measuredSide = nil // inside hysteresis band (pause/jitter zone)
        }

        if var track = tracks[sample.trackID] {
            if metrics.mode == .live && sample.time - track.lastSeen > 0.4 {
                track.pendingSide = nil
            }
            track.x = sample.x
            track.y = sample.y
            track.lastSeen = sample.time
            track.trail.append(CGPoint(x: sample.x, y: sample.y))
            if track.trail.count > 40 { track.trail.removeFirst(track.trail.count - 40) }

            if let measuredSide {
                if measuredSide == track.stableSide {
                    if track.stableSide != nil && track.pendingSide != nil {
                        metrics.doorwayPausesIgnored += 1
                    }
                    track.pendingSide = nil
                } else {
                    if track.pendingSide != measuredSide {
                        track.pendingSide = measuredSide
                        track.pendingSince = sample.time
                    } else if sample.time - track.pendingSince >= stableDuration {
                        // Confirmed side crossing
                        if track.stableSide == .outside && measuredSide == .inside {
                            metrics.entries += 1
                            metrics.visitCrossings += 1
                            metrics.currentOccupancy += 1
                            track.enteredOnce = true
                        } else if track.stableSide == .inside && measuredSide == .outside {
                            metrics.exits += 1
                            metrics.currentOccupancy = max(0, metrics.currentOccupancy - 1)
                        }
                        track.stableSide = measuredSide
                        track.pendingSide = nil
                    }
                }
            }
            if measuredSide == nil, metrics.mode == .live { track.pendingSide = nil }
            tracks[sample.trackID] = track
        } else {
            let initialSide: DoorSide = sample.x >= doorwayX ? .outside : .inside
            tracks[sample.trackID] = InternalTrack(
                x: sample.x,
                y: sample.y,
                lastSeen: sample.time,
                stableSide: metrics.mode == .live ? nil : initialSide,
                pendingSide: nil,
                pendingSince: sample.time,
                enteredOnce: initialSide == .inside,
                trail: [CGPoint(x: sample.x, y: sample.y)]
            )
        }

        refreshDerivedMetrics()
    }

    mutating func endLiveFrame(at time: Double, covered: Bool) {
        guard metrics.mode == .live else { return }
        tracks = tracks.filter { time - $0.value.lastSeen <= staleGapSeconds }
        for id in Array(tracks.keys) where tracks[id]?.lastSeen != time {
            tracks[id]?.pendingSide = nil
        }
        metrics.coverageKnown = covered
        refreshDerivedMetrics()
    }

    private mutating func refreshDerivedMetrics() {
        let active = tracks.keys.sorted().compactMap { id -> AnonymousTrackState? in
            guard let t = tracks[id] else { return nil }
            return AnonymousTrackState(
                id: id,
                x: t.x,
                y: t.y,
                lastSeen: t.lastSeen,
                zone: Self.classifyZone(x: t.x, y: t.y, doorwayX: doorwayX),
                trail: t.trail
            )
        }
        metrics.activeTracks = active
        if metrics.coverageKnown {
            metrics.meetingRoomOccupied = active.contains { $0.zone == .meetingRoom }
        } else {
            metrics.meetingRoomOccupied = nil
        }
    }
}

struct ForecastEvaluation: Sendable, Equatable {
    let bins: [Int]
    let binLabels: [String]
    let rollingMedian: Double
    let rollingMAD: Double
    let unusualTrafficNow: Bool
    let persistenceMAE: Double
    let laggedRegressionMAE: Double
    let evalSampleCount: Int
    let nextPersistence: Double
    let nextLaggedRegression: Double
    let winner: String
    let mode: EvidenceMode
}

/// Chronological 15-minute arrival forecaster comparing persistence vs lagged regression,
/// plus rolling median + MAD unusual-traffic detection. Zero future leakage.
enum OfficeForecaster {
    /// Seeded 24-bin synthetic 15-minute arrival history (6 hours of staged synthetic traffic).
    static let syntheticArrivalBins: [Int] = [
        1, 2, 3, 4, 6, 5, 4, 3,
        2, 2, 3, 5, 7, 8, 6, 5,
        3, 2, 2, 3, 4, 6, 7, 14
    ]

    static let syntheticBinLabels: [String] = [
        "08:00", "08:15", "08:30", "08:45", "09:00", "09:15", "09:30", "09:45",
        "10:00", "10:15", "10:30", "10:45", "11:00", "11:15", "11:30", "11:45",
        "12:00", "12:15", "12:30", "12:45", "13:00", "13:15", "13:30", "13:45"
    ]

    static func evaluate(
        bins: [Int] = syntheticArrivalBins,
        labels: [String] = syntheticBinLabels,
        mode: EvidenceMode = .synthetic
    ) -> ForecastEvaluation {
        let values = bins.map(Double.init)
        guard values.count >= 8 else {
            return ForecastEvaluation(
                bins: bins, binLabels: labels, rollingMedian: 0, rollingMAD: 0,
                unusualTrafficNow: false, persistenceMAE: 0, laggedRegressionMAE: 0,
                evalSampleCount: 0, nextPersistence: values.last ?? 0,
                nextLaggedRegression: values.last ?? 0, winner: "Insufficient data", mode: mode
            )
        }

        // Rolling median and MAD over prior window (excluding current point to avoid self-masking)
        let priorWindow = Array(values.dropLast().suffix(12))
        let med = median(priorWindow)
        let absDevs = priorWindow.map { abs($0 - med) }
        let mad = median(absDevs)
        let latest = values.last ?? 0
        let threshold = max(2.0, 2.5 * 1.4826 * mad)
        let unusual = abs(latest - med) > threshold

        // Strict chronological walk-forward split: first 50% warm-up, remaining 50% evaluated strictly causally.
        let startEval = max(4, values.count / 2)
        var persistErrors: [Double] = []
        var laggedErrors: [Double] = []

        for t in startEval..<values.count {
            let actual = values[t]
            let pPred = values[t - 1]
            persistErrors.append(abs(actual - pPred))

            let (w0, w1, w2) = fitLag2OLS(series: Array(values[0..<t]))
            let lPred = max(0, w0 + w1 * values[t - 1] + w2 * values[t - 2])
            laggedErrors.append(abs(actual - lPred))
        }

        let pMAE = persistErrors.reduce(0, +) / Double(max(1, persistErrors.count))
        let lMAE = laggedErrors.reduce(0, +) / Double(max(1, laggedErrors.count))

        let (fw0, fw1, fw2) = fitLag2OLS(series: values)
        let nextPersist = values[values.count - 1]
        let nextLagged = max(0, fw0 + fw1 * values[values.count - 1] + fw2 * values[values.count - 2])
        let winner = lMAE + 0.05 < pMAE ? "Lagged regression" : "Persistence"

        return ForecastEvaluation(
            bins: bins,
            binLabels: labels,
            rollingMedian: med,
            rollingMAD: mad,
            unusualTrafficNow: unusual,
            persistenceMAE: pMAE,
            laggedRegressionMAE: lMAE,
            evalSampleCount: persistErrors.count,
            nextPersistence: nextPersist,
            nextLaggedRegression: nextLagged,
            winner: winner,
            mode: mode
        )
    }

    private static func median(_ xs: [Double]) -> Double {
        guard !xs.isEmpty else { return 0 }
        let sorted = xs.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2.0 : sorted[mid]
    }

    /// Tiny Ridge-regularized 2-lag OLS: y[t] ~ w0 + w1*y[t-1] + w2*y[t-2]
    /// Solved with 3x3 Gaussian elimination (zero external dependencies).
    private static func fitLag2OLS(series: [Double]) -> (Double, Double, Double) {
        guard series.count >= 4 else { return (0, 1, 0) }
        var a = Array(repeating: Array(repeating: 0.0, count: 3), count: 3)
        var b = Array(repeating: 0.0, count: 3)
        for t in 2..<series.count {
            let x = [1.0, series[t - 1], series[t - 2]]
            let y = series[t]
            for i in 0..<3 {
                b[i] += x[i] * y
                for j in 0..<3 { a[i][j] += x[i] * x[j] }
            }
        }
        // Small ridge penalty for numerical stability on tiny windows
        a[0][0] += 1e-3
        a[1][1] += 0.25
        a[2][2] += 0.25

        // Gaussian elimination with partial pivoting
        for col in 0..<3 {
            var pivot = col
            for row in (col + 1)..<3 where abs(a[row][col]) > abs(a[pivot][col]) {
                pivot = row
            }
            if pivot != col {
                a.swapAt(col, pivot)
                b.swapAt(col, pivot)
            }
            guard abs(a[col][col]) > 1e-9 else { return (0, 1, 0) }
            let div = a[col][col]
            for j in col..<3 { a[col][j] /= div }
            b[col] /= div
            for row in 0..<3 where row != col {
                let factor = a[row][col]
                for j in col..<3 { a[row][j] -= factor * a[col][j] }
                b[row] -= factor * b[col]
            }
        }
        return (b[0], b[1], b[2])
    }
}

enum OfficeReplayScenario {
    /// Deterministic synthetic room session covering:
    /// - Track 1 enters, visits meeting room, exits, and re-enters after gap (2 visits)
    /// - Track 2 pauses at doorway threshold (ignored) then completes entry
    /// - Brief occlusion interval where coverage becomes unknown, then recovers
    static func syntheticSession() -> [RoomTrackPoint] {
        var points: [RoomTrackPoint] = []
        // Track 1: enters doorway (x: 5.5 -> 4.4), walks to meeting room (1.6, 3.1)
        let t1In: [(Double, Double, Double)] = [
            (0.0, 5.5, 2.0), (0.3, 5.1, 2.0), (0.6, 4.6, 2.0), (1.0, 4.3, 2.1),
            (1.5, 3.4, 2.4), (2.0, 2.4, 2.8), (2.5, 1.6, 3.1), (3.0, 1.6, 3.1)
        ]
        for (t, x, y) in t1In {
            points.append(RoomTrackPoint(time: t, trackID: 1, x: x, y: y, occluded: false))
        }
        // Track 2: approaches doorway, steps into hysteresis & retreats once (pause ignored), then enters
        let t2: [(Double, Double, Double)] = [
            (3.2, 5.5, 1.6), (3.5, 4.7, 1.6), (3.65, 5.3, 1.6), // brief dip & retreat -> pause ignored
            (4.0, 4.6, 1.6), (4.45, 4.3, 1.6), (4.9, 3.3, 1.5), (5.4, 2.6, 1.4)
        ]
        for (t, x, y) in t2 {
            points.append(RoomTrackPoint(time: t, trackID: 2, x: x, y: y, occluded: false))
        }
        // Track 1 leaves meeting room and exits doorway
        let t1Out: [(Double, Double, Double)] = [
            (5.8, 3.6, 2.5), (6.2, 4.6, 2.1), (6.6, 5.3, 2.0), (7.0, 5.6, 2.0)
        ]
        for (t, x, y) in t1Out {
            points.append(RoomTrackPoint(time: t, trackID: 1, x: x, y: y, occluded: false))
        }
        // Occlusion window (sensor blocked -> meeting room availability must report Unknown)
        points.append(RoomTrackPoint(time: 7.4, trackID: 0, x: 0, y: 0, occluded: true))
        points.append(RoomTrackPoint(time: 7.9, trackID: 0, x: 0, y: 0, occluded: true))

        // Recovery + Track 1 re-enters after >4s gap (counts as new visit without conflating unique count)
        let t1Reenter: [(Double, Double, Double)] = [
            (11.6, 5.5, 2.0), (12.0, 4.6, 2.0), (12.45, 4.2, 2.0), (12.9, 2.2, 3.0)
        ]
        for (t, x, y) in t1Reenter {
            points.append(RoomTrackPoint(time: t, trackID: 1, x: x, y: y, occluded: false))
        }
        return points.sorted { $0.time < $1.time }
    }
}

enum OfficeBriefing {
    static func summaryText(metrics: OfficeMetrics, forecast: ForecastEvaluation) -> String {
        if metrics.mode == .live {
            return "Office session. \(metrics.entries) entries, \(metrics.exits) exits. Estimated occupancy \(metrics.currentOccupancy)."
        }
        let prefix = "Synthetic office briefing."
        let meeting: String
        if !metrics.coverageKnown || metrics.meetingRoomOccupied == nil {
            meeting = "Meeting room availability is unknown because view is obscured."
        } else if metrics.meetingRoomOccupied == true {
            meeting = "The meeting room is occupied."
        } else {
            meeting = "The meeting room looks available."
        }
        let nextExpected = Int(round(forecast.winner == "Lagged regression" ? forecast.nextLaggedRegression : forecast.nextPersistence))
        let anomaly = forecast.unusualTrafficNow ? "Traffic is above the rolling baseline." : "Traffic is within normal range."
        return "\(prefix) \(metrics.entries) entries and \(metrics.exits) exits recorded; estimated occupancy is \(metrics.currentOccupancy). \(meeting) Next 15-minute forecast is about \(nextExpected) arrivals. \(anomaly)"
    }
}

@MainActor
final class LocalBriefingSpeaker {
    private let synthesizer = AVSpeechSynthesizer()

    func speak(_ text: String) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.52
        synthesizer.speak(utterance)
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}
