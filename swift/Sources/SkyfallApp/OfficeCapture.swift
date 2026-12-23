import AppKit
@preconcurrency import AVFoundation
import Vision

struct OfficeFrame: Sendable {
    let time: Double
    let image: CGImage
    let boxes: [CGRect]
    let latency: Double
}

/// A single serial queue owns the session and Vision request. Shared desk frames
/// use the same queue and drop immediately when a previous frame is in flight.
final class OfficeCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "christmas.room", qos: .userInitiated)
    private let slot = DispatchSemaphore(value: 1)
    private let session = AVCaptureSession()
    private let context = CIContext()
    private let detector = VNDetectHumanRectanglesRequest()
    private let deliver: @MainActor @Sendable (OfficeFrame?) -> Void
    private let deliverySlot = DispatchSemaphore(value: 1)
    private var interval: Double {
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical: 0.125
        default: 0.065
        }
    }
    private var last = -Double.infinity
    private var stopped = false

    init(deliver: @escaping @MainActor @Sendable (OfficeFrame?) -> Void) {
        self.deliver = deliver
        super.init()
        detector.revision = VNDetectHumanRectanglesRequestRevision2
        detector.upperBodyOnly = false
    }

    func start(deviceID: String) {
        queue.async { [self] in
            guard !stopped, AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                  let camera = AVCaptureDevice(uniqueID: deviceID), camera.hasMediaType(.video),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input) else { fail(); return }
            session.addInput(input)
            if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else { fail(); return }
            session.addOutput(output)
            session.startRunning()
            if !session.isRunning { fail() }
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            if session.isRunning { session.stopRunning() }
            session.outputs.forEach(session.removeOutput)
            session.inputs.forEach(session.removeInput)
        }
    }

    private func fail() {
        stopped = true
        Task { @MainActor [deliver] in deliver(nil) }
    }

    func submit(_ image: CGImage, time: Double) {
        guard slot.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { slot.signal() }
            inspect(image, time: time)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !stopped, now - last >= interval, let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        let raw = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 800 / max(raw.extent.width, raw.extent.height))
        let image = raw.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = context.createCGImage(image, from: image.extent) else { return }
        inspect(cg, time: now)
    }

    private func inspect(_ image: CGImage, time: Double) {
        guard !stopped, time - last >= interval, deliverySlot.wait(timeout: .now()) == .success else { return }
        last = time
        let start = ProcessInfo.processInfo.systemUptime
        do {
            try VNImageRequestHandler(cgImage: image).perform([detector])
        } catch { deliverySlot.signal(); fail(); return }
        let boxes = (detector.results ?? []).prefix(32).compactMap { observation -> CGRect? in
            let box = observation.boundingBox
            guard observation.confidence >= 0.45, box.height >= 0.08, box.width > 0,
                  box.minX >= 0, box.minY >= 0, box.maxX <= 1, box.maxY <= 1 else { return nil }
            return CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
        }
        let frame = OfficeFrame(time: time, image: image, boxes: boxes,
                                latency: ProcessInfo.processInfo.systemUptime - start)
        Task { @MainActor [deliver, deliverySlot] in
            defer { deliverySlot.signal() }
            deliver(frame)
        }
    }
}
