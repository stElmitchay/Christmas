import AppKit
import AVFoundation

@MainActor
final class OfficeMonitor: ObservableObject {
    struct Source: Identifiable {
        let id: String
        let name: String
    }
    @Published private(set) var sources: [Source] = []
    @Published var selected = ""
    @Published var baseline = 0
    @Published var doorway = 0.5
    @Published var reverse = false
    @Published private(set) var running = false
    @Published private(set) var live = false
    @Published private(set) var frame: OfficeFrame?
    @Published private(set) var tracker = OfficeTracker(mode: .live)
    @Published private(set) var status = ""
    @Published private(set) var corners: [CGPoint] = []
    @Published private(set) var mapping = false
    @Published private(set) var calibrated = false
    @Published private(set) var events: [String] = []
    @Published var showCamera = false

    @Published var protectApproaches = false
    @Published var keepAcrossTabs = false
    private(set) var motion = DeskMotion()

    private(set) var timing = FeedTiming()
    private var capture: OfficeCapture?
    private var timeout: Task<Void, Never>?
    private var lastFrame = 0.0
    private var session = UUID()
    private var association = OfficeAssociation()
    private var floor: OfficeFloor?
    private var observed = false
    private var mapStart = 0.0

    func refresh() {
        guard !running else { return }
        let deskID = AVCaptureDevice.default(for: .video)?.uniqueID
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                                        mediaType: .video, position: .unspecified).devices
        sources = devices.filter { $0.uniqueID != deskID }.map { Source(id: $0.uniqueID, name: $0.localizedName) }
        if !sources.contains(where: { $0.id == selected }) { selected = "" }
    }

    func start() {
        guard !running, AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            status = "Allow camera access first"
            return
        }
        guard selected.isEmpty || sources.contains(where: { $0.id == selected }) else { return }
        session = UUID()
        let token = session
        timing = FeedTiming()
        live = true
        running = true
        floor = nil
        calibrated = false
        mapping = false
        showCamera = false
        corners = []
        resetCounts()
        status = "Waiting for camera…"
        lastFrame = ProcessInfo.processInfo.systemUptime
        let worker = OfficeCapture { [weak self] sample in
            guard let self, self.session == token, self.running else { return }
            guard let sample else { self.stop("Camera unavailable · check source"); return }
            self.accept(sample)
        }
        capture = worker
        if !selected.isEmpty { worker.start(deviceID: selected) }
        timeout = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.session == token, self.running else { return }
                if ProcessInfo.processInfo.systemUptime - self.lastFrame > (self.observed ? 3 : 10) {
                    self.stop("Feed stalled · counts paused")
                    return
                }
            }
        }
    }

    func submitDesk(_ sample: HandFrame) {
        guard running, selected.isEmpty else { return }
        capture?.submit(sample.image, time: sample.timestamp)
    }

    func stop(_ message: String = "Stopped · last session") {
        guard running else { return }
        session = UUID()
        timeout?.cancel()
        timeout = nil
        capture?.stop()
        capture = nil
        running = false
        protectApproaches = false
        keepAcrossTabs = false
        motion = DeskMotion()
        mapping = false
        showCamera = false
        frame = nil
        status = message
        tracker.endLiveFrame(at: lastFrame + 1, covered: false)
        association = OfficeAssociation()
    }

    func replay() {
        stop()
        live = false
        status = ""
        events = []
    }

    func resetCounts() {
        protectApproaches = false
        motion = DeskMotion()
        association = OfficeAssociation()
        tracker = OfficeTracker(doorwayX: 6 * doorway, hysteresis: 0.12,
                                stableDuration: 0.30, staleGapSeconds: 0.75,
                                baselineOccupancy: baseline, mode: .live)
        tracker.endLiveFrame(at: lastFrame, covered: false)
        events = []
        observed = false
    }

    func toggleMapping() {
        protectApproaches = false
        motion = DeskMotion()
        mapping.toggle()
        corners = []
        if mapping { showCamera = true; mapStart = ProcessInfo.processInfo.systemUptime }
        status = mapping ? "Mark a 6 × 4 m rectangle" : "Mapping cancelled"
    }

    func mark(_ point: CGPoint) {
        guard mapping, running, corners.count < 4 else { return }
        corners.append(point)
        guard corners.count == 4 else { return }
        guard let map = OfficeFloor(corners) else {
            corners = []
            status = "Invalid corners · start again"
            return
        }
        floor = map
        calibrated = true
        mapping = false
        showCamera = false
        resetCounts()
    }

    private func accept(_ sample: OfficeFrame) {
        guard sample.time >= lastFrame, ProcessInfo.processInfo.systemUptime - sample.time < 0.9 else { return }
        timing.record(captured: sample.time, received: ProcessInfo.processInfo.systemUptime, gap: 0.2)
        frame = sample
        lastFrame = sample.time
        if mapping && sample.time - mapStart > 90 { toggleMapping(); showCamera = false }
        if mapping { return }
        let feet = sample.boxes.compactMap { box -> CGPoint? in
            let p = CGPoint(x: box.midX, y: box.maxY)
            var mapped: CGPoint
            if let floor {
                guard box.maxY < 0.995, let point = floor.project(p) else { return nil }
                mapped = point
            } else {
                mapped = CGPoint(x: p.x * 6, y: (1 - p.y) * 4)
            }
            if reverse { mapped.x = 6 - mapped.x }
            return mapped
        }
        let tracks = association.update(feet, at: sample.time)
        for track in tracks {
            let before = tracker.metrics
            tracker.ingest(track)
            let entered = tracker.metrics.entries > before.entries
            if entered || tracker.metrics.exits > before.exits {
                let stamp = Date.now.formatted(date: .omitted, time: .standard)
                events.insert(stamp + (entered ? "  IN" : "  OUT"), at: 0)
                events = Array(events.prefix(5))
            }
        }
        tracker.endLiveFrame(at: sample.time, covered: calibrated && !feet.isEmpty && feet.count == sample.boxes.count)
        motion.observe(tracker.metrics, at: sample.time)
        observed = true
        status = "\(sample.boxes.count) detected · \(tracks.count) tracked · \(Int(sample.latency * 1000)) ms"
    }
}
