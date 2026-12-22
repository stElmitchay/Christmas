import AppKit
@preconcurrency import AVFoundation
import Vision
import CoreImage

struct HandFrame: Sendable {
    typealias Joint = VNHumanHandPoseObservation.JointName
    let image: CGImage
    let points: [Joint: CGPoint]
    let timestamp: Double
    /// Apparent palm length in camera pixels for the accepted foreground operator hand.
    let operatorPalmPx: CGFloat?
    /// Number of hands inside the desk-proximity gate.
    let foregroundHandCount: Int
    /// Number of distant/background hands rejected by the proximity gate.
    let ignoredBystanderCount: Int
    /// True when a foreground seated face or foreground desk hand is visible (no biometrics/identity).
    let operatorPresent: Bool
    /// Number of faces visible in frame (0 = away, 1 = seated alone, 2+ = second person in view).
    let faceCount: Int
    /// In-memory cropped foreground face (never saved to disk) for RAM-only owner enrollment.
    let faceCrop: CGImage?
    /// Owner face verification result (nil if not enrolled or no foreground face).
    let ownerMatch: OwnerMatchResult?
    /// Live body pose sample for Scene 4 cross-room control when body-pose mode is enabled.
    let bodyPose: BodyPoseSample?

    init(
        image: CGImage,
        points: [Joint: CGPoint],
        timestamp: Double,
        operatorPalmPx: CGFloat? = nil,
        foregroundHandCount: Int = 0,
        ignoredBystanderCount: Int = 0,
        operatorPresent: Bool = true,
        faceCount: Int = 1,
        faceCrop: CGImage? = nil,
        ownerMatch: OwnerMatchResult? = nil,
        bodyPose: BodyPoseSample? = nil
    ) {
        self.image = image
        self.points = points
        self.timestamp = timestamp
        self.operatorPalmPx = operatorPalmPx
        self.foregroundHandCount = foregroundHandCount
        self.ignoredBystanderCount = ignoredBystanderCount
        self.operatorPresent = operatorPresent
        self.faceCount = faceCount
        self.faceCrop = faceCrop
        self.ownerMatch = ownerMatch
        self.bodyPose = bodyPose
    }

    var tip: CGPoint? { points[.indexTip] }

    /// Stabilized cursor anchor: blends index/middle knuckles with fingertip so
    /// Vision fingertip noise and pinch closure do not shake the macOS cursor.
    var stableCursorPoint: CGPoint? {
        if let iMCP = points[.indexMCP], let mMCP = points[.middleMCP], let tip = points[.indexTip] {
            return CGPoint(
                x: iMCP.x * 0.48 + mMCP.x * 0.32 + tip.x * 0.20,
                y: iMCP.y * 0.48 + mMCP.y * 0.32 + tip.y * 0.20
            )
        }
        if let iMCP = points[.indexMCP], let tip = points[.indexTip] {
            return CGPoint(x: iMCP.x * 0.70 + tip.x * 0.30, y: iMCP.y * 0.70 + tip.y * 0.30)
        }
        return points[.indexTip]
    }

    var palmScale: CGFloat? {
        Self.computePalmScale(points: points, width: CGFloat(image.width), height: CGFloat(image.height))
    }

    static func computePalmScale(points: [Joint: CGPoint], width: CGFloat, height: CGFloat) -> CGFloat? {
        func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            hypot((a.x - b.x) * width, (a.y - b.y) * height)
        }
        if let wrist = points[.wrist], let knuckle = points[.middleMCP] {
            let length = dist(wrist, knuckle)
            if length > 20 { return length }
        }
        if let base = points[.indexMCP], let middle = points[.indexPIP] {
            let segment = dist(base, middle)
            if segment >= 10 { return segment * 2.3 }
        }
        if let base = points[.middleMCP], let middle = points[.middlePIP] {
            let segment = dist(base, middle)
            if segment >= 10 { return segment * 2.1 }
        }
        return nil
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot((a.x - b.x) * CGFloat(image.width), (a.y - b.y) * CGFloat(image.height))
    }

    func pinchRatio(recentPalm: CGFloat?) -> CGFloat? {
        guard let tip, let thumb = points[.thumbTip] else { return nil }
        guard let scale = palmScale ?? recentPalm, scale > 10 else { return nil }
        return distance(thumb, tip) / scale
    }

    func middlePinchRatio(recentPalm: CGFloat?) -> CGFloat? {
        guard let mid = points[.middleTip], let thumb = points[.thumbTip] else { return nil }
        guard let scale = palmScale ?? recentPalm, scale > 10 else { return nil }
        return distance(thumb, mid) / scale
    }

    /// Two-finger scroll pose: index + middle extended upward, ring + little curled down.
    var twoFingerScrollAnchor: CGPoint? {
        guard let iTip = points[.indexTip], let iPIP = points[.indexPIP],
              let mTip = points[.middleTip], let mPIP = points[.middlePIP],
              let rTip = points[.ringTip], let rPIP = points[.ringPIP] else { return nil }
        let indexUp = (iPIP.y - iTip.y) > 0.038
        let middleUp = (mPIP.y - mTip.y) > 0.038
        let ringCurled = rTip.y >= rPIP.y - 0.012
        let littleCurled: Bool
        if let lTip = points[.littleTip], let lPIP = points[.littlePIP] {
            littleCurled = lTip.y >= lPIP.y - 0.012
        } else {
            littleCurled = true
        }
        guard indexUp, middleUp, ringCurled, littleCurled else { return nil }
        let fingerGap = hypot(iTip.x - mTip.x, iTip.y - mTip.y)
        guard fingerGap < 0.14 else { return nil }
        return CGPoint(x: (iTip.x + mTip.x) * 0.5, y: (iTip.y + mTip.y) * 0.5)
    }

    /// Three-finger Space/Mission Control pose: index + middle + ring extended upward, pinky curled.
    var threeFingerNavAnchor: CGPoint? {
        guard let iTip = points[.indexTip], let iPIP = points[.indexPIP],
              let mTip = points[.middleTip], let mPIP = points[.middlePIP],
              let rTip = points[.ringTip], let rPIP = points[.ringPIP],
              let lTip = points[.littleTip], let lPIP = points[.littlePIP] else { return nil }
        let indexUp = (iPIP.y - iTip.y) > 0.038
        let middleUp = (mPIP.y - mTip.y) > 0.038
        let ringUp = (rPIP.y - rTip.y) > 0.032
        let littleCurled = lTip.y >= lPIP.y - 0.008
        guard indexUp, middleUp, ringUp, littleCurled else { return nil }
        return CGPoint(x: (iTip.x + mTip.x + rTip.x) / 3.0, y: (iTip.y + mTip.y + rTip.y) / 3.0)
    }
}

/// Desk-proximity filter: rejects distant/background hands so bystanders across the room
/// cannot hijack Mac controls. Selects only the closest foreground operator hand.
struct OperatorProximityFilter: Sendable {
    /// Minimum apparent palm length (pixels on 640x480) to count as the seated desk operator.
    /// Typical seated desk distance (0.5-0.8m) produces ~85-160 px; bystanders >1.5m away are <52 px.
    var minPalmPx: CGFloat

    init(minPalmPx: CGFloat = 68) {
        self.minPalmPx = minPalmPx
    }

    struct Candidate: Sendable {
        let points: [HandFrame.Joint: CGPoint]
        let palmPx: CGFloat
        let centerY: CGFloat
    }

    struct Selection: Sendable {
        let points: [HandFrame.Joint: CGPoint]
        let operatorPalmPx: CGFloat?
        let foregroundCount: Int
        let ignoredCount: Int
    }

    func selectOperator(from candidates: [Candidate]) -> Selection {
        var foreground: [Candidate] = []
        var ignored = 0
        for candidate in candidates {
            // Reject small/distant hands and high-frame far background hands
            let tooSmall = candidate.palmPx < minPalmPx
            let farUpperBackground = candidate.centerY < 0.14 && candidate.palmPx < (minPalmPx * 1.25)
            if tooSmall || farUpperBackground {
                ignored += 1
            } else {
                foreground.append(candidate)
            }
        }
        guard let closest = foreground.max(by: { $0.palmPx < $1.palmPx }) else {
            return Selection(points: [:], operatorPalmPx: nil, foregroundCount: 0, ignoredCount: ignored)
        }
        return Selection(
            points: closest.points,
            operatorPalmPx: closest.palmPx,
            foregroundCount: foreground.count,
            ignoredCount: ignored
        )
    }
}

// Session setup, inference and shutdown all run on the same serial queue.
final class HandCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "christmas.vision", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let context = CIContext()
    private let hands = VNDetectHumanHandPoseRequest()
    private let faces = VNDetectFaceRectanglesRequest()
    private let bodyPoses = VNDetectHumanBodyPoseRequest()
    private var lastFrame = 0.0
    private var lastPresenceCheck = 0.0
    private var lastBodyCheck = 0.0
    private var cachedFacePresent = false
    private var cachedFaceCount = 0
    private var cachedFaceCrop: CGImage?
    private var cachedOwnerMatch: OwnerMatchResult?
    private var bodyPoseEnabled = false
    private var deliver: (@MainActor @Sendable (HandFrame?) -> Void)?
    private var proximityFilter = OperatorProximityFilter(minPalmPx: 68)
    let ownerMatcher = OwnerFaceMatcher()

    func setMinOperatorPalmPx(_ px: CGFloat) {
        queue.async {
            self.proximityFilter.minPalmPx = max(44, min(160, px))
        }
    }

    func setBodyPoseEnabled(_ enabled: Bool) {
        queue.async {
            self.bodyPoseEnabled = enabled
        }
    }

    func start(_ receive: @escaping @MainActor @Sendable (HandFrame?) -> Void) {
        queue.async {
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                  let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera) else {
                Task { @MainActor in receive(nil) }
                return
            }
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: self.queue)
            self.session.sessionPreset = .vga640x480
            guard self.session.canAddInput(input) else {
                Task { @MainActor in receive(nil) }
                return
            }
            self.session.addInput(input)
            guard self.session.canAddOutput(output) else {
                self.session.removeInput(input)
                Task { @MainActor in receive(nil) }
                return
            }
            self.session.addOutput(output)
            if let link = output.connection(with: .video), link.isVideoMirroringSupported {
                link.automaticallyAdjustsVideoMirroring = false
                link.isVideoMirrored = false
            }
            // Detect up to 4 hands so distant bystanders never shadow the desk operator
            self.hands.maximumHandCount = 4
            self.deliver = receive
            self.session.startRunning()
            if !self.session.isRunning { Task { @MainActor in receive(nil) } }
        }
    }

    func stop() {
        queue.async {
            self.deliver = nil
            self.session.stopRunning()
            self.session.inputs.forEach(self.session.removeInput)
            self.session.outputs.forEach(self.session.removeOutput)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let deliver, now - lastFrame >= 0.032,
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        lastFrame = now
        let mirrored = CIImage(cvPixelBuffer: buffer).oriented(.upMirrored)
        guard let image = context.createCGImage(mirrored, from: mirrored.extent) else { return }

        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var candidates: [OperatorProximityFilter.Candidate] = []
        let handler = VNImageRequestHandler(cgImage: image)
        let checkFace = (now - lastPresenceCheck >= 0.45)
        let checkBody = bodyPoseEnabled && (now - lastBodyCheck >= 0.10)
        var requests: [VNRequest] = [hands]
        if checkFace {
            lastPresenceCheck = now
            requests.append(faces)
        }
        if checkBody {
            lastBodyCheck = now
            requests.append(bodyPoses)
        }

        var bodySample: BodyPoseSample?
        if (try? handler.perform(requests)) != nil {
            if let observations = hands.results {
                for obs in observations {
                    guard let joints = try? obs.recognizedPoints(.all) else { continue }
                    var pts: [HandFrame.Joint: CGPoint] = [:]
                    for (key, joint) in joints where joint.confidence >= 0.35 &&
                        (0...1).contains(joint.x) && (0...1).contains(joint.y) {
                        pts[key] = CGPoint(x: joint.x, y: 1 - joint.y)
                    }
                    guard let palm = HandFrame.computePalmScale(points: pts, width: width, height: height) else { continue }
                    let centerY = pts[.middleMCP]?.y ?? pts[.wrist]?.y ?? pts[.indexTip]?.y ?? 0.5
                    candidates.append(.init(points: pts, palmPx: palm, centerY: centerY))
                }
            }
            if checkFace {
                let detectedFaces = faces.results ?? []
                cachedFaceCount = detectedFaces.count
                // Seated foreground face (>= 11% frame height) — ignores distant passers-by
                let foregroundFaces = detectedFaces.filter { $0.boundingBox.height >= 0.11 }
                cachedFacePresent = !foregroundFaces.isEmpty
                if let primary = foregroundFaces.max(by: { $0.boundingBox.height < $1.boundingBox.height }) {
                    // Convert Vision bottom-left normalized rect to CGImage top-left pixel rect with slight margin
                    let bb = primary.boundingBox
                    let padX = bb.width * 0.15
                    let padY = bb.height * 0.15
                    let rx = max(0, (bb.minX - padX) * width)
                    let ry = max(0, (1.0 - (bb.maxY + padY)) * height)
                    let rw = min(width - rx, (bb.width + 2 * padX) * width)
                    let rh = min(height - ry, (bb.height + 2 * padY) * height)
                    let cropRect = CGRect(x: rx, y: ry, width: rw, height: rh).integral
                    if cropRect.width >= 32, cropRect.height >= 32, let cropped = image.cropping(to: cropRect) {
                        cachedFaceCrop = cropped
                        cachedOwnerMatch = ownerMatcher.match(faceCrop: cropped)
                    } else {
                        cachedFaceCrop = nil
                        cachedOwnerMatch = nil
                    }
                } else {
                    cachedFaceCrop = nil
                    cachedOwnerMatch = nil
                }
            }
            if checkBody, let bodyObs = bodyPoses.results {
                func pt(_ dict: [VNHumanBodyPoseObservation.JointName: VNRecognizedPoint],
                        _ name: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
                    guard let p = dict[name], p.confidence >= 0.3,
                          (0...1).contains(p.x), (0...1).contains(p.y) else { return nil }
                    return CGPoint(x: p.x, y: 1 - p.y)
                }
                if let first = bodyObs.first, let pts = try? first.recognizedPoints(.all) {
                    bodySample = BodyPoseSample(
                        time: now,
                        leftShoulder: pt(pts, .leftShoulder),
                        rightShoulder: pt(pts, .rightShoulder),
                        leftHip: pt(pts, .leftHip),
                        rightHip: pt(pts, .rightHip),
                        leftWrist: pt(pts, .leftWrist),
                        rightWrist: pt(pts, .rightWrist),
                        personCount: bodyObs.count
                    )
                } else {
                    bodySample = BodyPoseSample(
                        time: now, leftShoulder: nil, rightShoulder: nil,
                        leftHip: nil, rightHip: nil, leftWrist: nil, rightWrist: nil,
                        personCount: 0
                    )
                }
            }
        }

        let selected = proximityFilter.selectOperator(from: candidates)
        let present = selected.foregroundCount > 0 || cachedFacePresent
        let frame = HandFrame(
            image: image,
            points: selected.points,
            timestamp: now,
            operatorPalmPx: selected.operatorPalmPx,
            foregroundHandCount: selected.foregroundCount,
            ignoredBystanderCount: selected.ignoredCount,
            operatorPresent: present,
            faceCount: cachedFaceCount,
            faceCrop: cachedFaceCrop,
            ownerMatch: cachedOwnerMatch,
            bodyPose: bodySample
        )
        Task { @MainActor in deliver(frame) }
    }
}
