import AppKit
import CoreGraphics
import Foundation
import LocalAuthentication
import Vision

struct OwnerMatchResult: Sendable, Equatable {
    let matched: Bool
    let distance: Float
    let enrolledCount: Int
}

/// Session-only, RAM-only 1:1 owner face matcher using Apple Vision feature prints.
/// - ZERO images or face embeddings are ever written to disk or sent off-device.
/// - Erased immediately on quit or Clear.
/// - Never identifies bystanders/coworkers (strictly owner vs non-owner).
/// - Note: 2D webcam matching is a local convenience signal; Touch ID (`LocalAuthentication`)
///   remains the hardware-backed cryptographic gate for manual display restoration.
final class OwnerFaceMatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var prints: [VNFeaturePrintObservation] = []
    /// Maximum allowed Vision feature-print distance for owner match (lower = stricter).
    var maxMatchDistance: Float = 0.52

    var enrolledCount: Int {
        lock.withLock { prints.count }
    }

    var isEnrolled: Bool {
        lock.withLock { !prints.isEmpty }
    }

    func clear() {
        lock.withLock { prints.removeAll() }
    }

    /// Computes a Vision feature print from an in-memory face crop and stores it in volatile RAM (max 5).
    @discardableResult
    func enroll(faceCrop: CGImage) -> Int {
        guard let obs = Self.featurePrint(for: faceCrop) else { return enrolledCount }
        return lock.withLock {
            prints.append(obs)
            if prints.count > 5 { prints.removeFirst(prints.count - 5) }
            return prints.count
        }
    }

    /// Compares an in-memory face crop against the enrolled RAM-only owner prints.
    func match(faceCrop: CGImage) -> OwnerMatchResult? {
        let enrolled = lock.withLock { prints }
        guard !enrolled.isEmpty, let probe = Self.featurePrint(for: faceCrop) else { return nil }
        var bestDist: Float = .greatestFiniteMagnitude
        for ref in enrolled {
            var d: Float = .greatestFiniteMagnitude
            if (try? ref.computeDistance(&d, to: probe)) != nil {
                if d < bestDist { bestDist = d }
            }
        }
        guard bestDist.isFinite else { return nil }
        return OwnerMatchResult(
            matched: bestDist <= maxMatchDistance,
            distance: bestDist,
            enrolledCount: enrolled.count
        )
    }

    private static func featurePrint(for image: CGImage) -> VNFeaturePrintObservation? {
        let req = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([req])) != nil else { return nil }
        return req.results?.first as? VNFeaturePrintObservation
    }
}

/// Hardware-backed macOS owner authentication (Touch ID, Apple Watch, or Mac login password).
enum OwnerAuthenticator {
    @MainActor
    static func authenticate(reason: String = "Verify you are the Mac owner to reveal displays") async -> (granted: Bool, message: String) {
        let context = LAContext()
        context.localizedCancelTitle = "Keep Covered"
        var err: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            return (false, err?.localizedDescription ?? "macOS authentication unavailable")
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return (ok, ok ? "Owner verified via macOS authentication" : "Authentication cancelled")
        } catch {
            return (false, error.localizedDescription)
        }
    }
}
