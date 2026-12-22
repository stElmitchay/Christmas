import SwiftUI
import Vision

extension HandFrame {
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

@MainActor
final class ReturnBeacon: ObservableObject {
    @Published private(set) var progress = 0.0
    private var detector = ReturnGesture()
    private var panel: OverlayPanel?
    var recall: () -> Void = {}
    var stop: () -> Void = {}

    func hide() {
        if panel?.isVisible == true { panel?.orderOut(nil) }
        detector = ReturnGesture()
        if progress != 0 { progress = 0 }
    }

    func observe(_ frame: HandFrame, screen: NSScreen?) {
        if panel == nil {
            let content = EventForwardingHostingView(rootView: ReturnBadge(beacon: self))
            panel = OverlayPanel(content: content, frame: CGRect(x: 0, y: 0, width: 284, height: 68))
        }
        if let panel, !panel.isVisible, let area = (screen ?? NSScreen.main)?.visibleFrame {
            panel.setFrameTopLeftPoint(CGPoint(x: area.midX - 142, y: area.maxY - 8))
            panel.orderFrontRegardless()
        }
        let next = detector.update(frame.openHandCenter, at: frame.timestamp)
        if next != progress { progress = next }
        if progress >= 1 { recall() }
    }
}

private struct ReturnBadge: View {
    @ObservedObject var beacon: ReturnBeacon

    var body: some View {
        HStack(spacing: 12) {
            Button(action: beacon.recall) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().stroke(.white.opacity(0.16), lineWidth: 3)
                        Circle().trim(from: 0, to: beacon.progress).stroke(.mint, lineWidth: 3)
                            .rotationEffect(.degrees(-90))
                        Image(systemName: "hand.raised.fill").foregroundStyle(.mint)
                    }.frame(width: 34, height: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Christmas").font(.headline)
                        Text(beacon.progress > 0 ? "Hold steady…" : "Hold open hand to return")
                            .font(.caption).foregroundStyle(.white.opacity(0.8))
                    }.frame(width: 148, alignment: .leading)
                }
            }.buttonStyle(.plain)
            Button(action: beacon.stop) {
                Image(systemName: "video.slash.fill").padding(6)
            }.buttonStyle(.plain).help("Stop camera")
        }
        .foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 10)
        .background(Color(red: 0.04, green: 0.09, blue: 0.13).opacity(0.96), in: Capsule())
        .overlay(Capsule().stroke(.mint.opacity(0.5)))
    }
}
