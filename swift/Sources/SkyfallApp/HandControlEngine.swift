import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SwiftUI
import Vision

// MARK: - Gesture modes, macOS shortcuts & input abstraction

enum AirGestureMode: String, Sendable, Equatable {
    case idle = "Ready"
    case pointing = "Point"
    case pinchClick = "Click"
    case dragging = "Drag"
    case scrolling = "2-Finger Scroll"
    case spaceNav = "Swipe"
    case rightClick = "Right Click"
    case returning = "Open palm"
}

enum MacShortcutAction: String, Sendable, Equatable, CaseIterable, Identifiable {
    case desktopLeft = "Desktop Left"
    case desktopRight = "Desktop Right"
    case missionControl = "Mission Control"
    case appExpose = "App Windows"
    case nextApp = "Switch App"
    case browserBack = "Back"
    case browserForward = "Forward"
    case nextTab = "Next Tab"
    case prevTab = "Prev Tab"
    case undo = "Undo"
    case spotlight = "Spotlight"
    case lockScreen = "Lock Mac"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .desktopLeft: "arrow.left.square.fill"
        case .desktopRight: "arrow.right.square.fill"
        case .missionControl: "squares.leading.rectangle"
        case .appExpose: "rectangle.stack.fill"
        case .nextApp: "arrow.triangle.2.circlepath"
        case .browserBack: "chevron.left.circle.fill"
        case .browserForward: "chevron.right.circle.fill"
        case .nextTab: "arrow.right.to.line"
        case .prevTab: "arrow.left.to.line"
        case .undo: "arrow.uturn.backward.circle.fill"
        case .spotlight: "magnifyingglass.circle.fill"
        case .lockScreen: "lock.fill"
        }
    }

    var keySpec: (keyCode: CGKeyCode, flags: CGEventFlags) {
        switch self {
        case .desktopLeft: (123, .maskControl)
        case .desktopRight: (124, .maskControl)
        case .missionControl: (126, .maskControl)
        case .appExpose: (125, .maskControl)
        case .nextApp: (48, .maskCommand)
        case .browserBack: (33, .maskCommand)
        case .browserForward: (30, .maskCommand)
        case .nextTab: (48, .maskControl)
        case .prevTab: (48, [.maskControl, .maskShift])
        case .undo: (6, .maskCommand)
        case .spotlight: (49, .maskCommand)
        case .lockScreen: (12, [.maskControl, .maskCommand])
        }
    }
}

struct AirControlSnapshot: Sendable, Equatable {
    var mode: AirGestureMode = .idle
    var screenPoint: CGPoint = .zero
    var pinchProgress: Double = 0
    var active: Bool = false
    var accessibilityGranted: Bool = false
    var lastAction: String = ""
}

/// Posting seam so synthetic replay tests never move the real mouse cursor or fire real shortcuts.
protocol AirInputPosting: AnyObject {
    var isTrusted: Bool { get }
    var currentSystemCursor: CGPoint? { get }
    func moveCursor(to point: CGPoint)
    func leftDown(at point: CGPoint, clickCount: Int64)
    func leftDragged(to point: CGPoint)
    func leftUp(at point: CGPoint, clickCount: Int64)
    func rightClick(at point: CGPoint)
    func scroll(dx: Int32, dy: Int32, at point: CGPoint)
    func postShortcut(_ action: MacShortcutAction)
}

/// Real macOS CGEvent poster tagged with Skyfall's event tag (`0x534B5946`).
final class SystemAirInputPoster: AirInputPosting {
    private static let eventTag: Int64 = 0x534B5946
    private let source = CGEventSource(stateID: .combinedSessionState)

    var isTrusted: Bool {
        AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    var currentSystemCursor: CGPoint? {
        CGEvent(source: nil)?.location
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

    func postShortcut(_ action: MacShortcutAction) {
        let spec = action.keySpec
        let down = CGEvent(keyboardEventSource: source, virtualKey: spec.keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: spec.keyCode, keyDown: false)
        down?.flags = spec.flags
        up?.flags = spec.flags
        tag(down)
        tag(up)
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

// MARK: - One-Euro adaptive low-pass filter

struct OneEuroScalarFilter: Sendable {
    let minCutoff: Double
    let beta: Double
    let dCutoff: Double

    private var lastValue: Double?
    private var lastDeriv: Double = 0
    private var lastTime: Double?

    init(minCutoff: Double = 0.8, beta: Double = 0.025, dCutoff: Double = 1.0) {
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

// MARK: - Floating Reticle & Slim Auto-Hiding Top Pill

@MainActor
final class AirControlOverlay: ObservableObject {
    @Published private(set) var snapshot = AirControlSnapshot()
    @Published private(set) var returnProgress: Double = 0

    private var reticlePanel: OverlayPanel?
    private var hudPanel: OverlayPanel?

    var onDesktop: (MacShortcutAction) -> Void = { _ in }
    var onOpenChristmas: () -> Void = {}
    var onRequestAccessibility: () -> Void = {}
    var onStop: () -> Void = {}

    func update(_ next: AirControlSnapshot, returnProgress: Double, showOutsideApp: Bool) {
        snapshot = next
        self.returnProgress = returnProgress
        // Auto-hide floating chrome when hand is away (unless Accessibility banner is needed or returning)
        let shouldShowHUD = showOutsideApp && (next.active || returnProgress > 0 || !next.accessibilityGranted)
        guard shouldShowHUD else {
            hide()
            return
        }
        ensurePanels()

        if let hudPanel, let area = NSScreen.main?.visibleFrame {
            let w: CGFloat = next.accessibilityGranted ? 326 : 330
            hudPanel.setFrame(NSRect(x: area.midX - w / 2, y: area.maxY - 38, width: w, height: 32), display: true)
            if !hudPanel.isVisible { hudPanel.orderFrontRegardless() }
        }

        if let reticlePanel, next.active, let mainScreen = NSScreen.screens.first {
            let appKitY = mainScreen.frame.height - next.screenPoint.y
            let size: CGFloat = 48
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
            let panel = OverlayPanel(content: view, frame: CGRect(x: 0, y: 0, width: 48, height: 48))
            panel.ignoresMouseEvents = true
            panel.level = .statusBar
            reticlePanel = panel
        }
        if hudPanel == nil {
            let view = EventForwardingHostingView(rootView: AirHUDChipView(overlay: self))
            let panel = OverlayPanel(content: view, frame: CGRect(x: 0, y: 0, width: 240, height: 32))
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
        case .spaceNav: .indigo
        case .rightClick: .purple
        case .dragging: .yellow
        default: Color(red: 0.46, green: 0.98, blue: 0.86)
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(color.opacity(0.85), lineWidth: overlay.snapshot.mode == .pinchClick || overlay.snapshot.mode == .dragging ? 3.5 : 2)
                .frame(width: overlay.snapshot.mode == .pinchClick ? 24 : 34,
                       height: overlay.snapshot.mode == .pinchClick ? 24 : 34)
            if overlay.snapshot.mode == .scrolling {
                Image(systemName: "arrow.up.and.down")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(color)
            } else if overlay.snapshot.mode == .spaceNav {
                Image(systemName: "rectangle.3.group")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(color)
            } else if overlay.snapshot.mode == .pinchClick || overlay.snapshot.mode == .dragging {
                Circle().fill(color).frame(width: 11, height: 11)
            } else {
                Circle().fill(color.opacity(0.9)).frame(width: 4, height: 4)
            }
        }
        .shadow(color: color.opacity(0.55), radius: 5)
        .animation(.easeOut(duration: 0.08), value: overlay.snapshot.mode)
    }
}

private struct AirHUDChipView: View {
    @ObservedObject var overlay: AirControlOverlay

    var body: some View {
        HStack(spacing: 8) {
            Button(action: overlay.onOpenChristmas) {
                HStack(spacing: 6) {
                    ZStack {
                        Circle().stroke(.white.opacity(0.18), lineWidth: 2)
                        if overlay.returnProgress > 0 {
                            Circle().trim(from: 0, to: overlay.returnProgress)
                                .stroke(.mint, lineWidth: 2)
                                .rotationEffect(.degrees(-90))
                        }
                        Image(systemName: iconName)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.mint)
                    }
                    .frame(width: 20, height: 20)
                    Text(overlay.returnProgress > 0 ? "Returning…" : (overlay.snapshot.lastAction.isEmpty ? "Christmas · \(overlay.snapshot.mode.rawValue)" : overlay.snapshot.lastAction))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 2)

            if overlay.snapshot.accessibilityGranted {
                ForEach([MacShortcutAction.desktopLeft, .desktopRight]) { action in
                    Button { overlay.onDesktop(action) } label: {
                        Image(systemName: action == .desktopLeft ? "chevron.left" : "chevron.right")
                            .frame(width: 30, height: 24)
                            .background(.white.opacity(0.10), in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(action.rawValue)
                    .accessibilityLabel(action.rawValue)
                }
            } else {
                Button("Enable") { overlay.onRequestAccessibility() }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.mini)
            }
            Button(action: overlay.onStop) {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .help("Emergency stop (⇧⌘⎋)")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color(red: 0.04, green: 0.09, blue: 0.14).opacity(0.92), in: Capsule())
        .overlay(Capsule().stroke(overlay.snapshot.accessibilityGranted ? Color.mint.opacity(0.45) : Color.orange.opacity(0.8), lineWidth: 1))
    }

    private var iconName: String {
        switch overlay.snapshot.mode {
        case .scrolling: "arrow.up.and.down"
        case .spaceNav: "rectangle.3.group"
        case .dragging: "hand.pinch.fill"
        case .pinchClick: "cursorarrow.click"
        case .rightClick: "cursorarrow.click.2"
        default: "hand.point.up.left.fill"
        }
    }
}
