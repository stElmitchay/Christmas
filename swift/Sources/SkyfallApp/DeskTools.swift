import SwiftUI

struct PageSwipe {
    private var origin: (point: CGPoint, time: Double)?
    private var last = 0.0
    private(set) var direction = 1
    private var cooldown = 0.0

    mutating func accept(center: CGPoint?, time: Double) -> Bool {
        guard time >= cooldown else { return false }
        if time - last > 0.16 { origin = nil }
        guard let center else { return false }
        last = time
        if let origin, time - origin.time < 0.65, abs(center.y - origin.point.y) < 0.18 {
            let crossesCenter = (center.x - 0.5) * (origin.point.x - 0.5) <= 0
            guard crossesCenter, abs(center.x - origin.point.x) >= 0.33 else { return false }
            direction = center.x < origin.point.x ? 1 : -1
            self.origin = nil
            cooldown = time + 1
            return true
        }
        origin = (center, time)
        return false
    }
}

enum DeskTool: String {
    case focus = "Focus", rest = "Break", overlay = "Hand map", shield = "Ghost Shield"

    var symbol: String {
        switch self {
        case .focus: "timer"
        case .rest: "cup.and.saucer.fill"
        case .overlay: "hand.draw.fill"
        case .shield: "shield.lefthalf.filled"
        }
    }
}

@MainActor
final class DisplayVeil: NSObject {
    private var covers: [OverlayPanel] = []
    var active: Bool { !covers.isEmpty }
    var didRestore: () -> Void = {}

    func cover() {
        guard !active else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        refresh()
    }

    @objc private func refresh() {
        guard !NSScreen.screens.isEmpty else { return }
        let previous = covers
        covers = NSScreen.screens.map { screen in
            let root = VeilView { [weak self] in self?.restore() }
            let panel = OverlayPanel(content: EventForwardingHostingView(rootView: root), frame: screen.frame)
            panel.backgroundColor = .black
            panel.isOpaque = true
            panel.level = .screenSaver
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            return panel
        }
        previous.forEach { $0.orderOut(nil) }
    }

    func restore() {
        NotificationCenter.default.removeObserver(self)
        covers.forEach { $0.orderOut(nil) }
        covers = []
        didRestore()
    }
}

private struct VeilView: View {
    let restore: () -> Void
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "shield.lefthalf.filled").font(.system(size: 52)).foregroundStyle(.mint)
            Text("Ghost Shield").font(.largeTitle.bold())
            Text("Displays covered  ·  Mac remains unlocked").foregroundStyle(.secondary)
            Button("Restore displays", action: restore).controlSize(.large).buttonStyle(.borderedProminent).tint(.teal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.02, green: 0.05, blue: 0.08))
        .preferredColorScheme(.dark)
    }
}
