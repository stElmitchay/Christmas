import Foundation
import CoreGraphics

enum GestureEngine: String, CaseIterable {
    case rules = "Rules", tcn = "Personal TCN", maestro = "Maestro"
}

@MainActor
final class MaestroBridge {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var busy = false
    private var candidate = 0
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
        candidate = 0
        armed = true
    }

    func submit(_ frame: HandFrame?, completion: @escaping @MainActor (String, Int?) -> Void) {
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
                candidate = 0
                return
            }
            if now - lastFrame > 0.15 { candidate = 0 }
            lastFrame = now
            let names = ["Fist","Left","Right","Up","Down","Zoom in","Zoom out","Point","Two","Unknown"]
            let id = Int(response[0])
            let score = response[1]
            if id == 9 { armed = true }
            let swipe = (1...4).contains(id) && score >= 80 ? id : 0
            let fire = armed && swipe != 0 && swipe == candidate && now - lastAction > 1.1
            if fire { armed = false; lastAction = now }
            candidate = swipe
            completion("\(names[id]) \(score)%", fire ? swipe : nil)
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
