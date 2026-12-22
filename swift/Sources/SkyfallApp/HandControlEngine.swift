import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SwiftUI
import Vision

// MARK: - Gesture state & input abstraction

enum AirGestureMode: String, Sendable, Equatable {
    case idle = "Ready"
    case pointing = "Point"
    case pinchClick = "Click"
    case dragging = "Drag"
    case scrolling = "2-Finger Scroll"
    case rightClick = "Right Click"
    case returning = "Hold Open Hand"
}

struct AirControlSnapshot: Sendable, Equatable {
    var mode: AirGestureMode = .idle
    var screenPoint: CGPoint = .zero
    var pinchProgress: Double = 0
    var active: Bool = false
    var accessibilityGranted: Bool = false
    var lastAction: String = ""
}

/// Posting seam so synthetic replay tests never move the real mouse cursor.
protocol AirInputPosting: AnyObject {
    var isTrusted: Bool { get }
    func moveCursor(to point: CGPoint)
    func leftDown(at point: CGPoint, clickCount: Int64)
    func leftDragged(to point: CGPoint)
    func leftUp(at point: CGPoint, clickCount: Int64)
    func rightClick(at point: CGPoint)
    func scroll(dx: Int32, dy: Int32, at point: CGPoint)
}

/// Real macOS CGEvent poster tagged with Skyfall's event tag (`0x534B5946`).
final class SystemAirInputPoster: AirInputPosting {
    private static let eventTag: Int64 = 0x534B5946
    private let source = CGEventSource(stateID: .combinedSessionState)

    var isTrusted: Bool {
        AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    private func tag(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
    }

    func moveCursor(to point: CGPoint) {
        let ev = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        tag(ev)
        ev?.post(tap: .cghidEventTap)
    }

    func leftDown(at point: CGPoint, clickCount: Int64) {
        let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
        ev?.setIntegerValueField(.mouseEventClickState, value: clickCount)
        tag(ev)
        ev?.post(tap: .cghidEventTap)
    }

    func leftDragged(to point: CGPoint) {
        let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left)
        tag(ev)
        ev?.post(tap: .cghidEventTap)
    }

    func leftUp(at point: CGPoint, clickCount: Int64) {
        let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        ev?.setIntegerValueField(.mouseEventClickState, value: clickCount)
        tag(ev)
        ev?.post(tap: .cghidEventTap)
    }

    func rightClick(at point: CGPoint) {
        let down = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right)
        let up = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right)
        tag(down)
        tag(up)
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    func scroll(dx: Int32, dy: Int32, at point: CGPoint) {
        let ev = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        )
        ev?.location = point
        tag(ev)
        ev?.post(tap: .cghidEventTap)
    }
}

// MARK: - One-Euro adaptive low-pass filter (rock-steady hover, zero-lag whip)

struct OneEuroScalarFilter: Sendable {
    let minCutoff: Double
    let beta: Double
    let dCutoff: Double

    private var lastValue: Double?
    private var lastDeriv: Double = 0
    private var lastTime: Double?

    init(minCutoff: Double = 1.6, beta: Double = 0.08, dCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.dCutoff = dCutoff
    }

    mutating func reset() {
        lastValue = nil
        lastDeriv = 0
        lastTime = nil
    }

    mutating func filter(_ value: Double, at time: Double) -> Double {
        guard let prev = lastValue, let prevTime = lastTime else {
            lastValue = value
            lastTime = time
            return value
        }
        let dt = time - prevTime
        guard dt > 1e-4, dt < 0.4 else {
            lastValue = value
            lastDeriv = 0
            lastTime = time
            return value
        }
        let rate = 1.0 / dt
        let rawDeriv = (value - prev) * rate
        let ed = lowPass(rawDeriv, prev: lastDeriv, alpha: alpha(cutoff: dCutoff, rate: rate))
        let cutoff = minCutoff + beta * abs(ed)
        let filtered = lowPass(value, prev: prev, alpha: alpha(cutoff: cutoff, rate: rate))
        lastValue = filtered
        lastDeriv = ed
        lastTime = time
        return filtered
    }

    private func alpha(cutoff: Double, rate: Double) -> Double {
        let tau = 1.0 / (2.0 * Double.pi * cutoff)
        let te = 1.0 / rate
        return 1.0 / (1.0 + tau / te)
    }

    private func lowPass(_ x: Double, prev: Double, alpha: Double) -> Double {
        alpha * x + (1.0 - alpha) * prev
    }
}

// MARK: - System-wide Hand Air Control Engine

/// Converts 30 FPS hand landmarks into smooth, real macOS cursor movement,
/// pinch-to-click, double-click, pinch-and-drag, right-click and continuous 2-finger scroll.
final class HandControlEngine {
    // Active camera box mapped to 100% of screen so edges/Dock/menu bar are effortless to reach.
    private let marginX: CGFloat = 0.14
    private let marginY: CGFloat = 0.16

    // Pinch hysteresis thresholds (normalized to palm scale)
    private let prePinchFreezeRatio: CGFloat = 0.45
    private let pinchCloseRatio: CGFloat = 0.36
    private let pinchReleaseRatio: CGFloat = 0.46
    private let rightPinchCloseRatio: CGFloat = 0.33

    private let dragHoldThreshold: Double = 0.28
    private let dragMoveThresholdPx: CGFloat = 18
    private let doubleClickWindow: Double = 0.45
    private let doubleClickRadiusPx: CGFloat = 30

    private var filterX = OneEuroScalarFilter(minCutoff: 1.7, beta: 0.09)
    private var filterY = OneEuroScalarFilter(minCutoff: 1.7, beta: 0.09)

    private var currentPoint: CGPoint = .zero
    private var hasPoint = false

    // Pinch / drag state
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

    // Two-finger scroll state
    private var lastScrollAnchor: CGPoint?
    private var lastScrollTime: Double = 0

    let poster: AirInputPosting

    init(poster: AirInputPosting = SystemAirInputPoster()) {
        self.poster = poster
    }

    func reset() {
        if pinchDownSent {
            poster.leftUp(at: currentPoint, clickCount: activeClickCount)
        }
        pinchActive = false
        pinchDownSent = false
        dragging = false
        lastScrollAnchor = nil
        filterX.reset()
        filterY.reset()
        hasPoint = false
    }

    func mapToScreen(_ normalized: CGPoint, screenBounds: CGRect) -> CGPoint {
        let nx = max(0, min(1, (normalized.x - marginX) / (1 - 2 * marginX)))
        let ny = max(0, min(1, (normalized.y - marginY) / (1 - 2 * marginY)))
        return CGPoint(
            x: screenBounds.minX + nx * screenBounds.width,
            y: screenBounds.minY + ny * screenBounds.height
        )
    }

    func process(
        tip: CGPoint?,
        pinchRatio: CGFloat?,
        middlePinchRatio: CGFloat?,
        scrollAnchor: CGPoint?,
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
            pinchActive = false
            pinchDownSent = false
            dragging = false
            lastScrollAnchor = nil
            return AirControlSnapshot(
                mode: .idle,
                screenPoint: currentPoint,
                pinchProgress: 0,
                active: false,
                accessibilityGranted: trusted,
                lastAction: ""
            )
        }

        // 1. Continuous 2-finger smooth scroll (takes priority when not actively dragging)
        if !pinchActive, let anchor = scrollAnchor, (pinchRatio ?? 1.0) > prePinchFreezeRatio {
            if let prev = lastScrollAnchor, time - lastScrollTime < 0.25 {
                let rawDx = anchor.x - prev.x
                let rawDy = anchor.y - prev.y
                let dyPixels = abs(rawDy) > 0.0035 ? Int32((rawDy * screenBounds.height * 1.45).rounded()) : 0
                let dxPixels = abs(rawDx) > 0.005 ? Int32((rawDx * screenBounds.width * 1.1).rounded()) : 0
                if (dyPixels != 0 || dxPixels != 0), canPost {
                    let target = hasPoint ? currentPoint : mapToScreen(anchor, screenBounds: screenBounds)
                    poster.scroll(dx: dxPixels, dy: dyPixels, at: target)
                }
            }
            lastScrollAnchor = anchor
            lastScrollTime = time
            return AirControlSnapshot(
                mode: .scrolling,
                screenPoint: hasPoint ? currentPoint : mapToScreen(anchor, screenBounds: screenBounds),
                pinchProgress: 0,
                active: true,
                accessibilityGranted: trusted,
                lastAction: "Scrolling"
            )
        }
        lastScrollAnchor = nil

        // 2. Smooth cursor tracking with pre-pinch freeze so closing fingers never knocks pointer off target
        let rawScreen = mapToScreen(tip, screenBounds: screenBounds)
        let freezingForClick = !dragging && (pinchActive || (pinchRatio ?? 1.0) < prePinchFreezeRatio)
        if !freezingForClick || !hasPoint {
            let fx = filterX.filter(Double(rawScreen.x), at: time)
            let fy = filterY.filter(Double(rawScreen.y), at: time)
            currentPoint = CGPoint(x: fx, y: fy)
            hasPoint = true
        }

        // 3. Thumb + Middle pinch -> Right click (when not left-pinching)
        if !pinchActive,
           let mRatio = middlePinchRatio,
           mRatio <= rightPinchCloseRatio,
           (pinchRatio ?? 1.0) >= pinchReleaseRatio,
           time >= rightClickCooldownUntil {
            rightClickCooldownUntil = time + 0.55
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

        // 4. Thumb + Index pinch -> Click, Double-Click, or Drag
        if let ratio = pinchRatio {
            if !pinchActive && ratio <= pinchCloseRatio {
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

            if pinchActive {
                if ratio >= pinchReleaseRatio {
                    // Release click or finish drag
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

                // Still pinched: promote to smooth drag if held or moved past threshold
                let rawDrag = CGPoint(
                    x: filterX.filter(Double(rawScreen.x), at: time),
                    y: filterY.filter(Double(rawScreen.y), at: time)
                )
                let moved = hypot(rawDrag.x - pinchAnchorPoint.x, rawDrag.y - pinchAnchorPoint.y)
                if !dragging && (time - pinchStartTime >= dragHoldThreshold || moved >= dragMoveThresholdPx) {
                    dragging = true
                }
                if dragging {
                    currentPoint = rawDrag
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
        }

        // 5. Standard pointer movement
        if canPost {
            poster.moveCursor(to: currentPoint)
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

// MARK: - Floating JARVIS Reticle & Top Air Control Pill

@MainActor
final class AirControlOverlay: ObservableObject {
    @Published private(set) var snapshot = AirControlSnapshot()
    @Published private(set) var returnProgress: Double = 0

    private var reticlePanel: OverlayPanel?
    private var hudPanel: OverlayPanel?

    var onOpenChristmas: () -> Void = {}
    var onRequestAccessibility: () -> Void = {}
    var onStop: () -> Void = {}

    func update(_ next: AirControlSnapshot, returnProgress: Double, showOutsideApp: Bool) {
        snapshot = next
        self.returnProgress = returnProgress
        guard showOutsideApp else {
            hide()
            return
        }
        ensurePanels()

        // Position top pill centered at top of main screen
        if let hudPanel, let area = NSScreen.main?.visibleFrame {
            let w: CGFloat = next.accessibilityGranted ? 320 : 410
            hudPanel.setFrame(NSRect(x: area.midX - w / 2, y: area.maxY - 58, width: w, height: 48), display: true)
            if !hudPanel.isVisible { hudPanel.orderFrontRegardless() }
        }

        // Position click-through glowing reticle around CGEvent screen point (convert top-left CG to bottom-left AppKit)
        if let reticlePanel, next.active, let mainScreen = NSScreen.screens.first {
            let appKitY = mainScreen.frame.height - next.screenPoint.y
            let size: CGFloat = 52
            reticlePanel.setFrame(
                NSRect(x: next.screenPoint.x - size / 2, y: appKitY - size / 2, width: size, height: size),
                display: true
            )
            if !reticlePanel.isVisible { reticlePanel.orderFrontRegardless() }
        } else {
            reticlePanel?.orderOut(nil)
        }
    }

    func hide() {
        reticlePanel?.orderOut(nil)
        hudPanel?.orderOut(nil)
    }

    private func ensurePanels() {
        if reticlePanel == nil {
            let view = EventForwardingHostingView(rootView: AirReticleView(overlay: self))
            let panel = OverlayPanel(content: view, frame: CGRect(x: 0, y: 0, width: 52, height: 52))
            panel.ignoresMouseEvents = true
            panel.level = .statusBar
            reticlePanel = panel
        }
        if hudPanel == nil {
            let view = EventForwardingHostingView(rootView: AirHUDChipView(overlay: self))
            let panel = OverlayPanel(content: view, frame: CGRect(x: 0, y: 0, width: 340, height: 48))
            panel.level = .statusBar
            hudPanel = panel
        }
    }
}

private struct AirReticleView: View {
    @ObservedObject var overlay: AirControlOverlay

    private var color: Color {
        switch overlay.snapshot.mode {
        case .scrolling: .cyan
        case .rightClick: .purple
        case .dragging: .yellow
        default: Color(red: 0.46, green: 0.98, blue: 0.86)
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(color.opacity(0.85), lineWidth: overlay.snapshot.mode == .pinchClick || overlay.snapshot.mode == .dragging ? 3.5 : 2)
                .frame(width: overlay.snapshot.mode == .pinchClick ? 26 : 36,
                       height: overlay.snapshot.mode == .pinchClick ? 26 : 36)
            if overlay.snapshot.mode == .scrolling {
                Image(systemName: "arrow.up.and.down")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(color)
            } else if overlay.snapshot.mode == .pinchClick || overlay.snapshot.mode == .dragging {
                Circle().fill(color).frame(width: 12, height: 12)
            } else {
                Circle().fill(color.opacity(0.9)).frame(width: 5, height: 5)
            }
        }
        .shadow(color: color.opacity(0.6), radius: 6)
        .animation(.easeOut(duration: 0.08), value: overlay.snapshot.mode)
    }
}

private struct AirHUDChipView: View {
    @ObservedObject var overlay: AirControlOverlay

    var body: some View {
        HStack(spacing: 10) {
            Button(action: overlay.onOpenChristmas) {
                HStack(spacing: 8) {
                    ZStack {
                        Circle().stroke(.white.opacity(0.18), lineWidth: 2.5)
                        if overlay.returnProgress > 0 {
                            Circle().trim(from: 0, to: overlay.returnProgress)
                                .stroke(.mint, lineWidth: 2.5)
                                .rotationEffect(.degrees(-90))
                        }
                        Image(systemName: iconName)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.mint)
                    }
                    .frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(overlay.returnProgress > 0 ? "Returning to Christmas…" : "Air Control · \(overlay.snapshot.mode.rawValue)")
                            .font(.caption.weight(.bold))
                        Text(overlay.snapshot.accessibilityGranted ? "Pinch click/drag · 2-finger scroll · Open hand home" : "Accessibility needed for clicks & scroll")
                            .font(.caption2).foregroundStyle(.white.opacity(0.75))
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            if !overlay.snapshot.accessibilityGranted {
                Button("Enable") { overlay.onRequestAccessibility() }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
            }
            Button(action: overlay.onStop) {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .help("Emergency stop (⇧⌘⎋)")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(red: 0.04, green: 0.09, blue: 0.14).opacity(0.95), in: Capsule())
        .overlay(Capsule().stroke(overlay.snapshot.accessibilityGranted ? Color.mint.opacity(0.55) : Color.orange.opacity(0.8), lineWidth: 1.2))
    }

    private var iconName: String {
        switch overlay.snapshot.mode {
        case .scrolling: "arrow.up.and.down"
        case .dragging: "hand.pinch.fill"
        case .pinchClick: "cursorarrow.click"
        case .rightClick: "cursorarrow.click.2"
        default: "hand.point.up.left.fill"
        }
    }
}
