import SwiftUI

enum AgentTool: String, CaseIterable, Sendable {
    case shield = "Cover screen with Ghost Shield"
    case briefing = "Speak live office briefing"
    case focus = "Start 25 minute focus timer"
    case room = "Show room controls"
    case gestures = "Open gesture training"
    case office = "Show office camera controls"

    var modelLabel: String {
        switch self {
        case .shield: "Hide my screen with Ghost Shield"
        case .briefing: "How busy is the office? Speak live counts"
        default: rawValue
        }
    }

    static func accepts(_ text: String) -> Bool {
        guard text.utf8.count <= 240, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return false }
        let words = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && $0 != "'" }
        let exclusions: Set<Substring> = ["not", "no", "never", "dont", "without", "stop", "cancel", "avoid", "except", "unless"]
        return !words.isEmpty && !words.contains { exclusions.contains($0) || $0.hasSuffix("n't") }
    }

    var effect: String {
        switch self {
        case .shield: "Covers displays and pauses capture. Owner verification is required to restore."
        case .briefing: "Reads current session counts aloud through the Mac."
        case .focus: "Starts the desk timer. No applications or settings change."
        case .room: "Opens Room with pose detection. Existing arming is unchanged."
        case .gestures: "Opens Train. Recording stays off."
        case .office: "Opens Office. Starting a new feed remains a separate choice."
        }
    }
}

struct AgentContext: Equatable {
    let goal: ContextDecision.Goal
    let available: Set<AgentTool>
    let privateWork: Bool

    init(state: WorldState, liveCounts: Bool, timerBusy: Bool, canNavigate: Bool) {
        goal = ContextReasoner.evaluate(state).goal
        privateWork = state.privateWork
        guard !state.stopped, !state.shielded, !state.replay, state.desk == .occupied else {
            available = []
            return
        }
        var choices: Set<AgentTool> = [.shield]
        if goal != .privacy && goal != .wait {
            if canNavigate { choices.formUnion([.office, .gestures, .room]) }
            if !timerBusy { choices.insert(.focus) }
            if liveCounts && !privateWork { choices.insert(.briefing) }
        }
        available = choices
    }

    var suggestion: AgentTool? {
        switch goal {
        case .privacy: return .shield
        case .hand: return .gestures
        case .room: return .room
        default: return nil
        }
    }
}

@MainActor
final class AgentPlanner: ObservableObject {
    @Published var request = "" {
        didSet { if request != oldValue { clear() } }
    }
    @Published private(set) var proposal: AgentTool?
    @Published private(set) var status = "Enter a request or use the current context."
    private var original: AgentContext?
    private var pending: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var deadline = ContinuousClock.now

    func clear(_ message: String = "Ready to plan") {
        pending?.cancel()
        expiry?.cancel()
        pending = nil
        expiry = nil
        proposal = nil
        original = nil
        status = message
    }

    func select(_ tool: AgentTool, in context: AgentContext, source: String) {
        guard context.available.contains(tool) else {
            clear("This tool is unavailable in the current context.")
            return
        }
        original = context
        proposal = tool
        status = source
        expire(after: 15)
    }

    func propose(in workspace: SpatialWorkspace) {
        clear()
        let context = workspace.agentContext()
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !context.available.isEmpty else { status = "Wait for a single operator and live desk view."; return }
        guard text.isEmpty || AgentTool.accepts(text) else {
            status = "Use one short, affirmative request."
            return
        }
        guard text.isEmpty || workspace.assistantStarted else { status = "Start assistant for typed requests."; return }
        status = "Selecting a local tool…"
        expire(after: 90)
        pending = Task { [weak self, weak workspace] in
            guard let workspace else { return }
            let selected: AgentTool?
            if text.isEmpty {
                selected = context.suggestion
            } else {
                selected = await workspace.chooseTool(text)
            }
            guard let self, !Task.isCancelled else { return }
            guard context == workspace.agentContext() else { clear("Context changed. Plan again."); return }
            guard let selected, context.available.contains(selected) else {
                clear("No suitable tool available. Nothing will run.")
                return
            }
            select(selected, in: context, source: text.isEmpty ? "Suggested by current context" : "Suggested by local Gemma")
        }
    }

    private func expire(after seconds: Int) {
        expiry?.cancel()
        deadline = .now.advanced(by: .seconds(seconds))
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.clear("Request expired. Plan again.") }
        }
    }

    func confirm(in workspace: SpatialWorkspace) {
        guard let tool = proposal, let original, ContinuousClock.now < deadline,
              original == workspace.agentContext(), original.available.contains(tool),
              NSApp.isActive else { clear("Context changed. Plan again."); return }
        clear()
        workspace.showPlanner = false
        workspace.performConfirmedTool(tool)
    }
}

struct AgentPanel: View {
    @ObservedObject var workspace: SpatialWorkspace
    @ObservedObject var planner: AgentPlanner

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Christmas planner").font(.headline)
            TextField("Try “start a focus timer”", text: $planner.request)
                .onSubmit { planner.propose(in: workspace) }
            Text(planner.status).font(.callout).foregroundStyle(.secondary)
            if let tool = planner.proposal {
                Label(tool.rawValue, systemImage: "arrow.right.circle").font(.headline)
                Text(tool.effect)
                Button("Confirm action") { planner.confirm(in: workspace) }.buttonStyle(.borderedProminent)
            } else {
                Button(planner.request.isEmpty ? "Suggest from context" : "Plan with Gemma") {
                    planner.propose(in: workspace)
                }
            }
            Menu("Choose a tool manually") {
                ForEach(AgentTool.allCases, id: \.self) { tool in
                    Button(tool.rawValue) {
                        planner.request = ""
                        planner.clear()
                        planner.select(tool, in: workspace.agentContext(), source: "Selected manually")
                    }
                    .disabled(!workspace.agentContext().available.contains(tool))
                }
            }
            Divider()
            Text("One action per confirmation · Expires after 15 seconds").font(.caption)
            Button("Cancel") { workspace.showPlanner = false }
        }
        .frame(width: 340, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding()
    }
}
