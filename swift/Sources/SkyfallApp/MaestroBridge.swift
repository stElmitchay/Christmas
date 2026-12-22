import Foundation
import CoreGraphics

enum MaestroGesture: Int, Sendable {
    case fist, left, right, up, down, zoomIn, zoomOut, point, two, unknown
}

@MainActor
final class MaestroBridge {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var busy = false
    private var candidate = MaestroGesture.unknown
    private var armed = true
    private var lastAction = -Double.infinity
    private var lastFrame = -Double.infinity
    private var generation = 0
    private var timeout: Task<Void, Never>?

    init() throws {
        let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent(".build/maestro")
        process.currentDirectoryURL = dir
        process.executableURL = dir.appendingPathComponent("env/bin/python")
        process.arguments = ["-I", "-u", root.appendingPathComponent("experiments/maestro_worker.py").path]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(),
                               "TMPDIR": NSTemporaryDirectory(), "MPLCONFIGDIR": dir.path + "/mpl",
                               "XDG_CACHE_HOME": dir.path + "/cache"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    func stop() {
        timeout?.cancel()
        if process.isRunning { process.terminate() }
    }

    func reset() {
        generation += 1
        candidate = .unknown
        armed = true
    }

    func submit(_ frame: HandFrame?, completion: @escaping @MainActor (String, MaestroGesture?) -> Void) {
        guard !busy else { return }
        busy = true
        let token = generation
        let reader = output.fileHandleForReading
        let writer = input.fileHandleForWriting
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(frame == nil ? 30 : 3))
            if !Task.isCancelled { self?.stop() }
        }
        Task { [weak self] in
            let response = await Task.detached(priority: .userInitiated) {
                try? Self.exchange(frame, reader, writer)
            }.value
            guard let self else { return }
            timeout?.cancel()
            busy = false
            guard let response else {
                stop()
                completion("Unavailable", nil)
                return
            }
            guard let frame else {
                completion("Ready", nil)
                return
            }
            let now = frame.timestamp
            guard token == generation, ProcessInfo.processInfo.systemUptime - now < 0.25 else {
                candidate = .unknown
                return
            }
            if now - lastFrame > 0.15 { candidate = .unknown }
            lastFrame = now
            let names = ["Fist","Left","Right","Up","Down","Zoom in","Zoom out","Point","Two","Unknown"]
            let id = Int(response[0])
            let score = response[1]
            guard let label = MaestroGesture(rawValue: id) else { return }
            let gesture: MaestroGesture = score >= 80 ? label : .unknown
            let stable = gesture == candidate
            candidate = gesture
            let status = "\(names[id]) \(score)%"
            switch gesture {
            case .unknown, .point, .two, .fist:
                if stable && gesture != .fist { armed = true }
                completion(status, stable ? gesture : nil)
            default:
                let fire = armed && stable && now - lastAction > 1.1
                if fire { armed = false; lastAction = now }
                completion(status, fire ? gesture : nil)
            }
        }
    }

    nonisolated private static func exchange(_ frame: HandFrame?, _ reader: FileHandle,
                                             _ writer: FileHandle) throws -> [UInt8]? {
        if let frame {
            guard let wrist = frame.points[.wrist] else { return nil }
            var packet = Data(count: 16 + 640 * 480 * 4)
            let ok = packet.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
                bytes.storeBytes(of: UInt64(frame.timestamp * 1000), as: UInt64.self)
                bytes.storeBytes(of: Float(wrist.x), toByteOffset: 8, as: Float.self)
                bytes.storeBytes(of: Float(wrist.y), toByteOffset: 12, as: Float.self)
                guard let ctx = CGContext(data: bytes.baseAddress?.advanced(by: 16), width: 640, height: 480,
                    bitsPerComponent: 8, bytesPerRow: 2560, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
                    else { return false }
                ctx.draw(frame.image, in: CGRect(x: 0, y: 0, width: 640, height: 480))
                return true
            }
            guard ok else { return nil }
            try writer.write(contentsOf: packet)
        }
        var reply = [UInt8]()
        while reply.count < 2 {
            guard let chunk = try reader.read(upToCount: 2 - reply.count), !chunk.isEmpty else { return nil }
            reply.append(contentsOf: chunk)
        }
        guard frame == nil ? reply == [255, 1] : (reply[0] <= 9 && reply[1] <= 100) else { return nil }
        return reply
    }
}
