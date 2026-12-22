import AppKit
import Vision

enum WorkspacePage: String, CaseIterable {
    case apps = "Apps", work = "Work", audio = "Audio", desk = "Desk", office = "Office", room = "Room", train = "Train"

    var symbol: String {
        switch self {
        case .apps: "square.grid.2x2.fill"
        case .work: "briefcase.fill"
        case .audio: "speaker.wave.2.fill"
        case .desk: "slider.horizontal.3"
        case .office: "building.2.fill"
        case .room: "figure.wave"
        case .train: "brain.head.profile"
        }
    }

    var isCardGrid: Bool {
        switch self {
        case .apps, .work, .audio, .desk: true
        case .office, .room, .train: false
        }
    }
}

extension WorkspaceApp {
    var workURL: URL {
        let path: String
        switch self {
        case .calculator: path = "/System/Library/CoreServices/Finder.app"
        case .clock: path = "/System/Applications/Notes.app"
        case .dictionary: path = "/Applications/Safari.app"
        case .chess: path = "/System/Applications/Calendar.app"
        }
        return URL(fileURLWithPath: path)
    }

    var audio: (title: String, icon: String, key: Int) {
        switch self {
        case .calculator: ("Quieter", "speaker.wave.1.fill", 1)
        case .dictionary: ("Louder", "speaker.wave.3.fill", 0)
        case .clock: ("Mute / unmute", "speaker.slash.fill", 7)
        case .chess: ("Play / pause", "playpause.fill", 16)
        }
    }

    @MainActor func sendMediaKey() -> String {
        guard CGPreflightPostEventAccess() else { return "Allow Accessibility for Christmas first" }
        let events = [0xA, 0xB].compactMap { state in
            NSEvent.otherEvent(with: .systemDefined, location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                subtype: 8, data1: (audio.key << 16) | (state << 8), data2: -1)?.cgEvent
        }
        guard events.count == 2 else { return "Media command unavailable" }
        events.forEach { $0.post(tap: .cghidEventTap) }
        return audio.title + " sent"
    }
}

// A two-finger stroke is reserved for the frontmost Safari window.
struct BrowserStroke {
    private var start: (point: CGPoint, time: Double)?
    private var last = 0.0
    private var fired = false

    mutating func command(_ frame: HandFrame) -> String? {
        let t = frame.timestamp
        if t - last > 0.25 { self = BrowserStroke() }
        let p = frame.points
        guard let a = p[.indexTip], let b = p[.middleTip],
              let i = p[.indexPIP], let m = p[.middlePIP],
              let r = p[.ringTip], let k = p[.ringPIP],
              i.y - a.y > 0.05, m.y - b.y > 0.05, r.y >= k.y else { return nil }
        last = t
        guard !fired else { return nil }
        guard let start, t - start.time < 0.7 else {
            start = (a, t)
            return nil
        }
        let x = a.x - start.point.x, y = a.y - start.point.y
        guard max(abs(x), abs(y)) > 0.23, min(abs(x), abs(y)) < 0.12 else { return nil }
        fired = true
        if abs(x) > abs(y) { return x < 0 ? "next tab" : "previous tab" }
        return y < 0 ? "scroll down" : "scroll up"
    }
}
