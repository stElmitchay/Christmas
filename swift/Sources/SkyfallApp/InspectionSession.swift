import AppKit
import Vision
import SwiftUI

struct GazeSample: Sendable {
    let head: CGPoint
    let eyes: CGPoint

    static func read(_ image: CGImage) async -> GazeSample? {
        let request = VNDetectFaceLandmarksRequest()
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil,
              let faces = request.results, faces.count == 1, let face = faces.first,
              let landmarks = face.landmarks, let yaw = face.yaw, let pitch = face.pitch else { return nil }
        func position(_ pupil: VNFaceLandmarkRegion2D?, _ eye: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let tip = pupil?.normalizedPoints.first, let points = eye?.normalizedPoints,
                  let x = points.map(\.x).min(), let right = points.map(\.x).max(),
                  let y = points.map(\.y).min(), let top = points.map(\.y).max(),
                  right - x > 0.01, top - y > 0.005 else { return nil }
            return CGPoint(x: (tip.x - x) / (right - x), y: (tip.y - y) / (top - y))
        }
        guard let l = position(landmarks.leftPupil, landmarks.leftEye),
              let r = position(landmarks.rightPupil, landmarks.rightEye) else { return nil }
        return GazeSample(head: CGPoint(x: yaw.doubleValue, y: pitch.doubleValue),
                          eyes: CGPoint(x: (l.x + r.x)/2, y: (l.y + r.y)/2))
    }

    func distance(to other: Self, includeEyes: Bool) -> CGFloat {
        let angle = hypot(head.x - other.head.x, head.y - other.head.y)
        return angle + (includeEyes ? hypot(eyes.x - other.eyes.x, eyes.y - other.eyes.y) : 0)
    }
}

@MainActor
final class InspectionSession: ObservableObject {
    @Published var message = "Select a demo or calibrate your gaze."
    @Published var pointer: ScreenCell?
    @Published var selected: ScreenCell?
    @Published var gaze: ScreenCell?
    @Published var head: ScreenCell?
    @Published var intent: InspectionIntent?
    @Published var busy = false
    @Published var calibrating = false
    @Published var live = false
    @Published var voiceReady = false
    private var calibration: [GazeSample] = []
    private var target: OverlayPanel?
    private var deadline = 0.0
    private var opened = false
    private var lastFrame = 0.0
    private var lastGaze = 0.0
    private var gazeTask: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    var describe: (CGImage, String) async -> String? = { _,_ in nil }

    func reset() {
        work?.cancel()
        timeout?.cancel()
        gazeTask?.cancel()
        gazeTask = nil
        target?.orderOut(nil)
        target = nil
        calibration = []
        gaze = nil
        head = nil
        calibrating = false
        live = false
        busy = false
        message = "Select a demo or calibrate your gaze."
        discard()
    }

    private func discard() {
        pointer = nil
        selected = nil
        intent = nil
        deadline = 0
        opened = false
    }

    func calibrate() {
        reset()
        calibrating = true
        showTarget()
    }

    private func showTarget() {
        target?.orderOut(nil)
        guard let screen = NSScreen.screens.first, let cell = ScreenCell(calibration.count) else {
            calibrating = false
            message = "Calibration complete. Gaze is advisory."
            return
        }
        let rect = cell.bounds(in: screen.frame.size)
        let dot = NSHostingView(rootView: Circle().fill(Color.orange).overlay(Circle().stroke(Color.white, lineWidth: 3)))
        let panel = OverlayPanel(content: dot, frame: NSRect(x: rect.midX-14, y: screen.frame.maxY-rect.midY-14,
                                                            width: 28, height: 28))
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        target = panel
        lastGaze = ProcessInfo.processInfo.systemUptime + 0.8
        message = "Look at orange dot \(cell.index+1) of 9. Keep both eyes visible."
    }

    func observe(_ frame: HandFrame) {
        guard !busy else { return }
        let time = frame.timestamp
        guard frame.faceCount == 1, frame.operatorPresent, frame.ownerMatch?.matched != false,
              frame.ignoredBystanderCount == 0, frame.foregroundHandCount <= 1 else {
            discard()
            gaze = nil
            head = nil
            return
        }
        if time - lastFrame > 0.45 { discard() }
        lastFrame = time
        if (calibrating || calibration.count == 9), gazeTask == nil, time - lastGaze > 0.45,
           let face = frame.faceCrop {
            lastGaze = time
            gazeTask = Task { [weak self] in
                let sample = await GazeSample.read(face)
                guard let self, !Task.isCancelled else { return }
                gazeTask = nil
                guard let sample, ProcessInfo.processInfo.systemUptime - time < 0.8 else {
                    gaze = nil
                    head = nil
                    return
                }
                if calibrating {
                    calibration.append(sample)
                    showTarget()
                } else {
                    @MainActor func nearest(_ eyes: Bool) -> ScreenCell? {
                        calibration.indices.min {
                            sample.distance(to: calibration[$0], includeEyes: eyes) <
                            sample.distance(to: calibration[$1], includeEyes: eyes)
                        }.flatMap(ScreenCell.init)
                    }
                    gaze = nearest(true)
                    head = nearest(false)
                }
            }
        }
        guard !calibrating, live else { return }
        if selected != nil && time >= deadline { discard(); message = "Selection expired. Pinch again." }
        guard frame.foregroundHandCount == 1, let tip = frame.tip,
              let ratio = frame.pinchRatio(recentPalm: nil) else { pointer = nil; opened = false; return }
        let cell = ScreenCell(point: tip)
        if pointer != cell { pointer = cell }
        if ratio >= 0.35 { opened = true }
        if opened, ratio <= 0.19, let cell {
            opened = false
            selected = cell
            intent = nil
            deadline = time + 8
            message = "Cell \(cell.index+1) selected. Say Explain this, Find the error or Check privacy."
        }
    }

    func hear(_ phrase: String) {
        guard live, !busy, selected != nil, ProcessInfo.processInfo.systemUptime < deadline else { return }
        let spoken = phrase.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        intent = InspectionIntent.allCases.first { $0.rawValue.lowercased() == spoken }
        message = intent == nil ? "Unknown request. No capture." : "Review the selected region and confirm."
    }
}
