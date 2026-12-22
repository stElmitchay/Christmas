import AppKit
@preconcurrency import AVFoundation
import Vision
import CoreImage

struct HandFrame: Sendable {
    typealias Joint = VNHumanHandPoseObservation.JointName
    let image: CGImage
    let points: [Joint: CGPoint]
    let timestamp: Double
    var tip: CGPoint? { points[.indexTip] }
    var palmScale: CGFloat? {
        guard let wrist = points[.wrist], let knuckle = points[.middleMCP] else { return nil }
        let length = distance(wrist, knuckle)
        return length > 28 ? length : nil
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot((a.x - b.x) * CGFloat(image.width), (a.y - b.y) * CGFloat(image.height))
    }

    func pinchRatio(recentPalm: CGFloat?) -> CGFloat? {
        guard let tip, let thumb = points[.thumbTip] else { return nil }
        let gap = distance(thumb, tip)
        if let scale = palmScale ?? recentPalm { return gap / scale }
        // The wrist can leave the image before the finger joints on low targets.
        guard let base = points[.indexMCP], let middle = points[.indexPIP] else { return nil }
        let segment = distance(base, middle)
        return segment >= 14 ? gap / (segment * 2.3) : nil
    }
}

// Session setup, inference and shutdown all run on the same serial queue.
final class HandCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "christmas.vision", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let context = CIContext()
    private let hands = VNDetectHumanHandPoseRequest()
    private var lastFrame = 0.0
    private var deliver: (@MainActor @Sendable (HandFrame?) -> Void)?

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
            self.hands.maximumHandCount = 1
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
        guard let deliver, now - lastFrame >= 0.06,
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        lastFrame = now
        let mirrored = CIImage(cvPixelBuffer: buffer).oriented(.upMirrored)
        guard let image = context.createCGImage(mirrored, from: mirrored.extent) else { return }
        var points: [HandFrame.Joint: CGPoint] = [:]
        let handler = VNImageRequestHandler(cgImage: image)
        if (try? handler.perform([hands])) != nil,
           let joints = try? hands.results?.first?.recognizedPoints(.all) {
            for (key, joint) in joints where joint.confidence >= 0.45 &&
                (0...1).contains(joint.x) && (0...1).contains(joint.y) {
                points[key] = CGPoint(x: joint.x, y: 1 - joint.y)
            }
        }
        let frame = HandFrame(image: image, points: points, timestamp: now)
        Task { @MainActor in deliver(frame) }
    }
}
