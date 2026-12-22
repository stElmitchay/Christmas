import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SwiftUI

enum WalkAwayAction: Sendable, Equatable {
    case none
    case warning(secondsRemaining: Double)
    case lockNow
}

/// Pure deterministic walk-away auto-lock tracker.
/// Requires seeing the operator seated at least once before arming; starts warning after 5s absent
/// and triggers Mac lock after 10s continuous absence, followed by a 15s post-lock cooldown.
struct WalkAwayTracker: Sendable {
    var enabled: Bool = true
    var timeoutSeconds: Double = 10.0
    var warningStartSeconds: Double = 5.0
    var postLockCooldownSeconds: Double = 15.0

    private(set) var hasSeenOperator = false
    private(set) var absentSeconds: Double = 0
    private(set) var warningRemaining: Double?
    private var absentSince: Double?
    private var cooldownUntil: Double = 0

    mutating func reset() {
        hasSeenOperator = false
        absentSeconds = 0
        warningRemaining = nil
        absentSince = nil
    }

    mutating func cancelWarning(at time: Double) {
        absentSince = nil
        absentSeconds = 0
        warningRemaining = nil
        cooldownUntil = time + 10.0
    }

    mutating func update(operatorPresent: Bool, at time: Double) -> WalkAwayAction {
        guard enabled else {
            absentSince = nil
            absentSeconds = 0
            warningRemaining = nil
            return .none
        }

        if operatorPresent {
            hasSeenOperator = true
            absentSince = nil
            absentSeconds = 0
            warningRemaining = nil
            return .none
        }

        // Never lock before confirming the operator sat down at least once, or during post-lock cooldown
        guard hasSeenOperator, time >= cooldownUntil else {
            warningRemaining = nil
            return .none
        }

        if absentSince == nil {
            absentSince = time
        }
        absentSeconds = max(0, time - (absentSince ?? time))

        if absentSeconds >= timeoutSeconds {
            hasSeenOperator = false
            absentSince = nil
            absentSeconds = 0
            warningRemaining = nil
            cooldownUntil = time + postLockCooldownSeconds
            return .lockNow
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
            return (true, "Locked Mac (⌃⌘Q)")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        proc.arguments = ["displaysleepnow"]
        do {
            try proc.run()
            return (true, "Display slept (pmset fallback — enable Accessibility for instant ⌃⌘Q lock)")
        } catch {
            return (false, "Could not lock Mac: \(error.localizedDescription)")
        }
    }
}

/// Floating countdown warning shown during the final 5 seconds before walk-away auto-lock.
@MainActor
final class AwayWarningOverlay: ObservableObject {
    @Published private(set) var secondsRemaining: Double?
    private var panel: OverlayPanel?
    var onCancel: () -> Void = {}

    func update(secondsRemaining: Double?) {
        self.secondsRemaining = secondsRemaining
        guard let secondsRemaining, secondsRemaining > 0 else {
            hide()
            return
        }
        if panel == nil {
            let view = EventForwardingHostingView(rootView: AwayWarningBanner(overlay: self))
            let p = OverlayPanel(content: view, frame: CGRect(x: 0, y: 0, width: 340, height: 52))
            p.level = .screenSaver
            panel = p
        }
        if let panel, let area = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: area.midX - 170, y: area.maxY - 96, width: 340, height: 52), display: true)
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
            Image(systemName: "lock.shield.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Away from desk")
                    .font(.callout.weight(.bold))
                Text(String(format: "Locking Mac in %.0fs…", ceil(overlay.secondsRemaining ?? 0)))
                    .font(.caption.monospaced())
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button("Stay unlocked") { overlay.onCancel() }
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
