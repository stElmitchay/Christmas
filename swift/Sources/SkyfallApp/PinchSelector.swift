import Foundation

/// Times are monotonic seconds. Distances are relative to the visible palm.
struct PinchSelector {
    private var lastSeen: Double?
    private var releaseStart: Double?
    private var aimedAt: (app: WorkspaceApp, time: Double)?
    private var hold: (app: WorkspaceApp, start: Double)?
    private(set) var ready = false
    private(set) var progress = 0.0
    var locked: WorkspaceApp? { hold?.app }

    mutating func update(time: Double, tip: CGPoint?, ratio: CGFloat?,
                         target: WorkspaceApp?) -> WorkspaceApp? {
        if let lastSeen, time - lastSeen > 0.24 || time <= lastSeen {
            self = PinchSelector()
        }
        guard let tip, let ratio, ratio.isFinite else { return nil }
        lastSeen = time

        if ratio >= 0.56 {
            hold = nil
            progress = 0
            if releaseStart == nil { releaseStart = time }
            if let releaseStart, time - releaseStart >= 0.05 { ready = true }
        } else {
            releaseStart = nil
        }
        guard ready else { return nil }
        if let target, hold == nil, ratio > 0.38 { aimedAt = (target, time) }

        if hold == nil, ratio <= 0.38 {
            guard let aimedAt, time - aimedAt.time <= 0.18 else {
                self = PinchSelector()
                return nil
            }
            hold = (aimedAt.app, time)
        }
        guard let hold else { return nil }
        let center = hold.app.anchor
        guard abs(tip.x - center.x) <= 0.19, abs(tip.y - center.y) <= 0.24 else {
            self = PinchSelector()
            return nil
        }
        // Allow small fluctuations while closing. Never finish on a missing or opening sample.
        guard ratio < 0.48 else { return nil }
        progress = min(1, (time - hold.start) / 0.12)
        guard progress >= 1 else { return nil }
        self = PinchSelector()
        return hold.app
    }
}
