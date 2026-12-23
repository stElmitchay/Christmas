import AppKit

// MARK: - System-wide Ballistic Trackpad-Style Air Control Engine

/// Converts 30 FPS foreground operator hand landmarks into smooth, trackpad-like macOS
/// cursor motion (ballistic relative gain + deadzone), 2-frame debounced pinch click/double-click/drag,
/// continuous 2-finger smooth scroll, 3-finger Space/Mission Control transitions, and right-click.
final class HandControlEngine {
    /// When true, hand motion drives the cursor like a trackpad (fine aim at low speed,
    /// ballistic travel at high speed, zero absolute-mapping jitter amplification).
    var useBallisticRelative: Bool = true

    // Pinch hysteresis & debounce thresholds
    private let prePinchFreezeRatio: CGFloat = 0.45
    private let pinchCloseRatio: CGFloat = 0.35
    private let pinchReleaseRatio: CGFloat = 0.46
    private let pinchDebounceSeconds: Double = 0.045 // 2 frames at 30fps
    private let rightPinchCloseRatio: CGFloat = 0.32

    private let dragHoldThreshold: Double = 0.30
    private let dragMoveThresholdPx: CGFloat = 24
    private let doubleClickWindow: Double = 0.45
    private let doubleClickRadiusPx: CGFloat = 34

    // Noise floor on normalized hand movement (0.0022 of frame = pure Vision jitter -> 0 px)
    private let handNoiseDeadzone: Double = 0.0022
    // Ballistic gain curve (precision when aiming slowly, fast zip when moving quickly)
    private let slowGain: Double = 0.72
    private let fastGain: Double = 2.45

    private var normFilterX = OneEuroScalarFilter(minCutoff: 1.1, beta: 0.05, dCutoff: 1.0)
    private var normFilterY = OneEuroScalarFilter(minCutoff: 1.1, beta: 0.05, dCutoff: 1.0)

    private var lastFilteredHand: CGPoint?
    private var lastHandTime: Double = 0
    private var lastHandSpeed: Double = 0

    private var currentPoint: CGPoint = .zero
    private var lastPostedPoint: CGPoint?
    private var hasPoint = false

    // Pinch / drag state with 2-frame debounce
    private var pinchCandidateSince: Double?
    private var pinchActive = false
    private var pinchDownSent = false
    private var dragging = false
    private var pinchStartTime: Double = 0
    private var pinchAnchorPoint: CGPoint = .zero
    private var activeClickCount: Int64 = 1
    private var lastClickTime: Double = 0
    private var lastClickPoint: CGPoint = .zero

    // Right-click cooldown
    private var rightClickCooldownUntil: Double = 0

    // Two-finger smooth scroll state
    private var lastScrollAnchor: CGPoint?
    private var lastScrollTime: Double = 0
    private var smoothScrollVx: Double = 0
    private var smoothScrollVy: Double = 0

    // Three-finger Desktop / Mission Control swipe state
    private var navStart: (point: CGPoint, time: Double)?
    private var navLastTime: Double = 0
    private var navCooldownUntil: Double = 0

    let poster: AirInputPosting

    init(poster: AirInputPosting = SystemAirInputPoster()) {
        self.poster = poster
    }

    func reset() {
        if pinchDownSent {
            poster.leftUp(at: currentPoint, clickCount: activeClickCount)
        }
        pinchCandidateSince = nil
        pinchActive = false
        pinchDownSent = false
        dragging = false
        lastScrollAnchor = nil
        smoothScrollVx = 0
        smoothScrollVy = 0
        navStart = nil
        lastFilteredHand = nil
        lastPostedPoint = nil
        normFilterX.reset()
        normFilterY.reset()
        hasPoint = false
    }

    /// Ballistic relative displacement: tiny tremor is zeroed, slow aim is ultra-precise, fast flick crosses display.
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

    func process(
        tip: CGPoint?,
        pinchRatio: CGFloat?,
        middlePinchRatio: CGFloat?,
        scrollAnchor: CGPoint?,
        threeFingerAnchor: CGPoint? = nil,
        time: Double,
        screenBounds: CGRect,
        postSystemEvents: Bool
    ) -> AirControlSnapshot {
        let trusted = poster.isTrusted
        let canPost = postSystemEvents && trusted

        guard let tip else {
            if pinchDownSent && canPost {
                poster.leftUp(at: currentPoint, clickCount: activeClickCount)
            }
            pinchCandidateSince = nil
            pinchActive = false
            pinchDownSent = false
            dragging = false
            lastScrollAnchor = nil
            smoothScrollVx = 0
            smoothScrollVy = 0
            navStart = nil
            lastFilteredHand = nil
            return AirControlSnapshot(
                mode: .idle,
                screenPoint: currentPoint,
                pinchProgress: 0,
                active: false,
                accessibilityGranted: trusted,
                lastAction: ""
            )
        }

        // Seed cursor cleanly from actual macOS cursor on first hand frame (never jumps!)
        if !hasPoint {
            if let sys = poster.currentSystemCursor, screenBounds.contains(sys) {
                currentPoint = sys
            } else {
                currentPoint = CGPoint(x: screenBounds.midX, y: screenBounds.midY)
            }
            hasPoint = true
        }

        // 1. Three-finger Space / Mission Control / App Exposé navigation
        if !pinchActive, let nav = threeFingerAnchor, time >= navCooldownUntil {
            if time - navLastTime > 0.25 { navStart = nil }
            navLastTime = time
            if let start = navStart, time - start.time < 0.70 {
                let dx = nav.x - start.point.x
                let dy = nav.y - start.point.y
                if max(abs(dx), abs(dy)) >= 0.14 {
                    let action: MacShortcutAction
                    if abs(dx) > abs(dy) {
                        action = dx < 0 ? .desktopRight : .desktopLeft
                    } else {
                        action = dy < 0 ? .missionControl : .appExpose
                    }
                    navStart = nil
                    navCooldownUntil = time + 0.85
                    lastFilteredHand = nil
                    if canPost { poster.postShortcut(action) }
                    return AirControlSnapshot(
                        mode: .spaceNav,
                        screenPoint: currentPoint,
                        pinchProgress: 1,
                        active: true,
                        accessibilityGranted: trusted,
                        lastAction: action.rawValue
                    )
                }
            } else {
                navStart = (nav, time)
            }
            return AirControlSnapshot(
                mode: .spaceNav,
                screenPoint: currentPoint,
                pinchProgress: 0.4,
                active: true,
                accessibilityGranted: trusted,
                lastAction: "Swipe 3 fingers"
            )
        }
        navStart = nil

        // 2. Continuous 2-finger smooth scroll
        if !pinchActive, let anchor = scrollAnchor, (pinchRatio ?? 1.0) > prePinchFreezeRatio {
            lastFilteredHand = nil
            if let prev = lastScrollAnchor, time - lastScrollTime < 0.25 {
                let rawDx = Double(anchor.x - prev.x)
                let rawDy = Double(anchor.y - prev.y)
                smoothScrollVx = smoothScrollVx * 0.45 + rawDx * 0.55
                smoothScrollVy = smoothScrollVy * 0.45 + rawDy * 0.55
                let dyPixels = abs(smoothScrollVy) > 0.0028 ? Int32((smoothScrollVy * Double(screenBounds.height) * 1.35).rounded()) : 0
                let dxPixels = abs(smoothScrollVx) > 0.0045 ? Int32((smoothScrollVx * Double(screenBounds.width) * 1.05).rounded()) : 0
                if (dyPixels != 0 || dxPixels != 0), canPost {
                    poster.scroll(dx: dxPixels, dy: dyPixels, at: currentPoint)
                }
            } else {
                smoothScrollVx = 0
                smoothScrollVy = 0
            }
            lastScrollAnchor = anchor
            lastScrollTime = time
            return AirControlSnapshot(
                mode: .scrolling,
                screenPoint: currentPoint,
                pinchProgress: 0,
                active: true,
                accessibilityGranted: trusted,
                lastAction: "Scrolling"
            )
        }
        lastScrollAnchor = nil
        smoothScrollVx = 0
        smoothScrollVy = 0

        // 3. Smooth normalized hand position + ballistic relative cursor update
        let fx = normFilterX.filter(Double(tip.x), at: time)
        let fy = normFilterY.filter(Double(tip.y), at: time)
        let filteredHand = CGPoint(x: fx, y: fy)

        let freezingForClick = !dragging && (pinchActive || pinchCandidateSince != nil || (pinchRatio ?? 1.0) < prePinchFreezeRatio)

        var frameDeltaPx = CGPoint.zero
        if let prevHand = lastFilteredHand, time - lastHandTime < 0.30, time > lastHandTime {
            let dx = Double(filteredHand.x - prevHand.x)
            let dy = Double(filteredHand.y - prevHand.y)
            lastHandSpeed = hypot(dx, dy) / max(0.016, time - lastHandTime)
            if !freezingForClick {
                if useBallisticRelative {
                    frameDeltaPx = applyBallisticDelta(dx: dx, dy: dy, screenBounds: screenBounds)
                    if frameDeltaPx != .zero {
                        currentPoint = clampToScreen(
                            CGPoint(x: currentPoint.x + frameDeltaPx.x, y: currentPoint.y + frameDeltaPx.y),
                            bounds: screenBounds
                        )
                    }
                } else {
                    currentPoint = mapAbsolute(filteredHand, screenBounds: screenBounds)
                }
            }
        } else {
            lastHandSpeed = 0
            if !useBallisticRelative {
                currentPoint = mapAbsolute(filteredHand, screenBounds: screenBounds)
            }
        }
        lastFilteredHand = filteredHand
        lastHandTime = time

        // 4. Thumb + Middle pinch -> Right click (only when hand is steady)
        if !pinchActive,
           lastHandSpeed < 0.85,
           let mRatio = middlePinchRatio,
           mRatio <= rightPinchCloseRatio,
           (pinchRatio ?? 1.0) >= pinchReleaseRatio,
           time >= rightClickCooldownUntil {
            rightClickCooldownUntil = time + 0.60
            if canPost {
                poster.moveCursor(to: currentPoint)
                poster.rightClick(at: currentPoint)
            }
            return AirControlSnapshot(
                mode: .rightClick,
                screenPoint: currentPoint,
                pinchProgress: 1,
                active: true,
                accessibilityGranted: trusted,
                lastAction: "Right-clicked"
            )
        }

        // 5. Thumb + Index pinch -> 2-frame debounced Click, Double-Click, or Drag
        if let ratio = pinchRatio {
            if !pinchActive {
                if ratio <= pinchCloseRatio && lastHandSpeed < 1.15 {
                    if pinchCandidateSince == nil {
                        pinchCandidateSince = time
                    }
                    let held = time - (pinchCandidateSince ?? time)
                    if held >= pinchDebounceSeconds {
                        pinchCandidateSince = nil
                        pinchActive = true
                        dragging = false
                        pinchStartTime = time
                        pinchAnchorPoint = currentPoint
                        let isDouble = (time - lastClickTime <= doubleClickWindow) &&
                            hypot(currentPoint.x - lastClickPoint.x, currentPoint.y - lastClickPoint.y) <= doubleClickRadiusPx
                        activeClickCount = isDouble ? 2 : 1
                        if canPost {
                            poster.moveCursor(to: pinchAnchorPoint)
                            poster.leftDown(at: pinchAnchorPoint, clickCount: activeClickCount)
                            pinchDownSent = true
                        }
                        return AirControlSnapshot(
                            mode: .pinchClick,
                            screenPoint: pinchAnchorPoint,
                            pinchProgress: 1,
                            active: true,
                            accessibilityGranted: trusted,
                            lastAction: activeClickCount == 2 ? "Double-click" : "Click"
                        )
                    }
                    return AirControlSnapshot(
                        mode: .pointing,
                        screenPoint: currentPoint,
                        pinchProgress: min(0.95, held / pinchDebounceSeconds),
                        active: true,
                        accessibilityGranted: trusted,
                        lastAction: ""
                    )
                } else {
                    pinchCandidateSince = nil
                }
            } else {
                if ratio >= pinchReleaseRatio {
                    let finalPoint = dragging ? currentPoint : pinchAnchorPoint
                    if pinchDownSent && canPost {
                        poster.leftUp(at: finalPoint, clickCount: activeClickCount)
                    }
                    let wasDrag = dragging
                    pinchActive = false
                    pinchDownSent = false
                    dragging = false
                    lastClickTime = time
                    lastClickPoint = finalPoint
                    return AirControlSnapshot(
                        mode: .pointing,
                        screenPoint: finalPoint,
                        pinchProgress: 0,
                        active: true,
                        accessibilityGranted: trusted,
                        lastAction: wasDrag ? "Dropped" : (activeClickCount == 2 ? "Double-clicked" : "Clicked")
                    )
                }

                // Still pinched: promote to smooth drag if held past threshold or moved deliberately
                if !dragging {
                    let dragDist = hypot(currentPoint.x - pinchAnchorPoint.x, currentPoint.y - pinchAnchorPoint.y)
                    if time - pinchStartTime >= dragHoldThreshold || dragDist >= dragMoveThresholdPx {
                        dragging = true
                    }
                }
                if dragging {
                    if frameDeltaPx != .zero {
                        currentPoint = clampToScreen(
                            CGPoint(x: currentPoint.x + frameDeltaPx.x, y: currentPoint.y + frameDeltaPx.y),
                            bounds: screenBounds
                        )
                    }
                    if canPost && pinchDownSent {
                        poster.leftDragged(to: currentPoint)
                    }
                    return AirControlSnapshot(
                        mode: .dragging,
                        screenPoint: currentPoint,
                        pinchProgress: 1,
                        active: true,
                        accessibilityGranted: trusted,
                        lastAction: "Dragging"
                    )
                }
                return AirControlSnapshot(
                    mode: .pinchClick,
                    screenPoint: pinchAnchorPoint,
                    pinchProgress: 1,
                    active: true,
                    accessibilityGranted: trusted,
                    lastAction: "Pinch held"
                )
            }
        } else {
            pinchCandidateSince = nil
        }

        // 6. Standard pointer movement (post only when cursor actually moved >= 0.5 px)
        if canPost {
            let movedEnough = lastPostedPoint.map { hypot(currentPoint.x - $0.x, currentPoint.y - $0.y) >= 0.5 } ?? true
            if movedEnough {
                poster.moveCursor(to: currentPoint)
                lastPostedPoint = currentPoint
            }
        }
        let progress = pinchRatio.map { r in
            max(0, min(1, Double((prePinchFreezeRatio - r) / (prePinchFreezeRatio - pinchCloseRatio))))
        } ?? 0
        return AirControlSnapshot(
            mode: .pointing,
            screenPoint: currentPoint,
            pinchProgress: progress,
            active: true,
            accessibilityGranted: trusted,
            lastAction: ""
        )
    }
}
