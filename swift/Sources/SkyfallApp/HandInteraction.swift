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
    private var last = 0.0
    private var nav: (origin: CGPoint, start: Double)?
    private var navFired = false
    private var navCount = 0
    private var lastNav = -Double.infinity
    private var scrollPoint: CGPoint?
    private var velocity = CGPoint.zero
    private var coastUntil = 0.0
    private var returning = ReturnGesture()

    mutating func reset() {
        let threshold = close
        self = HandInteraction()
        close = threshold
    }

    mutating func read(_ frame: HandFrame) -> Intent {
        let now = frame.timestamp
        let dt = max(0.01, min(0.08, now - last))
        last = now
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
            scrollPoint = nil
            coastUntil = 0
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
            coastUntil = 0
            nav = nil
            armed = false
            return .recall(returning.update(center, at: now))
        }
        returning = ReturnGesture()
        if let anchor = frame.threeFingerNavAnchor {
            armed = false
            scrollPoint = nil
            coastUntil = 0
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
           (middle ?? 0) > 0.10 {
            if scrollPoint != nil && hypot(velocity.x, velocity.y) > 0.08 { armed = false }
            defer { scrollPoint = anchor }
            guard let old = scrollPoint else {
                velocity = .zero
                return .scroll(.zero)
            }
            let dx = anchor.x - old.x, dy = anchor.y - old.y
            let alpha = 1 - exp(-dt * 25)
            velocity.x += alpha * (dx / dt - velocity.x)
            velocity.y += alpha * (dy / dt - velocity.y)
            coastUntil = now + 0.24
            return .scroll(scrollStep(dt))
        }
        scrollPoint = nil
        guard let left, let tip = frame.stableCursorPoint else { return .idle }
        if left < release || (right ?? 1) < release {
            coastUntil = 0
            return .freeze
        }
        guard let index = frame.tip, let pip = frame.points[.indexPIP], pip.y - index.y > 0.02 else {
            armed = false
            return .idle
        }
        if now < coastUntil && hypot(velocity.x, velocity.y) > 0.09 {
            let decay = exp(-dt * 14)
            velocity.x *= decay
            velocity.y *= decay
            return .scroll(scrollStep(dt))
        }
        lastAim = now
        armed = true
        return .aim(tip)
    }

    private func scrollStep(_ dt: Double) -> CGPoint {
        let x = abs(velocity.x), y = abs(velocity.y)
        return CGPoint(x: x > max(0.09, y * 0.65) ? velocity.x * dt : 0,
                       y: y > max(0.055, x * 0.5) ? velocity.y * dt : 0)
    }
}

@MainActor
final class DesktopInput {
    let poster: AirInputPosting
    var useBallisticRelative = true
    private var x = OneEuroScalarFilter(minCutoff: 2.5, beta: 0.025)
    private var y = OneEuroScalarFilter(minCutoff: 2.5, beta: 0.025)
    private var previous: CGPoint?
    private var position = CGPoint.zero
    private var remainder = CGPoint.zero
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
        remainder = .zero
        priorClick = -.infinity
    }

    func send(_ action: HandInteraction.Intent, at time: Double, bounds: CGRect) -> String {
        guard poster.isTrusted else { reset(); return "Permission needed" }
        let cursor = poster.currentSystemCursor ?? position
        switch action {
        case .aim(let point), .drag(let point):
            let drag = action == .drag(point)
            guard drag == held else { return "" }
            if drag != dragging { previous = nil }
            dragging = drag
            if previous == nil {
                position = cursor
                x.reset()
                y.reset()
            }
            let filtered = CGPoint(x: x.filter(point.x * 640, at: time) / 640,
                                   y: y.filter(point.y * 480, at: time) / 480)
            defer { previous = filtered }
            if useBallisticRelative || drag {
                guard let old = previous else { return "" }
                let dx = filtered.x - old.x, dy = filtered.y - old.y
                let magnitude = hypot(dx, dy)
                guard magnitude > 0.0008 else { return "" }
                let gain = 0.78 + 1.85 * min(1, magnitude / 0.026)
                position.x += dx * bounds.width * gain
                position.y += dy * bounds.height * gain
            } else {
                position.x = bounds.minX + (filtered.x - 0.16) * bounds.width / 0.68
                position.y = bounds.minY + (filtered.y - 0.20) * bounds.height / 0.60
            }
            position.x = max(bounds.minX, min(bounds.maxX - 1, position.x))
            position.y = max(bounds.minY, min(bounds.maxY - 1, position.y))
            if drag { poster.leftDragged(to: position) }
            else { poster.moveCursor(to: position) }
            return drag ? "Drag" : "Move"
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
            remainder.x += delta.x * bounds.width * 1.05
            remainder.y += delta.y * bounds.height * 1.35
            let dx = Int32(max(-120, min(120, remainder.x)))
            let dy = Int32(max(-120, min(120, remainder.y)))
            remainder.x -= remainder.x.rounded(.towardZero)
            remainder.y -= remainder.y.rounded(.towardZero)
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

    func refreshReleaseDeadline() {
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
