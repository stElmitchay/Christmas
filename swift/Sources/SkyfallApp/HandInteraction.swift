import AppKit
import Vision

extension HandFrame {
    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot((a.x - b.x) * CGFloat(image.width), (a.y - b.y) * CGFloat(image.height))
    }

    func pinchRatio(recentPalm: CGFloat?) -> CGFloat? {
        guard let tip, let thumb = points[.thumbTip] else { return nil }
        guard let scale = palmScale ?? recentPalm, scale > 10 else { return nil }
        return distance(thumb, tip) / scale
    }

    func middlePinchRatio(recentPalm: CGFloat?) -> CGFloat? {
        guard let mid = points[.middleTip], let thumb = points[.thumbTip] else { return nil }
        guard let scale = palmScale ?? recentPalm, scale > 10 else { return nil }
        return distance(thumb, mid) / scale
    }

    /// Two-finger scroll pose: index + middle extended upward, ring + little curled down.
    var twoFingerScrollAnchor: CGPoint? {
        guard let iTip = points[.indexTip], let iPIP = points[.indexPIP],
              let mTip = points[.middleTip], let mPIP = points[.middlePIP],
              let rTip = points[.ringTip], let rPIP = points[.ringPIP] else { return nil }
        let indexUp = (iPIP.y - iTip.y) > 0.026
        let middleUp = (mPIP.y - mTip.y) > 0.026
        let ringCurled = rTip.y >= rPIP.y - 0.012
        let littleCurled: Bool
        if let lTip = points[.littleTip], let lPIP = points[.littlePIP] {
            littleCurled = lTip.y >= lPIP.y - 0.012
        } else {
            littleCurled = true
        }
        guard indexUp, middleUp, ringCurled, littleCurled else { return nil }
        let fingerGap = hypot(iTip.x - mTip.x, iTip.y - mTip.y)
        guard fingerGap < 0.14 else { return nil }
        return CGPoint(x: (iTip.x + mTip.x) * 0.5, y: (iTip.y + mTip.y) * 0.5)
    }

    /// Project along the palm so a tilted wrist can still swipe horizontally.
    func extensionAlongPalm(_ tip: Joint, _ pip: Joint) -> Double? {
        guard let wrist = points[.wrist], let base = points[.middleMCP],
              let end = points[tip], let joint = points[pip] else { return nil }
        let w = Double(image.width), h = Double(image.height)
        let x = (base.x - wrist.x) * w, y = (base.y - wrist.y) * h
        guard x*x + y*y > 400 else { return nil }
        return ((end.x - joint.x) * w * x + (end.y - joint.y) * h * y) / (x*x + y*y)
    }

    var threeFingerNavAnchor: CGPoint? {
        guard let index = extensionAlongPalm(.indexTip, .indexPIP), index > 0.07,
              let middle = extensionAlongPalm(.middleTip, .middlePIP), middle > 0.07,
              let ring = extensionAlongPalm(.ringTip, .ringPIP), ring > 0.05,
              let little = extensionAlongPalm(.littleTip, .littlePIP), little < 0.23, ring > little + 0.035,
              let a = tip, let b = points[.middleTip], let c = points[.ringTip] else { return nil }
        return CGPoint(x: (a.x+b.x+c.x)/3, y: (a.y+b.y+c.y)/3)
    }

    // Require a wide, upright hand. A pointing finger or a closing pinch cannot recall the window.
    var openHandCenter: CGPoint? {
        let fingers: [(Joint, Joint)] = [
            (.indexTip, .indexPIP), (.middleTip, .middlePIP),
            (.ringTip, .ringPIP), (.littleTip, .littlePIP)
        ]
        guard let index = points[.indexTip], let little = points[.littleTip],
              let thumb = points[.thumbTip], let middle = points[.middleTip] else { return nil }
        let span = abs(index.x - little.x)
        guard span > 0.08, hypot(index.x - thumb.x, index.y - thumb.y) > max(0.075, span * 0.6),
              fingers.allSatisfy({ pair in
                  guard let tip = points[pair.0], let pip = points[pair.1] else { return false }
                  return pip.y - tip.y > 0.024
              }) else { return nil }
        return middle
    }
}

struct ReturnGesture {
    private var anchor: CGPoint?
    private var start = 0.0
    private var last = 0.0

    mutating func update(_ center: CGPoint?, at time: Double) -> Double {
        if time - last > 0.16 || time <= last { anchor = nil }
        guard let center else { return 0 }
        if let anchor, hypot(anchor.x - center.x, anchor.y - center.y) > 0.12 {
            self.anchor = nil
        }
        if anchor == nil {
            anchor = center
            start = time
        }
        last = time
        return min(1, (time - start) / 0.72)
    }
}

/// Produces intentions only. The workspace decides whether to route them to cards, macOS or preview.
struct HandInteraction {
    enum Intent: Equatable {
        case idle, aim(CGPoint), freeze, press, hold, drag(CGPoint), release, rightClick
        case scroll(CGPoint), navigate(MacShortcutAction?), recall(Double)
    }

    var close = 0.19
    private var release: Double { close + 0.115 }
    private var armed = false
    private(set) var pressed = false
    private var lastAim = -Double.infinity
    private var dragging = false
    private var pressAnchor = CGPoint.zero
    private var candidate: Bool?
    private var since = 0.0
    private var nav: (origin: CGPoint, start: Double)?
    private var navFired = false
    private var navCount = 0
    private var lastNav = -Double.infinity
    private var scrollPoint: CGPoint?
    private var lastScroll = -Double.infinity
    private var returning = ReturnGesture()

    mutating func reset() {
        let threshold = close
        self = HandInteraction()
        close = threshold
    }

    mutating func read(_ frame: HandFrame) -> Intent {
        let now = frame.timestamp
        let left = frame.pinchRatio(recentPalm: nil)
        let right = frame.middlePinchRatio(recentPalm: nil)
        guard let wrist = frame.points[.wrist] else { return .idle }

        if pressed {
            guard let left else { return .hold }
            if left >= release {
                pressed = false
                dragging = false
                armed = true
                return .release
            }
            if now - since > 0.16 && hypot(wrist.x - pressAnchor.x, wrist.y - pressAnchor.y) > 0.018 {
                dragging = true
            }
            return dragging ? .drag(wrist) : .hold
        }

        if now - lastAim > 0.7 { armed = false }
        let middle = frame.extensionAlongPalm(.middleTip, .middlePIP)
        let ring = frame.extensionAlongPalm(.ringTip, .ringPIP)
        let middleClosed = (right ?? 1) <= close && (left ?? 0) > (right ?? 1) + 0.06
            && (ring ?? 1) < 0.03
        let indexClosed = (left ?? 1) <= close && (right ?? 0) > (left ?? 1) + 0.16
            && (middle ?? 1) < 0.02 && (ring ?? 1) < 0.03
        if (indexClosed || middleClosed) && frame.threeFingerNavAnchor == nil && now - lastNav > 0.18 {
            if indexClosed && now - lastScroll < 0.20 { armed = false }
            scrollPoint = nil
            nav = nil
            returning = ReturnGesture()
            guard armed else { return .freeze }
            if candidate != middleClosed {
                candidate = middleClosed
                since = now
                return .freeze
            }
            guard now - since >= 0.028 else { return .freeze }
            candidate = nil
            armed = false
            if middleClosed { return .rightClick }
            pressed = true
            pressAnchor = wrist
            since = now
            return .press
        }
        candidate = nil
        if let center = frame.openHandCenter, frame.threeFingerNavAnchor == nil {
            if now - lastNav > 0.18 { navFired = false }
            scrollPoint = nil
            nav = nil
            armed = false
            return .recall(returning.update(center, at: now))
        }
        returning = ReturnGesture()
        if let anchor = frame.threeFingerNavAnchor {
            armed = false
            scrollPoint = nil
            if now - lastNav > 0.115 { nav = nil }
            lastNav = now
            if navFired { return .navigate(nil) }
            guard let start = nav, now - start.start < 0.75 else {
                nav = (anchor, now)
                navCount = 1
                return .navigate(nil)
            }
            navCount += 1
            let dx = anchor.x - start.origin.x
            let dy = anchor.y - start.origin.y
            guard navCount >= 3, max(abs(dx), abs(dy)) > 0.105, now - start.start >= 0.055,
                  max(abs(dx), abs(dy)) > 1.3 * min(abs(dx), abs(dy)) else { return .navigate(nil) }
            navFired = true
            if abs(dx) > abs(dy) { return .navigate(dx < 0 ? .desktopRight : .desktopLeft) }
            return .navigate(dy < 0 ? .missionControl : .appExpose)
        }
        if now - lastNav < 0.18 { return .navigate(nil) }
        nav = nil
        navFired = false

        if let anchor = frame.twoFingerScrollAnchor, (right ?? 1) > close + 0.16,
           (middle ?? 0) > 0.10 || now - lastScroll < 0.10 {
            defer { scrollPoint = anchor }
            guard let old = scrollPoint else { return .scroll(.zero) }
            let dx = anchor.x - old.x, dy = anchor.y - old.y
            if hypot(dx, dy) > 0.006 { lastScroll = now }
            return .scroll(CGPoint(x: abs(dx) > 0.005 ? dx : 0, y: abs(dy) > 0.0035 ? dy : 0))
        }
        scrollPoint = nil
        guard let tip = frame.tip else { return .idle }
        if let left, left < release || (right ?? 1) < release { return .freeze }
        guard let pip = frame.points[.indexPIP], pip.y - tip.y > 0.02 else {
            armed = false
            return .idle
        }
        lastAim = now
        armed = true
        return .aim(tip)
    }

}

@MainActor
final class DesktopInput {
    let poster: AirInputPosting
    private var x = OneEuroScalarFilter(minCutoff: 1.7, beta: 0.09)
    private var y = OneEuroScalarFilter(minCutoff: 1.7, beta: 0.09)
    private var previous: CGPoint?
    private var position = CGPoint.zero
    private var held = false
    private var clickCount: Int64 = 1
    private var priorClick = -Double.infinity
    private var priorPosition = CGPoint.zero
    private var expiry: Task<Void, Never>?
    private var dragging = false

    init(poster: AirInputPosting = SystemAirInputPoster()) { self.poster = poster }

    func reset() {
        expiry?.cancel()
        if held { poster.leftUp(at: position, clickCount: clickCount) }
        held = false
        dragging = false
        previous = nil
        x.reset()
        y.reset()
        priorClick = -.infinity
    }

    func send(_ action: HandInteraction.Intent, at time: Double, bounds: CGRect) -> String {
        guard poster.isTrusted else { reset(); return "Permission needed" }
        defer { refreshReleaseDeadline() }
        let cursor = poster.currentSystemCursor ?? position
        switch action {
        case .aim(let point):
            guard !held else { return "" }
            // Restore the absolute fingertip mapping from 738a38a. A dropped frame
            // no longer changes the origin or multiplies the next movement.
            let nx = max(0, min(1, (point.x - 0.14) / 0.72))
            let ny = max(0, min(1, (point.y - 0.16) / 0.68))
            let next = CGPoint(x: x.filter(bounds.minX + nx * (bounds.width - 1), at: time),
                               y: y.filter(bounds.minY + ny * (bounds.height - 1), at: time))
            if hypot(next.x - cursor.x, next.y - cursor.y) < 2 { return "" }
            position = next
            poster.moveCursor(to: position)
            return "Move"
        case .drag(let wrist):
            guard held else { return "" }
            defer { previous = wrist }
            guard let previous else { return "" }
            dragging = true
            position.x = min(bounds.maxX - 1, max(bounds.minX, position.x + (wrist.x - previous.x) * bounds.width / 0.72))
            position.y = min(bounds.maxY - 1, max(bounds.minY, position.y + (wrist.y - previous.y) * bounds.height / 0.68))
            poster.leftDragged(to: position)
            return "Drag"
        case .press:
            guard !held else { return "" }
            position = cursor
            clickCount = time - priorClick < NSEvent.doubleClickInterval &&
                hypot(position.x - priorPosition.x, position.y - priorPosition.y) < 5 ? 2 : 1
            poster.leftDown(at: position, clickCount: clickCount)
            held = true
            previous = nil
            return "Down"
        case .release:
            guard held else { return "" }
            poster.leftUp(at: position, clickCount: clickCount)
            held = false
            priorClick = dragging || clickCount == 2 ? -.infinity : time
            priorPosition = position
            previous = nil
            dragging = false
            return "Up"
        case .hold: return ""
        case .rightClick:
            previous = nil
            poster.rightClick(at: cursor)
            return "Right click"
        case .scroll(let delta):
            previous = nil
            let dx = Int32(max(-120, min(120, (delta.x * bounds.width * 1.1).rounded())))
            let dy = Int32(max(-120, min(120, (delta.y * bounds.height * 1.45).rounded())))
            guard dx != 0 || dy != 0 else { return "" }
            poster.scroll(dx: dx, dy: dy, at: cursor)
            return "Scroll"
        case .navigate(let shortcut):
            previous = nil
            guard let shortcut else { return "" }
            poster.postShortcut(shortcut)
            return shortcut.rawValue
        default:
            previous = nil
            return ""
        }
    }

    private func refreshReleaseDeadline() {
        guard held else { return }
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { self?.reset() }
        }
    }
}

extension HandInteraction.Intent {
    var mode: AirGestureMode {
        switch self {
        case .aim, .freeze: .pointing
        case .press, .release, .hold: .pinchClick
        case .drag: .dragging
        case .scroll: .scrolling
        case .rightClick: .rightClick
        case .navigate: .spaceNav
        case .recall: .returning
        case .idle: .idle
        }
    }
}
