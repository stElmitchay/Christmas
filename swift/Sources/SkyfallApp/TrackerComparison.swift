import Foundation
import CoreGraphics

@MainActor
final class TrackerComparison {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var busy = false
    private var vision: [CGPoint] = []
    private var media: [CGPoint] = []
    private var count = 0
    private var warmed = false
    private var timeout: Task<Void, Never>?

    init() throws {
        let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent(".build/maestro")
        process.currentDirectoryURL = dir
        process.executableURL = dir.appendingPathComponent("env/bin/python")
        process.arguments = ["-I", "-u", root.appendingPathComponent("experiments/compare_tracker.py").path]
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

    func submit(_ frame: HandFrame, completion: @escaping @MainActor (String) -> Void) {
        guard !busy else { return }
        busy = true
        let reader = output.fileHandleForReading
        let writer = input.fileHandleForWriting
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { self?.stop() }
        }
        Task { [weak self] in
            let response = await Task.detached {
                try? Self.exchange(frame, reader, writer)
            }.value
            guard let self else { return }
            timeout?.cancel()
            busy = false
            guard let response else { completion("MediaPipe unavailable"); return }
            if !warmed { warmed = true; return }
            count += 1
            if let tip = frame.tip { vision.append(CGPoint(x: tip.x * 640, y: tip.y * 480)) }
            if response.x >= 0 { media.append(response) }
            if count == 90 {
                completion("Vision " + summary(vision) + " · MediaPipe " + summary(media))
            }
        }
    }

    private func summary(_ samples: [CGPoint]) -> String {
        guard !samples.isEmpty else { return "0/90" }
        let n = Double(samples.count)
        let x = samples.reduce(0.0) { $0 + $1.x } / n
        let y = samples.reduce(0.0) { $0 + $1.y } / n
        let variance = samples.reduce(0.0) { total, point in
            let dx = point.x - x, dy = point.y - y
            return total + dx * dx + dy * dy
        }
        return String(format: "%d/90 · %.1f px RMS", samples.count, sqrt(variance / n))
    }

    nonisolated private static func exchange(_ frame: HandFrame, _ reader: FileHandle,
                                             _ writer: FileHandle) throws -> CGPoint? {
        var packet = Data(count: 8 + 640 * 480 * 4)
        let ok = packet.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
            bytes.storeBytes(of: UInt64(frame.timestamp * 1000), as: UInt64.self)
            guard let ctx = CGContext(data: bytes.baseAddress?.advanced(by: 8), width: 640, height: 480,
                bitsPerComponent: 8, bytesPerRow: 2560, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
                else { return false }
            ctx.draw(frame.image, in: CGRect(x: 0, y: 0, width: 640, height: 480))
            return true
        }
        guard ok else { return nil }
        try writer.write(contentsOf: packet)
        var reply = [UInt8]()
        while reply.count < 4 {
            guard let chunk = try reader.read(upToCount: 4 - reply.count), !chunk.isEmpty else { return nil }
            reply.append(contentsOf: chunk)
        }
        let x = Int(reply[0]) | (Int(reply[1]) << 8)
        let y = Int(reply[2]) | (Int(reply[3]) << 8)
        if x == 65535 && y == 65535 { return CGPoint(x: -1, y: -1) }
        guard x <= 640, y <= 480 else { return nil }
        return CGPoint(x: x, y: y)
    }
}
