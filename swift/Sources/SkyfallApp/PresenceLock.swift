import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SwiftUI

enum AwayProtectionMode: String, CaseIterable, Identifiable, Sendable {
    /// Covers all displays with Ghost Shield after 5s away and automatically lifts the veil when you sit back down.
    /// Honest privacy veil — not OS authentication.
    case privacyVeil = "Veil (auto-reveal)"
    /// Locks macOS via Control-Command-Q after 5s away (requires Touch ID / password to unlock; macOS blocks auto-unlock).
    case osLock = "OS Lock (Touch ID)"

    var id: String { rawValue }
}

enum WalkAwayAction: Sendable, Equatable {
    case none
    case warning(secondsRemaining: Double)
    case activateAwayVeil
    case autoRestoreVeil
    case lockOSNow
}

/// Pure deterministic 5-second walk-away presence tracker.
/// - Arms only after confirming the operator is seated at least once.
/// - Warns at 2.5s absent, acts at 5.0s continuous absence.
/// - In `privacyVeil` mode: raises Ghost Shield at 5s and automatically lifts it once the operator sits back down
///   steadily for 0.6s (only when veiled by absence — NEVER auto-lifts a manual or bystander-triggered veil!).
/// - In `osLock` mode: locks macOS via ⌃⌘Q at 5s (requires Touch ID / password; enforces 15s post-lock cooldown).
struct WalkAwayTracker: Sendable {
    var enabled: Bool = true
    var mode: AwayProtectionMode = .privacyVeil
    var timeoutSeconds: Double = 5.0
    var warningStartSeconds: Double = 2.5
    var returnConfirmSeconds: Double = 0.6
    var postLockCooldownSeconds: Double = 15.0

    private(set) var hasSeenOperator = false
    private(set) var absentSeconds: Double = 0
    private(set) var warningRemaining: Double?
    private(set) var veiledByAbsence = false

    private var absentSince: Double?
    private var returnedSince: Double?
    private var cooldownUntil: Double = 0

    mutating func reset() {
        hasSeenOperator = false
        absentSeconds = 0
        warningRemaining = nil
        veiledByAbsence = false
        absentSince = nil
        returnedSince = nil
    }

    mutating func markManualRestore(at time: Double) {
        veiledByAbsence = false
        absentSince = nil
        absentSeconds = 0
        warningRemaining = nil
        returnedSince = nil
        cooldownUntil = time + 5.0
    }

    mutating func cancelWarning(at time: Double) {
        absentSince = nil
        absentSeconds = 0
        warningRemaining = nil
        cooldownUntil = time + 8.0
    }

    mutating func update(
        operatorPresent: Bool,
        ownerRecognized: Bool,
        secondPersonDetected: Bool = false,
        at time: Double
    ) -> WalkAwayAction {
        guard enabled else {
            absentSince = nil
            absentSeconds = 0
            warningRemaining = nil
            returnedSince = nil
            return .none
        }

        // If currently covered by an away-veil, ONLY auto-reveal when the verified OWNER sits back down alone!
        // An unrecognised person sitting down NEVER lifts the veil.
        if veiledByAbsence {
            if operatorPresent && ownerRecognized && !secondPersonDetected {
                if returnedSince == nil { returnedSince = time }
                if time - (returnedSince ?? time) >= returnConfirmSeconds {
                    veiledByAbsence = false
                    returnedSince = nil
                    absentSince = nil
                    absentSeconds = 0
                    warningRemaining = nil
                    hasSeenOperator = true
                    cooldownUntil = time + 2.0
                    return .autoRestoreVeil
                }
            } else {
                returnedSince = nil
            }
            return .none
        }

        if operatorPresent {
            hasSeenOperator = true
            absentSince = nil
            absentSeconds = 0
            warningRemaining = nil
            returnedSince = nil
            return .none
        }

        // Never trigger before confirming operator sat down at least once, or during cooldown
        guard hasSeenOperator, time >= cooldownUntil else {
            warningRemaining = nil
            return .none
        }

        if absentSince == nil {
            absentSince = time
        }
        absentSeconds = max(0, time - (absentSince ?? time))

        if absentSeconds >= timeoutSeconds {
            absentSince = nil
            absentSeconds = 0
            warningRemaining = nil
            switch mode {
            case .privacyVeil:
                veiledByAbsence = true
                returnedSince = nil
                return .activateAwayVeil
            case .osLock:
                hasSeenOperator = false
                cooldownUntil = time + postLockCooldownSeconds
                return .lockOSNow
            }
        }

        if absentSeconds >= warningStartSeconds {
            let rem = max(0.1, timeoutSeconds - absentSeconds)
            warningRemaining = rem
            return .warning(secondsRemaining: rem)
        }

        warningRemaining = nil
        return .none
    }
}

/// Locks macOS using the official Control-Command-Q shortcut when Accessibility is trusted,
/// falling back to Apple's documented `/usr/bin/pmset displaysleepnow` otherwise.
enum MacScreenLocker {
    @MainActor
    static func lockScreen(poster: AirInputPosting) -> (success: Bool, method: String) {
        if poster.isTrusted {
            poster.postShortcut(.lockScreen)
            return (true, "Locked Mac (⌃⌘Q · unlock with Touch ID/password)")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        proc.arguments = ["displaysleepnow"]
        do {
            try proc.run()
            return (true, "Display slept (pmset fallback)")
        } catch {
            return (false, "Could not lock Mac: \(error.localizedDescription)")
        }
    }
}

/// Floating countdown warning shown briefly before 5s walk-away veil or lock.
@MainActor
final class AwayWarningOverlay: ObservableObject {
    @Published private(set) var secondsRemaining: Double?
    @Published private(set) var mode: AwayProtectionMode = .privacyVeil
    private var panel: OverlayPanel?
    var onCancel: () -> Void = {}

    func update(secondsRemaining: Double?, mode: AwayProtectionMode) {
        self.secondsRemaining = secondsRemaining
        self.mode = mode
        guard let secondsRemaining, secondsRemaining > 0 else {
            hide()
            return
        }
        if panel == nil {
            let view = EventForwardingHostingView(rootView: AwayWarningBanner(overlay: self))
            let p = OverlayPanel(content: view, frame: CGRect(x: 0, y: 0, width: 350, height: 52))
            p.level = .screenSaver
            panel = p
        }
        if let panel, let area = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: area.midX - 175, y: area.maxY - 96, width: 350, height: 52), display: true)
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

private struct AwayWarningBanner: View {
    @ObservedObject var overlay: AwayWarningOverlay

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: overlay.mode == .privacyVeil ? "shield.lefthalf.filled" : "lock.shield.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Away from desk")
                    .font(.callout.weight(.bold))
                Text(String(format: "%@ in %.0fs…", overlay.mode == .privacyVeil ? "Veiling screen" : "Locking Mac", ceil(overlay.secondsRemaining ?? 0)))
                    .font(.caption.monospaced())
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button("Stay active") { overlay.onCancel() }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
                .controlSize(.small)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.96), in: Capsule())
        .overlay(Capsule().stroke(.orange.opacity(0.85), lineWidth: 1.5))
    }
}
