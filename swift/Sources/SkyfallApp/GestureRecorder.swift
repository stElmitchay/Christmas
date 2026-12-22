import AppKit
import Foundation
import CoreGraphics
import Vision

enum GestureClass: String, Codable, CaseIterable, Identifiable, Sendable {
    case idle = "idle"
    case pinchClick = "pinch_click"
    case pinchDrag = "pinch_drag"
    case rightClick = "right_click"
    case twoFingerScroll = "two_finger_scroll"
    case desktopLeft = "desktop_left"
    case desktopRight = "desktop_right"
    case missionControl = "mission_control"
    case appExpose = "app_expose"
    case browserBack = "browser_back"
    case openPalmStop = "open_palm_stop"
    case thumbsUpConfirm = "thumbs_up_confirm"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .idle: "Idle (typing / rest / desk)"
        case .pinchClick: "Pinch click"
        case .pinchDrag: "Pinch & drag"
        case .rightClick: "Right click (thumb+mid)"
        case .twoFingerScroll: "2-finger scroll"
        case .desktopLeft: "Desktop left (3-f →)"
        case .desktopRight: "Desktop right (3-f ←)"
        case .missionControl: "Mission Control (3-f ↑)"
        case .appExpose: "App Exposé (3-f ↓)"
        case .browserBack: "Browser back flick"
        case .openPalmStop: "Open palm stop"
        case .thumbsUpConfirm: "Thumbs up confirm"
        }
    }

    var shortName: String {
        switch self {
        case .idle: "Idle"
        case .pinchClick: "Pinch"
        case .pinchDrag: "Drag"
        case .rightClick: "Right-clk"
        case .twoFingerScroll: "Scroll"
        case .desktopLeft: "Desk ←"
        case .desktopRight: "Desk →"
        case .missionControl: "Mission ↑"
        case .appExpose: "Exposé ↓"
        case .browserBack: "Back"
        case .openPalmStop: "Palm"
        case .thumbsUpConfirm: "Thumb 👍"
        }
    }

    var targetClipsPerTrain: Int {
        self == .idle ? 60 : 30
    }
}

enum DatasetSplit: String, Codable, CaseIterable, Identifiable, Sendable {
    case train = "train"
    case dev = "dev"
    case eval = "eval"
    var id: String { rawValue }
}

enum RecorderPhase: Sendable, Equatable {
    case idle
    case countdown(remaining: Double, rep: Int, total: Int)
    case capturing(remaining: Double, rep: Int, total: Int, isContinuousIdle: Bool)
    case rest(remaining: Double, rep: Int, total: Int)
}

/// One anonymized 30x69 gesture landmark window saved to local Git-ignored JSONL.
/// Contains ZERO raw camera frames, ZERO video, and ZERO identifying metadata.
struct GestureWindowRecord: Codable, Sendable {
    let sessionID: String
    let split: DatasetSplit
    let label: GestureClass
    let clipID: String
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

struct DatasetInventory: Sendable {
    var totalWindowsBySplit: [DatasetSplit: Int] = [:]
    var clipCountsByClass: [DatasetSplit: [GestureClass: Int]] = [:]
    var sessionCountBySplit: [DatasetSplit: Int] = [:]
}

/// Hands-free batch gesture recorder writing anonymized 30x69 clips to local Git-ignored JSONL.
@MainActor
final class GestureDatasetRecorder: ObservableObject {
    @Published var sessionID: String = "train-01"
    @Published var split: DatasetSplit = .train
    @Published var activeLabel: GestureClass = .pinchClick
    @Published var batchReps: Int = 10
    @Published var soundCues: Bool = true
    @Published private(set) var phase: RecorderPhase = .idle
    @Published private(set) var inventory = DatasetInventory()
    @Published private(set) var lastMessage: String = "Ready — choose session, split & class, then run a hands-free batch"
    @Published private(set) var lastClipID: String?
    @Published private(set) var lastClipFile: URL?
    @Published private(set) var currentClipValidFrames: Int = 0

    var recording: Bool { phase != .idle }

    private var extractor = GestureFeatureExtractor()
    private var batchTask: Task<Void, Never>?
    private var activeClipID: String = ""
    private var isCapturingNow = false
    private var isContinuousIdleMode = false
    private var lastWriteTime: Double = 0
    private var clipSequence = 0
    private var currentClipWindowsSaved = 0

    init() {
        reloadInventory()
    }

    static func storageDirectory() -> URL {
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

    func reloadInventory() {
        let dir = Self.storageDirectory()
        var inv = DatasetInventory()
        var clipsSeen: [DatasetSplit: [GestureClass: Set<String>]] = [:]
        var sessionsSeen: [DatasetSplit: Set<String>] = [:]

        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            let decoder = JSONDecoder()
            for file in files where file.pathExtension == "jsonl" {
                guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
                for line in content.split(separator: "\n") {
                    guard let data = line.data(using: .utf8),
                          let rec = try? decoder.decode(GestureWindowRecord.self, from: data) else { continue }
                    inv.totalWindowsBySplit[rec.split, default: 0] += 1
                    clipsSeen[rec.split, default: [:]][rec.label, default: []].insert(rec.clipID)
                    sessionsSeen[rec.split, default: []].insert(rec.sessionID)
                }
            }
        }
        for s in DatasetSplit.allCases {
            inv.sessionCountBySplit[s] = sessionsSeen[s]?.count ?? 0
            for c in GestureClass.allCases {
                inv.clipCountsByClass[s, default: [:]][c] = clipsSeen[s]?[c]?.count ?? 0
            }
        }
        inventory = inv
    }

    func startBatch(reps: Int? = nil) {
        let clean = sanitizedSessionID()
        guard !clean.isEmpty else {
            lastMessage = "Enter a valid session ID (e.g. train-01, dev-01, eval-01)"
            return
        }
        stop()
        let total = max(1, reps ?? batchReps)
        isContinuousIdleMode = false
        batchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var completedClips = 0
            var discardedClips = 0
            for rep in 1...total {
                if Task.isCancelled { break }
                // 1.2s Get Ready countdown
                let prepDuration = rep == 1 ? 1.8 : 1.1
                let prepSteps = Int(prepDuration * 10)
                for step in stride(from: prepSteps, through: 1, by: -1) {
                    if Task.isCancelled { break }
                    self.phase = .countdown(remaining: Double(step) * 0.1, rep: rep, total: total)
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if Task.isCancelled { break }

                // Start capture window (1.6s)
                if self.soundCues { NSSound.beep() }
                self.beginClipCapture(label: self.activeLabel, continuousIdle: false)
                for step in stride(from: 16, through: 1, by: -1) {
                    if Task.isCancelled { break }
                    self.phase = .capturing(remaining: Double(step) * 0.1, rep: rep, total: total, isContinuousIdle: false)
                    try? await Task.sleep(for: .milliseconds(100))
                }
                self.isCapturingNow = false
                if self.currentClipWindowsSaved > 0 {
                    completedClips += 1
                    self.lastMessage = "Saved rep \(rep)/\(total) (\(self.currentClipWindowsSaved) windows)"
                } else {
                    discardedClips += 1
                    self.lastMessage = "Rep \(rep)/\(total) discarded (<30 valid hand frames — keep hand in desk zone)"
                }
                self.reloadInventory()

                // Brief relax between reps
                if rep < total && !Task.isCancelled {
                    for step in stride(from: 9, through: 1, by: -1) {
                        if Task.isCancelled { break }
                        self.phase = .rest(remaining: Double(step) * 0.1, rep: rep, total: total)
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
            }
            self.isCapturingNow = false
            self.phase = .idle
            if !Task.isCancelled {
                self.lastMessage = "Batch done: \(completedClips) clips saved, \(discardedClips) discarded for \(self.activeLabel.shortName)"
            }
        }
    }

    /// Hands-free 30-second continuous hard-negative idle recording (type, drink, scratch, talk naturally).
    func startContinuousIdle(durationSeconds: Int = 30) {
        let clean = sanitizedSessionID()
        guard !clean.isEmpty else {
            lastMessage = "Enter a valid session ID first"
            return
        }
        stop()
        activeLabel = .idle
        isContinuousIdleMode = true
        batchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for step in stride(from: 20, through: 1, by: -1) {
                if Task.isCancelled { break }
                self.phase = .countdown(remaining: Double(step) * 0.1, rep: 1, total: 1)
                try? await Task.sleep(for: .milliseconds(100))
            }
            if Task.isCancelled { return }
            if self.soundCues { NSSound.beep() }
            self.beginClipCapture(label: .idle, continuousIdle: true)
            let steps = durationSeconds * 10
            for step in stride(from: steps, through: 1, by: -1) {
                if Task.isCancelled { break }
                self.phase = .capturing(remaining: Double(step) * 0.1, rep: 1, total: 1, isContinuousIdle: true)
                try? await Task.sleep(for: .milliseconds(100))
            }
            self.isCapturingNow = false
            self.phase = .idle
            self.reloadInventory()
            if !Task.isCancelled {
                self.lastMessage = "Saved \(self.currentClipWindowsSaved) continuous idle windows (hard negatives)"
            }
        }
    }

    func stop() {
        batchTask?.cancel()
        batchTask = nil
        isCapturingNow = false
        phase = .idle
    }

    func undoLastClip() {
        guard !recording, let clipID = lastClipID, let fileURL = lastClipFile else {
            lastMessage = "Nothing to undo"
            return
        }
        do {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let decoder = JSONDecoder()
            var kept: [String] = []
            var removed = 0
            for line in content.split(separator: "\n") {
                if let data = line.data(using: .utf8),
                   let rec = try? decoder.decode(GestureWindowRecord.self, from: data),
                   rec.clipID == clipID {
                    removed += 1
                    continue
                }
                kept.append(String(line))
            }
            let updated = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
            try updated.write(to: fileURL, atomically: true, encoding: .utf8)
            lastClipID = nil
            reloadInventory()
            lastMessage = "Undid last clip (\(removed) windows removed)"
        } catch {
            lastMessage = "Undo failed: \(error.localizedDescription)"
        }
    }

    private func beginClipCapture(label: GestureClass, continuousIdle: Bool) {
        extractor.reset()
        activeClipID = "\(label.rawValue)-\(UUID().uuidString.prefix(8))"
        currentClipValidFrames = 0
        currentClipWindowsSaved = 0
        lastWriteTime = 0
        isContinuousIdleMode = continuousIdle
        isCapturingNow = true
    }

    func observe(_ frame: HandFrame) {
        guard isCapturingNow else { return }
        guard let window = extractor.push(
            points: frame.points,
            palmScalePx: frame.operatorPalmPx ?? frame.palmScale,
            imageWidth: CGFloat(frame.image.width),
            imageHeight: CGFloat(frame.image.height),
            timestamp: frame.timestamp
        ) else {
            currentClipValidFrames = extractor.bufferedFrames
            return
        }
        currentClipValidFrames = extractor.bufferedFrames

        // Stride: every 0.20s for command clips (3-4 clean overlapping windows/clip), every 0.30s for 30s idle
        let strideSec = isContinuousIdleMode ? 0.30 : 0.20
        guard frame.timestamp - lastWriteTime >= strideSec else { return }
        lastWriteTime = frame.timestamp
        clipSequence += 1

        let cleanSession = sanitizedSessionID()
        // For continuous idle, split into distinct 2-second clip IDs so counts reflect clips cleanly
        let clipTag = isContinuousIdleMode ? "\(activeClipID)-b\(currentClipWindowsSaved / 6)" : activeClipID
        let record = GestureWindowRecord(
            sessionID: cleanSession,
            split: split,
            label: activeLabel,
            clipID: clipTag,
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
            currentClipWindowsSaved += 1
            lastClipID = clipTag
            lastClipFile = fileURL
        } catch {
            stop()
            lastMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    private func sanitizedSessionID() -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return sessionID.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
    }
}
