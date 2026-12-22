import Foundation
import CoreGraphics

struct GesturePrediction: Sendable, Equatable {
    let label: GestureClass
    let confidence: Double
    let topScores: [(GestureClass, Double)]
    let inferenceMs: Double

    static func == (lhs: GesturePrediction, rhs: GesturePrediction) -> Bool {
        lhs.label == rhs.label && lhs.confidence == rhs.confidence
    }
}

/// Pure native Swift inference engine for the PyTorch `TCNClassifier` trained on Mitch's real 30x69 landmarks.
/// Matches PyTorch forward pass to <1e-4 precision with zero Python runtime dependency.
final class TCNGestureModel: Sendable {
    private struct RawBundle: Decodable {
        let architecture: String
        let window_len: Int
        let feat_dim: Int
        let classes: [String]
        let recommended_threshold: Double
        let norm_mean: [Double]
        let norm_std: [Double]
        let weights: [String: WeightTensor]
    }

    private enum WeightTensor: Decodable {
        case d1([Double])
        case d2([[Double]])
        case d3([[[Double]]])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let v = try? container.decode([[[Double]]].self) { self = .d3(v); return }
            if let v = try? container.decode([[Double]].self) { self = .d2(v); return }
            if let v = try? container.decode([Double].self) { self = .d1(v); return }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported tensor rank")
        }

        var flatFloats: [Float] {
            switch self {
            case .d1(let a): return a.map(Float.init)
            case .d2(let a): return a.flatMap { $0.map(Float.init) }
            case .d3(let a): return a.flatMap { $0.flatMap { $0.map(Float.init) } }
            }
        }
    }

    let architecture: String
    let windowLen: Int
    let featDim: Int
    let classes: [GestureClass]
    let recommendedThreshold: Double
    let sourcePath: String

    private let mean: [Float]
    private let std: [Float]
    private let channels: Int
    private let numClasses: Int

    // Flattened row-major weights: Conv1d [outC, inC, K], Linear [outC, inC]
    private let c1W: [Float], c1B: [Float]
    private let c2W: [Float], c2B: [Float]
    private let c3W: [Float], c3B: [Float]
    private let headW: [Float], headB: [Float]

    init(fileURL: URL) throws {
        let data = try Data(contentsOf: fileURL)
        let bundle = try JSONDecoder().decode(RawBundle.self, from: data)
        guard bundle.architecture == "TCNClassifier_v1",
              bundle.window_len == GestureFeatureExtractor.windowLength,
              bundle.feat_dim == GestureFeatureExtractor.featureWidth,
              bundle.norm_mean.count == bundle.feat_dim,
              bundle.norm_std.count == bundle.feat_dim else {
            throw NSError(domain: "TCNGestureModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "Incompatible TCN bundle format"])
        }
        let parsedClasses = bundle.classes.compactMap(GestureClass.init(rawValue:))
        guard parsedClasses.count == bundle.classes.count, !parsedClasses.isEmpty else {
            throw NSError(domain: "TCNGestureModel", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unknown gesture classes in model bundle"])
        }
        guard let c1W = bundle.weights["conv1.weight"]?.flatFloats,
              let c1B = bundle.weights["conv1.bias"]?.flatFloats,
              let c2W = bundle.weights["conv2.weight"]?.flatFloats,
              let c2B = bundle.weights["conv2.bias"]?.flatFloats,
              let c3W = bundle.weights["conv3.weight"]?.flatFloats,
              let c3B = bundle.weights["conv3.bias"]?.flatFloats,
              let headW = bundle.weights["head.weight"]?.flatFloats,
              let headB = bundle.weights["head.bias"]?.flatFloats else {
            throw NSError(domain: "TCNGestureModel", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing TCN weight tensors"])
        }
        let ch = c1B.count
        guard c1W.count == ch * bundle.feat_dim * 5,
              c2W.count == ch * ch * 5, c2B.count == ch,
              c3W.count == ch * ch * 3, c3B.count == ch,
              headW.count == parsedClasses.count * ch, headB.count == parsedClasses.count else {
            throw NSError(domain: "TCNGestureModel", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unexpected TCN tensor dimensions"])
        }

        self.architecture = bundle.architecture
        self.windowLen = bundle.window_len
        self.featDim = bundle.feat_dim
        self.classes = parsedClasses
        self.recommendedThreshold = max(0.68, min(0.92, bundle.recommended_threshold))
        self.sourcePath = fileURL.path
        self.mean = bundle.norm_mean.map(Float.init)
        self.std = bundle.norm_std.map { max(1e-3, Float($0)) }
        self.channels = ch
        self.numClasses = parsedClasses.count
        self.c1W = c1W; self.c1B = c1B
        self.c2W = c2W; self.c2B = c2B
        self.c3W = c3W; self.c3B = c3B
        self.headW = headW; self.headB = headB
    }

    /// Discovers the latest trained real-data TCN bundle (checking runs/ first, then Application Support/Christmas/models/).
    static func loadDefault() -> TCNGestureModel? {
        let fm = FileManager.default
        var candidates: [URL] = []

        // 1. Latest real-data training run inside studio/runs/
        let bundleDir = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let runsDir = bundleDir.appendingPathComponent("runs", isDirectory: true)
        if let dirs = try? fm.contentsOfDirectory(at: runsDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let realRuns = dirs
                .filter { $0.lastPathComponent.hasPrefix("gesture_staged_real_") }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            for run in realRuns {
                let modelFile = run.appendingPathComponent("tcn_gesture_model.json")
                if fm.fileExists(atPath: modelFile.path) {
                    candidates.append(modelFile)
                }
            }
        }

        // 2. Installed copy in ~/Library/Application Support/Christmas/models/
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let installed = support.appendingPathComponent("Christmas/models/tcn_gesture_model.json")
        if fm.fileExists(atPath: installed.path) {
            candidates.append(installed)
        }

        for url in candidates {
            if let loaded = try? TCNGestureModel(fileURL: url) {
                return loaded
            }
        }
        return nil
    }

    /// Runs exact forward pass on a raw 30x69 window (applies d(palm)/dt preprocessing + train-only z-score).
    func predict(rawWindow: [[Double]]) -> GesturePrediction {
        let t0 = ProcessInfo.processInfo.systemUptime
        let logits = forwardLogits(rawWindow: rawWindow)
        let probs = softmax(logits)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0

        var indexed = probs.enumerated().map { (classes[$0.offset], Double($0.element)) }
        indexed.sort { $0.1 > $1.1 }
        let best = indexed.first ?? (.idle, 0.0)
        return GesturePrediction(
            label: best.0,
            confidence: best.1,
            topScores: Array(indexed.prefix(3)),
            inferenceMs: elapsedMs
        )
    }

    func forwardLogits(rawWindow: [[Double]]) -> [Float] {
        let T = windowLen
        let F = featDim
        // Layout: channel-first [F, T] for fast 1D convolution
        var x = [Float](repeating: 0, count: F * T)
        for t in 0..<T {
            let row = rawWindow[t]
            for f in 0..<F {
                var val = Float(row[f])
                if f == 65 {
                    // Distance-invariant depth velocity d(palm)/dt
                    if t == 0 {
                        val = 0
                    } else {
                        let prev = Float(rawWindow[t - 1][65])
                        val = max(-3.0, min(3.0, (val - prev) * 30.0))
                    }
                }
                x[f * T + t] = (val - mean[f]) / std[f]
            }
        }

        let h1 = conv1d(input: x, inC: F, outC: channels, T: T, kernel: 5, padding: 2, dilation: 1, weight: c1W, bias: c1B, relu: true, residual: nil)
        let h2 = conv1d(input: h1, inC: channels, outC: channels, T: T, kernel: 5, padding: 4, dilation: 2, weight: c2W, bias: c2B, relu: true, residual: h1)
        let h3 = conv1d(input: h2, inC: channels, outC: channels, T: T, kernel: 3, padding: 4, dilation: 4, weight: c3W, bias: c3B, relu: true, residual: h2)

        // Global average pooling over time
        var pooled = [Float](repeating: 0, count: channels)
        let invT = 1.0 / Float(T)
        for c in 0..<channels {
            var sum: Float = 0
            let base = c * T
            for t in 0..<T { sum += h3[base + t] }
            pooled[c] = sum * invT
        }

        // Linear classification head
        var logits = [Float](repeating: 0, count: numClasses)
        for k in 0..<numClasses {
            var acc = headB[k]
            let rowBase = k * channels
            for c in 0..<channels {
                acc += headW[rowBase + c] * pooled[c]
            }
            logits[k] = acc
        }
        return logits
    }

    private func conv1d(
        input: [Float],
        inC: Int,
        outC: Int,
        T: Int,
        kernel: Int,
        padding: Int,
        dilation: Int,
        weight: [Float],
        bias: [Float],
        relu: Bool,
        residual: [Float]?
    ) -> [Float] {
        var out = [Float](repeating: 0, count: outC * T)
        let strideOutW = inC * kernel
        for oc in 0..<outC {
            let bVal = bias[oc]
            let outBase = oc * T
            let wOcBase = oc * strideOutW
            for t in 0..<T {
                var acc = bVal
                for ic in 0..<inC {
                    let inBase = ic * T
                    let wIcBase = wOcBase + ic * kernel
                    for k in 0..<kernel {
                        let idx = t + k * dilation - padding
                        if idx >= 0 && idx < T {
                            acc += weight[wIcBase + k] * input[inBase + idx]
                        }
                    }
                }
                if relu && acc < 0 { acc = 0 }
                if let residual {
                    acc += residual[outBase + t]
                }
                out[outBase + t] = acc
            }
        }
        return out
    }

    private func softmax(_ logits: [Float]) -> [Float] {
        guard let maxL = logits.max() else { return [] }
        var exps = [Float](repeating: 0, count: logits.count)
        var sum: Float = 0
        for i in 0..<logits.count {
            let e = expf(logits[i] - maxL)
            exps[i] = e
            sum += e
        }
        guard sum > 0 else { return exps }
        return exps.map { $0 / sum }
    }
}

/// Deterministic post-inference trigger gate (Task 05):
/// Enforces confidence threshold, consecutive-frame agreement, cooldown, and neutral rearming
/// so continuous 12-class predictions fire cleanly once per deliberate gesture.
struct LiveGestureTriggerGate: Sendable {
    var confidenceThreshold: Double
    var requiredConsecutive: Int
    var cooldownSeconds: Double
    var requiredNeutralFrames: Int

    private var streakClass: GestureClass?
    private var streakCount = 0
    private var cooldownUntil: Double = 0
    private var armed = true
    private var neutralCount = 0

    init(
        confidenceThreshold: Double = 0.72,
        requiredConsecutive: Int = 3,
        cooldownSeconds: Double = 1.1,
        requiredNeutralFrames: Int = 2
    ) {
        self.confidenceThreshold = confidenceThreshold
        self.requiredConsecutive = requiredConsecutive
        self.cooldownSeconds = cooldownSeconds
        self.requiredNeutralFrames = requiredNeutralFrames
    }

    mutating func reset() {
        streakClass = nil
        streakCount = 0
        armed = true
        neutralCount = 0
    }

    /// Feeds one live model prediction and returns a GestureClass ONLY when all stability gates pass.
    mutating func observe(_ prediction: GesturePrediction, at time: Double) -> GestureClass? {
        let isNeutral = (prediction.label == .idle) || (prediction.confidence < confidenceThreshold)
        if isNeutral {
            streakClass = nil
            streakCount = 0
            if !armed {
                neutralCount += 1
                if neutralCount >= requiredNeutralFrames {
                    armed = true
                    neutralCount = 0
                }
            }
            return nil
        }

        neutralCount = 0
        guard armed, time >= cooldownUntil else { return nil }

        if streakClass == prediction.label {
            streakCount += 1
        } else {
            streakClass = prediction.label
            streakCount = 1
        }

        guard streakCount >= requiredConsecutive else { return nil }
        let fired = prediction.label
        streakClass = nil
        streakCount = 0
        armed = false
        neutralCount = 0
        cooldownUntil = time + cooldownSeconds
        return fired
    }
}
