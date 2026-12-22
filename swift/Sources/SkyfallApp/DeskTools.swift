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
final class VeilStatusModel: ObservableObject {
    @Published var mode: EvidenceMode = .live
    @Published var reason: String = "Manual Ghost Shield"
    @Published var leadTime: Double?
    @Published var screenCount: Int = 1
    @Published var coverageComplete: Bool = true
    @Published var authStatus: String = "Touch ID or enrolled owner face required"
    @Published var authAlert: Bool = false
    @Published var authenticating: Bool = false
}

@MainActor
final class DisplayVeil: NSObject {
    private var covers: [OverlayPanel] = []
    private let statusModel = VeilStatusModel()
    private(set) var connectedScreenCount = 0
    private(set) var coveredScreenCount = 0

    var active: Bool { !covers.isEmpty }
    var coverageComplete: Bool { connectedScreenCount > 0 && coveredScreenCount >= connectedScreenCount }
    var didRestore: () -> Void = {}
    var onCoverageChange: ((Int, Int) -> Void)?

    func updateAuthBanner(_ message: String, isAlert: Bool = false) {
        if statusModel.authStatus != message { statusModel.authStatus = message }
        if statusModel.authAlert != isAlert { statusModel.authAlert = isAlert }
    }

    func cover(mode: EvidenceMode = .live, reason: String = "Manual Ghost Shield", leadTime: Double? = nil) {
        statusModel.mode = mode
        statusModel.reason = reason
        statusModel.leadTime = leadTime
        statusModel.authAlert = false
        statusModel.authenticating = false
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
        statusModel.screenCount = screens.count
        statusModel.coverageComplete = !screens.isEmpty
        guard !screens.isEmpty else {
            coveredScreenCount = 0
            onCoverageChange?(0, 0)
            return
        }
        let previous = covers
        covers = screens.map { screen in
            let root = VeilView(model: statusModel) { [weak self] in
                self?.requestAuthenticatedRestore()
            }
            let panel = OverlayPanel(content: EventForwardingHostingView(rootView: root), frame: screen.frame)
            panel.backgroundColor = .black
            panel.isOpaque = true
            panel.level = statusModel.authenticating ? .floating : .screenSaver
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            return panel
        }
        coveredScreenCount = covers.count
        previous.forEach { $0.orderOut(nil) }
        onCoverageChange?(connectedScreenCount, coveredScreenCount)
    }

    /// Manual restore ALWAYS requires hardware-backed macOS Touch ID / password authentication
    /// so a stranger cannot simply click a button to reveal your screen.
    func requestAuthenticatedRestore() {
        guard active, !statusModel.authenticating else { return }
        statusModel.authenticating = true
        statusModel.authAlert = false
        statusModel.authStatus = "Waiting for Touch ID / Mac password…"
        // Temporarily lower panel level so macOS SecurityAgent Touch ID dialog renders cleanly above the veil
        covers.forEach { $0.level = .floating }
        Task { @MainActor [weak self] in
            let result = await OwnerAuthenticator.authenticate(
                reason: "Verify you are the Mac owner to reveal displays"
            )
            guard let self else { return }
            self.statusModel.authenticating = false
            if result.granted {
                self.restoreAuthorized()
            } else {
                self.covers.forEach { $0.level = .screenSaver }
                self.statusModel.authAlert = true
                self.statusModel.authStatus = "Verification failed — screen stays covered"
            }
        }
    }

    /// Lifts the veil ONLY after verified owner authentication (Touch ID or enrolled RAM-only owner face).
    func restoreAuthorized() {
        guard active else { return }
        NotificationCenter.default.removeObserver(self)
        covers.forEach { $0.orderOut(nil) }
        covers = []
        coveredScreenCount = 0
        statusModel.authenticating = false
        didRestore()
    }
}

private struct VeilView: View {
    @ObservedObject var model: VeilStatusModel
    let requestUnlock: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text(model.mode.rawValue)
                .font(.caption.monospaced().weight(.bold))
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(.mint.opacity(0.16), in: Capsule())
                .foregroundStyle(.mint)
            Image(systemName: model.authAlert ? "lock.trianglebadge.exclamationmark.fill" : "shield.lefthalf.filled")
                .font(.system(size: 52))
                .foregroundStyle(model.authAlert ? .orange : .mint)
            Text("Ghost Shield").font(.largeTitle.bold())
            Text(model.reason).font(.title3).foregroundStyle(.primary)
            if let leadTime = model.leadTime {
                Text(String(format: "Predicted lead time: %.1f s before desk entry", leadTime))
                    .font(.callout.monospaced())
                    .foregroundStyle(.mint)
            }
            Text(model.authStatus)
                .font(.callout.weight(.semibold))
                .foregroundStyle(model.authAlert ? Color.orange : Color.mint)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background((model.authAlert ? Color.orange : Color.mint).opacity(0.12), in: Capsule())
            Text(model.coverageComplete
                 ? "Covering \(model.screenCount) display\(model.screenCount == 1 ? "" : "s") · Owner verification required · Screen capture suppressed"
                 : "Coverage incomplete — do not treat veil as secure access control")
                .font(.caption)
                .foregroundStyle(model.coverageComplete ? Color.secondary : Color.orange)
            Button(action: requestUnlock) {
                Label(model.authenticating ? "Authenticating…" : "Unlock with Touch ID / Password",
                      systemImage: "touchid")
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(.teal)
            .disabled(model.authenticating)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.02, green: 0.05, blue: 0.08))
        .preferredColorScheme(.dark)
    }
}
