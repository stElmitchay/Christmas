import Foundation

/// Snappy, forgiving pinch selector for launcher cards.
/// Times are monotonic seconds; ratios are thumb-index distance divided by palm scale.
struct PinchSelector {
    private var lastSeen: Double?
    private var aimedAt: (app: WorkspaceApp, time: Double)?
    private var hold: (app: WorkspaceApp, start: Double)?
    private var cooldownUntil: Double = 0
    private(set) var ready = true
    private(set) var progress = 0.0
    var locked: WorkspaceApp? { hold?.app }

    mutating func update(time: Double, tip: CGPoint?, ratio: CGFloat?,
                         target: WorkspaceApp?) -> WorkspaceApp? {
        if let lastSeen, time - lastSeen > 0.35 || time <= lastSeen {
            hold = nil
            progress = 0
            aimedAt = nil
            ready = true
        }
        guard let tip, let ratio, ratio.isFinite else {
            progress = 0
            return nil
        }
        lastSeen = time

        // Fast rearm as soon as fingers open past 0.45
        if ratio >= 0.45 {
            hold = nil
            progress = 0
            ready = true
        }
        guard ready, time >= cooldownUntil else { return nil }

        // Track whichever card the pointer is hovering over (even as fingers start closing)
        if let target, hold == nil {
            aimedAt = (target, time)
        }

        // Start pinch confirmation when thumb-index ratio dips below 0.38
        if hold == nil, ratio <= 0.38 {
            let chosen: WorkspaceApp?
            if let target {
                chosen = target
            } else if let aimedAt, time - aimedAt.time <= 0.30 {
                chosen = aimedAt.app
            } else {
                chosen = nil
            }
            guard let chosen else { return nil }
            hold = (chosen, time)
        }

        guard let hold else { return nil }
        let center = hold.app.anchor
        guard abs(tip.x - center.x) <= 0.24, abs(tip.y - center.y) <= 0.28 else {
            self.hold = nil
            progress = 0
            return nil
        }
        guard ratio < 0.46 else {
            self.hold = nil
            progress = 0
            return nil
        }
        // Snappy 55ms (2 frames at 30fps) confirm
        progress = min(1, (time - hold.start) / 0.055)
        guard progress >= 1 else { return nil }
        let fired = hold.app
        self.hold = nil
        aimedAt = nil
        progress = 0
        ready = false
        cooldownUntil = time + 0.35
        return fired
    }
}
