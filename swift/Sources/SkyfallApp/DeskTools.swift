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
    private(set) var mode: EvidenceMode = .live
    private(set) var reason: String = "Manual Ghost Shield"
    private(set) var leadTime: Double?
    private(set) var connectedScreenCount = 0
    private(set) var coveredScreenCount = 0

    var active: Bool { !covers.isEmpty }
    var coverageComplete: Bool { connectedScreenCount > 0 && coveredScreenCount >= connectedScreenCount }
    var didRestore: () -> Void = {}
    var onCoverageChange: ((Int, Int) -> Void)?

    func cover(mode: EvidenceMode = .live, reason: String = "Manual Ghost Shield", leadTime: Double? = nil) {
        self.mode = mode
        self.reason = reason
        self.leadTime = leadTime
        guard !active else {
            refresh()
            return
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refresh),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        refresh()
    }

    @objc private func refresh() {
        let screens = NSScreen.screens
        connectedScreenCount = screens.count
        guard !screens.isEmpty else {
            coveredScreenCount = 0
            onCoverageChange?(0, 0)
            return
        }
        let previous = covers
        let complete = screens.count > 0
        covers = screens.map { screen in
            let root = VeilView(
                mode: mode,
                reason: reason,
                leadTime: leadTime,
                screenCount: screens.count,
                coverageComplete: complete,
                restore: { [weak self] in self?.restore() }
            )
            let panel = OverlayPanel(content: EventForwardingHostingView(rootView: root), frame: screen.frame)
            panel.backgroundColor = .black
            panel.isOpaque = true
            panel.level = .screenSaver
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            return panel
        }
        coveredScreenCount = covers.count
        previous.forEach { $0.orderOut(nil) }
        onCoverageChange?(connectedScreenCount, coveredScreenCount)
    }

    func restore() {
        guard active else { return }
        NotificationCenter.default.removeObserver(self)
        covers.forEach { $0.orderOut(nil) }
        covers = []
        coveredScreenCount = 0
        didRestore()
    }
}

private struct VeilView: View {
    let mode: EvidenceMode
    let reason: String
    let leadTime: Double?
    let screenCount: Int
    let coverageComplete: Bool
    let restore: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text(mode.rawValue)
                .font(.caption.monospaced().weight(.bold))
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(.mint.opacity(0.16), in: Capsule())
                .foregroundStyle(.mint)
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 52))
                .foregroundStyle(.mint)
            Text("Ghost Shield").font(.largeTitle.bold())
            Text(reason).font(.title3).foregroundStyle(.primary)
            if let leadTime {
                Text(String(format: "Predicted lead time: %.1f s before desk entry", leadTime))
                    .font(.callout.monospaced())
                    .foregroundStyle(.mint)
            }
            Text(coverageComplete
                 ? "Covering \(screenCount) connected display\(screenCount == 1 ? "" : "s") · Mac remains unlocked · Screen capture suppressed"
                 : "Coverage incomplete — do not treat veil as secure access control")
                .foregroundStyle(coverageComplete ? Color.secondary : Color.orange)
            Button("Restore displays", action: restore)
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(.teal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.02, green: 0.05, blue: 0.08))
        .preferredColorScheme(.dark)
    }
}
