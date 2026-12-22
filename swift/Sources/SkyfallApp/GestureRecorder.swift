import Foundation
import CoreGraphics
import Vision

enum GestureClass: String, Codable, CaseIterable, Identifiable, Sendable {
    case idle = "idle"
    case pinchClick = "pinch_click"
    case twoFingerScroll = "two_finger_scroll"
    case desktopLeft = "desktop_left"
    case desktopRight = "desktop_right"
    case missionControl = "mission_control"
    case openPalmStop = "open_palm_stop"
    case thumbsUpConfirm = "thumbs_up_confirm"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .idle: "Idle (typing / rest)"
        case .pinchClick: "Pinch click"
        case .twoFingerScroll: "2-finger scroll"
        case .desktopLeft: "Desktop left"
        case .desktopRight: "Desktop right"
        case .missionControl: "Mission Control"
        case .openPalmStop: "Open palm stop"
        case .thumbsUpConfirm: "Thumbs up confirm"
        }
    }
}

enum DatasetSplit: String, Codable, CaseIterable, Identifiable, Sendable {
    case train = "train"
    case dev = "dev"
    case eval = "eval"
    var id: String { rawValue }
}

/// One anonymized 30x69 gesture landmark window saved to local Git-ignored JSONL.
/// Contains ZERO raw camera frames, ZERO video, and ZERO identifying metadata.
struct GestureWindowRecord: Codable, Sendable {
    let sessionID: String
    let split: DatasetSplit
    let label: GestureClass
    let sequence: Int
    let fpsNominal: Int
    let capturedAtEpochSec: Int
    let features: [[Double]] // 30 frames x 69 normalized features
}

/// Extracts canonical 30x69 trailing feature windows from live Apple Vision hand landmarks (Task 05):
/// - 21 joints x 3 (wrist-centered dx/palm, dy/palm, visibility 0/1) = 63 features
/// - 3 pre-centering motion features (wrist_vx, wrist_vy, palm_scale_norm)
/// - 3 posture/orientation features (pinch_ratio, middle_pinch_ratio, palm_angle_rad)
struct GestureFeatureExtractor: Sendable {
    static let windowLength = 30
    static let featureWidth = 69

    static let canonicalJoints: [HandFrame.Joint] = [
        .wrist,
        .thumbCMC, .thumbMP, .thumbIP, .thumbTip,
        .indexMCP, .indexPIP, .indexDIP, .indexTip,
        .middleMCP, .middlePIP, .middleDIP, .middleTip,
        .ringMCP, .ringPIP, .ringDIP, .ringTip,
        .littleMCP, .littlePIP, .littleDIP, .littleTip
    ]

    private var ring: [[Double]] = []
    private var prevWrist: CGPoint?
    private var prevTime: Double?

    mutating func reset() {
        ring.removeAll()
        prevWrist = nil
        prevTime = nil
    }

    var bufferedFrames: Int { ring.count }

    /// Extracts one 69-float frame vector and appends to the 30-frame trailing window.
    /// Returns the completed 30x69 matrix once at least 30 valid frames are buffered.
    mutating func push(
        points: [HandFrame.Joint: CGPoint],
        palmScalePx: CGFloat?,
        imageWidth: CGFloat,
        imageHeight: CGFloat,
        timestamp: Double
    ) -> [[Double]]? {
        let origin = points[.wrist] ?? points[.middleMCP] ?? points[.indexMCP]
        guard let origin, let palmPx = palmScalePx, palmPx > 10, imageWidth > 0, imageHeight > 0 else {
            return nil
        }

        let normScaleX = palmPx / imageWidth
        let normScaleY = palmPx / imageHeight
        guard normScaleX > 1e-4, normScaleY > 1e-4 else { return nil }

        var row = [Double]()
        row.reserveCapacity(Self.featureWidth)

        // 63 relative wrist-centered, scale-normalized coordinates + visibility mask
        for joint in Self.canonicalJoints {
            if let p = points[joint] {
                let dx = Double((p.x - origin.x) / normScaleX)
                let dy = Double((p.y - origin.y) / normScaleY)
                row.append(max(-6.0, min(6.0, dx)))
                row.append(max(-6.0, min(6.0, dy)))
                row.append(1.0)
            } else {
                row.append(0.0)
                row.append(0.0)
                row.append(0.0)
            }
        }

        // 3 pre-centering motion features
        var vx = 0.0
        var vy = 0.0
        if let prev = prevWrist, let pt = prevTime, timestamp > pt, timestamp - pt < 0.35 {
            let dt = timestamp - pt
            vx = max(-5.0, min(5.0, Double(origin.x - prev.x) / dt))
            vy = max(-5.0, min(5.0, Double(origin.y - prev.y) / dt))
        }
        prevWrist = origin
        prevTime = timestamp
        let palmNorm = Double(palmPx / max(1, imageHeight))
        row.append(vx)
        row.append(vy)
        row.append(palmNorm)

        // 3 posture/orientation features (pinch ratio, middle pinch ratio, palm orientation angle)
        func relDist(_ a: HandFrame.Joint, _ b: HandFrame.Joint) -> Double {
            guard let pa = points[a], let pb = points[b] else { return 1.5 }
            let d = hypot((pa.x - pb.x) * imageWidth, (pa.y - pb.y) * imageHeight)
            return max(0.0, min(3.0, Double(d / palmPx)))
        }
        let pinchRatio = relDist(.thumbTip, .indexTip)
        let middleRatio = relDist(.thumbTip, .middleTip)
        let palmAngle: Double
        if let mid = points[.middleMCP] {
            palmAngle = atan2(Double(mid.y - origin.y), Double(mid.x - origin.x))
        } else {
            palmAngle = 0.0
        }
        row.append(pinchRatio)
        row.append(middleRatio)
        row.append(palmAngle)

        assert(row.count == Self.featureWidth)
        ring.append(row)
        if ring.count > Self.windowLength {
            ring.removeFirst(ring.count - Self.windowLength)
        }
        return ring.count == Self.windowLength ? ring : nil
    }
}

/// Writes anonymized 30x69 gesture clips to local Git-ignored `studio/data/gestures/<session>.jsonl`.
@MainActor
final class GestureDatasetRecorder: ObservableObject {
    @Published var sessionID: String = "session-01"
    @Published var split: DatasetSplit = .train
    @Published var activeLabel: GestureClass = .pinchClick
    @Published private(set) var recording = false
    @Published private(set) var savedCounts: [GestureClass: Int] = [:]
    @Published private(set) var lastSavedPath: String?
    @Published private(set) var lastMessage: String = "Ready to record 30×69 landmark windows (no raw video saved)"

    private var extractor = GestureFeatureExtractor()
    private var targetClipEnd: Double = 0
    private var lastWriteTime: Double = 0
    private var clipSequence = 0

    static func storageDirectory() -> URL {
        // Store inside local Git-ignored studio/data/gestures (falls back to Application Support if launched elsewhere)
        let bundleURL = Bundle.main.bundleURL
        let candidate = bundleURL
            .deletingLastPathComponent() // build/
            .deletingLastPathComponent() // studio/
            .appendingPathComponent("data/gestures", isDirectory: true)
        if FileManager.default.fileExists(atPath: bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("config/app.env").path) {
            return candidate
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Christmas/data/gestures", isDirectory: true)
    }

    func startClip(durationSeconds: Double = 1.6) {
        let sanitized = sanitizedSessionID()
        guard !sanitized.isEmpty else {
            lastMessage = "Enter a valid session ID first"
            return
        }
        extractor.reset()
        recording = true
        let now = ProcessInfo.processInfo.systemUptime
        targetClipEnd = now + durationSeconds
        lastWriteTime = 0
        lastMessage = "Recording \(activeLabel.displayName) (\(split.rawValue))…"
    }

    func stop() {
        recording = false
    }

    func observe(_ frame: HandFrame) {
        guard recording else { return }
        if frame.timestamp >= targetClipEnd {
            recording = false
            lastMessage = "Clip finished for \(activeLabel.displayName)"
            return
        }
        guard let window = extractor.push(
            points: frame.points,
            palmScalePx: frame.operatorPalmPx ?? frame.palmScale,
            imageWidth: CGFloat(frame.image.width),
            imageHeight: CGFloat(frame.image.height),
            timestamp: frame.timestamp
        ) else { return }

        // Save one 30x69 window every 0.25s while recording
        guard frame.timestamp - lastWriteTime >= 0.25 else { return }
        lastWriteTime = frame.timestamp
        clipSequence += 1

        let cleanSession = sanitizedSessionID()
        let record = GestureWindowRecord(
            sessionID: cleanSession,
            split: split,
            label: activeLabel,
            sequence: clipSequence,
            fpsNominal: 30,
            capturedAtEpochSec: Int(Date().timeIntervalSince1970),
            features: window
        )
        do {
            let dir = Self.storageDirectory()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent("\(cleanSession).jsonl")
            let data = try JSONEncoder().encode(record)
            var line = data
            line.append(0x0A)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                try line.write(to: fileURL, options: .atomic)
            }
            savedCounts[activeLabel, default: 0] += 1
            lastSavedPath = fileURL.path
            lastMessage = "Saved \(savedCounts[activeLabel, default: 0]) windows for \(activeLabel.rawValue)"
        } catch {
            recording = false
            lastMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    private func sanitizedSessionID() -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return sessionID.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
    }
}
