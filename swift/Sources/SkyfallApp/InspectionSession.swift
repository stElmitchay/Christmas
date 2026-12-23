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
    @Published var screenAllowed = false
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

    func refreshAccess() {
        screenAllowed = CGPreflightScreenCaptureAccess()
    }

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

extension InspectionSession {
    func run(in workspace: SpatialWorkspace, example: Bool) {
        guard !busy, !calibrating, workspace.canInspect else { return }
        let cell = selected
        let question = example ? InspectionIntent.error : intent
        guard let question, example || (live && voiceReady && cell != nil &&
            ProcessInfo.processInfo.systemUptime < deadline) else {
            discard()
            message = "Select a cell and speak again."
            return
        }
        busy = true
        live = false
        discard()
        message = "Reading locally…"
        work = Task { [weak self, weak workspace] in
            guard let self, let workspace, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    busy = false
                    timeout?.cancel()
                }
            }
            guard workspace.canInspect else { message = "Inspection canceled."; return }
            do {
                let image: CGImage
                if example, let demo = VisualInspection.example() {
                    image = demo
                } else if !example, let cell {
                    image = try await VisualInspection.screen(cell)
                } else { throw VisualInspection.Failure.unavailable }
                guard !Task.isCancelled, workspace.canInspect else { return }
                let summary = try await VisualInspection.summary(image)
                guard !Task.isCancelled, workspace.canInspect else { return }
                let prefix = example ? "Synthetic · " : "Selected cell · "
                message = prefix + summary
                guard !summary.hasPrefix("Possible sensitive") else { return }
                if summary.contains("division by zero") && question == .error {
                    message = prefix + summary + " The divisor must be nonzero."
                    return
                }
                if let answer = await describe(image, question.prompt), !Task.isCancelled, workspace.canInspect {
                    message = prefix + "Gemma suggestion · " + answer
                }
            } catch {
                guard !Task.isCancelled else { return }
                message = "Inspection unavailable. Check the display and Screen Recording permission."
            }
        }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            guard !Task.isCancelled, let self else { return }
            work?.cancel()
            busy = false
            message = "Inspection timed out. Late results will be discarded."
        }
    }
}

struct InspectionPanel: View {
    @ObservedObject var workspace: SpatialWorkspace
    @ObservedObject var session: InspectionSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Inspect a region").font(.headline)
            Text("Main display · Christmas windows excluded. Pinch a cell, speak, then confirm. Use staged content only.")
                .font(.callout)
            HStack {
                Button("Synthetic error") { session.run(in: workspace, example: true) }
                Button("Calibrate gaze") { session.calibrate() }
            }.disabled(session.busy || session.calibrating || !workspace.canInspect)
            HStack {
                Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                    ForEach(0..<3, id: \.self) { row in
                        GridRow {
                            ForEach(0..<3, id: \.self) { col in
                                let index = row * 3 + col
                                Text(String(index+1))
                                    .frame(width: 48, height: 30)
                                    .background(session.selected?.index == index ? Color.teal :
                                        session.pointer?.index == index ? Color.blue : Color.gray.opacity(0.22),
                                        in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                }
                VStack(alignment: .leading) {
                    Text("Head   " + cellName(session.head))
                    Text("Gaze   " + cellName(session.gaze))
                    Text("Pinch  " + cellName(session.selected))
                    Text(session.intent?.rawValue ?? "No speech match")
                }.font(.caption.monospaced())
            }
            if !session.screenAllowed {
                Button("Request Screen Recording access") {
                    _ = CGRequestScreenCaptureAccess()
                    session.refreshAccess()
                }
            }
            if let gaze = session.gaze, let selected = session.selected, gaze != selected {
                Text("Gaze differs from pinch. Confirm only if the numbered cell is correct.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if session.calibrating {
                Button("Cancel calibration") { session.reset() }
            } else if !session.live {
                Button("Enable one live selection") {
                    session.live = true
                    session.message = "Open your fingers, then pinch. Say Explain this, Find the error or Check privacy."
                }.disabled(session.busy || !session.voiceReady || !workspace.canInspect || !session.screenAllowed)
            } else if let cell = session.selected, let intent = session.intent {
                Button("Capture cell \(cell.index+1) · \(intent.rawValue)") { session.run(in: workspace, example: false) }
                    .disabled(!workspace.canInspect)
            }
            if !session.voiceReady {
                Text("Start the assistant with the local Parakeet microphone, then reopen Inspect for live use.")
                    .font(.caption)
            }
            ScrollView { Text(verbatim: session.message).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(height: 84)
            Text("Local analysis only. Gemma uses a temporary crop. Results cannot run commands.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Close") { workspace.showInspector = false }
        }
        .frame(width: 360).padding()
    }

    private func cellName(_ cell: ScreenCell?) -> String {
        cell.map { String($0.index+1) } ?? "—"
    }
}
