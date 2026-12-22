import AppKit

@MainActor
final class MaestroInput {
    let poster: AirInputPosting
    var useBallisticRelative = true
    private var previous: CGPoint?
    private var lastMode = MaestroGesture.unknown
    private var lastPoint = -Double.infinity
    private var down = false
    private var downTime = 0.0
    private var expiry: Task<Void, Never>?
    private var currentPoint = CGPoint.zero
    private let handNoiseDeadzone = 0.0022
    private let slowGain = 0.72
    private let fastGain = 2.45

    init(poster: AirInputPosting = SystemAirInputPoster()) {
        self.poster = poster
    }

    func reset() {
        expiry?.cancel()
        if down { poster.leftUp(at: currentPoint, clickCount: 1) }
        down = false
        lastPoint = -.infinity
        previous = nil
        lastMode = .unknown
    }

    func apply(_ gesture: MaestroGesture, frame: HandFrame) -> AirControlSnapshot {
        guard poster.isTrusted, let wrist = frame.points[.wrist] else {
            reset()
            return AirControlSnapshot()
        }
        let time = frame.timestamp
        let bounds = CGDisplayBounds(CGMainDisplayID())
        var mode = AirGestureMode.idle
        if down && gesture != .fist { reset() }
        let anchor = gesture == .point ? frame.stableCursorPoint : wrist
        defer { previous = anchor; lastMode = gesture }
        let prior = lastMode == gesture ? previous : nil
        let cursor = poster.currentSystemCursor ?? currentPoint
        switch gesture {
        case .point:
            guard let anchor else { reset(); return AirControlSnapshot() }
            lastPoint = time
            mode = .pointing
            if useBallisticRelative {
                currentPoint = cursor
                if let prior {
                    let delta = applyBallisticDelta(dx: anchor.x - prior.x, dy: anchor.y - prior.y, screenBounds: bounds)
                    currentPoint = clampToScreen(CGPoint(x: cursor.x + delta.x, y: cursor.y + delta.y), bounds: bounds)
                }
            } else {
                currentPoint = mapAbsolute(anchor, screenBounds: bounds)
            }
            poster.moveCursor(to: currentPoint)
        case .fist:
            if !down && time - lastPoint < 0.85 {
                lastPoint = -.infinity
                currentPoint = cursor
                poster.leftDown(at: currentPoint, clickCount: 1)
                down = true
                downTime = time
            }
            if down {
                mode = .pinchClick
                if let prior, time - downTime >= 0.25 {
                    let delta = applyBallisticDelta(dx: wrist.x - prior.x, dy: wrist.y - prior.y, screenBounds: bounds)
                    currentPoint = clampToScreen(CGPoint(x: currentPoint.x + delta.x, y: currentPoint.y + delta.y), bounds: bounds)
                    poster.leftDragged(to: currentPoint)
                    mode = .dragging
                }
                // Release even if the camera or model stops returning frames.
                expiry?.cancel()
                expiry = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(300))
                    if !Task.isCancelled { self?.reset() }
                }
            }
        case .two:
            lastPoint = -.infinity
            mode = .scrolling
            currentPoint = cursor
            if let prior {
                let dy = Int32(max(-80, min(80, (prior.y - wrist.y) * 1400)))
                if dy != 0 { poster.scroll(dx: 0, dy: dy, at: cursor) }
            }
        case .zoomIn:
            if time - lastPoint < 0.85 {
                poster.rightClick(at: cursor)
                mode = .rightClick
            }
            lastPoint = -.infinity
        case .unknown: break
        default: reset()
        }
        return AirControlSnapshot(mode: mode, screenPoint: currentPoint, active: mode != .idle, accessibilityGranted: true)
    }

    private func applyBallisticDelta(dx: Double, dy: Double, screenBounds: CGRect) -> CGPoint {
        let mag = hypot(dx, dy)
        guard mag > handNoiseDeadzone else { return .zero }
        let effective = mag - handNoiseDeadzone
        // Smooth S-curve from precision (slowGain) to fast travel (fastGain)
        let speedT = min(1.0, max(0.0, (effective - 0.002) / 0.022))
        let gain = slowGain + (fastGain - slowGain) * (speedT * speedT)
        let scaleX = Double(screenBounds.width) * gain
        let scaleY = Double(screenBounds.height) * gain
        let ratio = effective / mag
        return CGPoint(x: dx * ratio * scaleX, y: dy * ratio * scaleY)
    }

    func mapAbsolute(_ normalized: CGPoint, screenBounds: CGRect) -> CGPoint {
        let nx = max(0, min(1, (normalized.x - 0.16) / 0.68))
        let ny = max(0, min(1, (normalized.y - 0.20) / 0.64))
        return CGPoint(
            x: screenBounds.minX + nx * screenBounds.width,
            y: screenBounds.minY + ny * screenBounds.height
        )
    }

    private func clampToScreen(_ p: CGPoint, bounds: CGRect) -> CGPoint {
        CGPoint(
            x: max(bounds.minX + 1, min(bounds.maxX - 1, p.x)),
            y: max(bounds.minY + 1, min(bounds.maxY - 1, p.y))
        )
    }

}
