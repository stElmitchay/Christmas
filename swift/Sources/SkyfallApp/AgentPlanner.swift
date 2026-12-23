import SwiftUI

enum AgentTool: String, CaseIterable, Sendable {
    case shield = "Cover screen with Ghost Shield"
    case briefing = "Speak live office briefing"
    case focus = "Start 25 minute focus timer"
    case room = "Show room controls"
    case gestures = "Open gesture training"
    case office = "Show office camera controls"

    case privacy = "Mark work private"
    case meeting = "Set meeting status (simulated)"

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
        case .privacy: "Flags the session as sensitive. Automatic cover requires separate opt-in."
        case .meeting: "Shows In meeting in Room only. No external status is sent."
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
    var satisfied: Set<AgentTool> = []

    init(state: WorldState, liveCounts: Bool, timerBusy: Bool, canNavigate: Bool) {
        goal = ContextReasoner.evaluate(state).goal
        privateWork = state.privateWork
        if privateWork { satisfied.insert(.privacy) }
        guard !state.stopped, !state.shielded, !state.replay, state.desk == .occupied else {
            available = []
            return
        }
        var choices: Set<AgentTool> = [.shield]
        if goal != .privacy && goal != .wait {
            if !privateWork { choices.insert(.privacy) }
            choices.insert(.meeting)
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

enum DemoGoal: String, CaseIterable {
    case meeting = "Prepare me for a private meeting"
    case focus = "Help me focus privately"
    case office = "Catch me up on the office"

    func remaining(in context: AgentContext) -> [AgentTool] {
        let required: [AgentTool]
        switch self {
        case .meeting: required = [.privacy, .meeting, .focus]
        case .focus: required = [.privacy, .focus]
        case .office: required = [.office, .briefing]
        }
        return required.filter { !context.satisfied.contains($0) }
    }
}

struct AgentPlan {
    let tools: [AgentTool]

    init?(_ tools: [AgentTool], in context: AgentContext) {
        guard (1...3).contains(tools.count), Set(tools).count == tools.count,
              !tools.dropLast().contains(.shield),
              tools.allSatisfy(context.available.contains) else { return nil }
        if let privacy = tools.firstIndex(of: .privacy), tools[privacy...].contains(.briefing) { return nil }
        self.tools = tools
    }

    static func clauses(_ request: String) -> [String]? {
        guard AgentTool.accepts(request) else { return nil }
        let parts = request.lowercased()
            .replacingOccurrences(of: #"\s*,?\s*\b(?:and\s+)?then\b\s*"#, with: "\n", options: .regularExpression)
            .components(separatedBy: "\n")
        guard parts.count <= 3, parts.allSatisfy(AgentTool.accepts) else { return nil }
        return parts
    }
}

@MainActor
final class AgentPlanner: ObservableObject {
    @Published var request = "" {
        didSet { if request != oldValue { clear() } }
    }
    @Published private(set) var plan: AgentPlan?
    @Published private(set) var completed = 0
    @Published private(set) var status = "Enter a request or use the current context."
    private var original: AgentContext?
    private var pending: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var deadline = ContinuousClock.now
    private var confirmAfter = ContinuousClock.now

    func clear(_ message: String = "Ready to plan") {
        pending?.cancel()
        expiry?.cancel()
        pending = nil
        expiry = nil
        plan = nil
        completed = 0
        original = nil
        status = message
    }

    func append(_ tool: AgentTool, in context: AgentContext) {
        let tools = (plan?.tools ?? []) + [tool]
        guard completed == 0, let next = AgentPlan(tools, in: context) else { return }
        request = ""
        clear()
        preview(next, in: context, source: "Manual plan")
    }

    private func preview(_ proposed: AgentPlan, in context: AgentContext, source: String) {
        original = context
        confirmAfter = .now
        plan = proposed
        status = source
        expire(after: 15)
    }

    func pursue(_ goal: DemoGoal, in context: AgentContext) {
        clear()
        let steps = goal.remaining(in: context)
        guard !steps.isEmpty else { status = "This goal is already satisfied."; return }
        guard let proposed = AgentPlan(steps, in: context) else {
            status = goal == .office ? "Start a live Office feed and turn off Private work first." :
                "Goal unavailable. Check the timer, privacy cues and operator presence."
            return
        }
        preview(proposed, in: context, source: goal.rawValue)
    }

    func propose(in workspace: SpatialWorkspace) {
        clear()
        let context = workspace.agentContext()
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !context.available.isEmpty else { status = "No tools available in this context."; return }
        if text.isEmpty {
            guard let tool = context.suggestion, let proposed = AgentPlan([tool], in: context) else {
                status = "No suggested action. Choose a tool manually."
                return
            }
            preview(proposed, in: context, source: "Suggested by current context")
            return
        }
        guard let clauses = AgentPlan.clauses(text) else {
            status = "Use up to three short, affirmative requests separated by “then”."
            return
        }
        if let goal = DemoGoal.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(text) == .orderedSame }) {
            pursue(goal, in: context)
            return
        }
        guard workspace.assistantStarted else { status = "Start assistant for typed requests."; return }
        expire(after: 90)
        pending = Task { [weak self, weak workspace] in
            guard let self, let workspace, !Task.isCancelled else { return }
            var tools: [AgentTool] = []
            for (index, clause) in clauses.enumerated() {
                status = "Planning step \(index + 1) of \(clauses.count)…"
                let choice = await workspace.chooseTool(clause)
                guard !Task.isCancelled else { return }
                guard context == workspace.agentContext(), ContinuousClock.now < deadline else {
                    clear("Context changed or time expired. Plan again.")
                    return
                }
                guard let choice else { clear("No match for step \(index + 1). Nothing ran."); return }
                tools.append(choice)
            }
            guard let proposed = AgentPlan(tools, in: context) else {
                clear("Use distinct available tools and put Ghost Shield last. Nothing ran.")
                return
            }
            preview(proposed, in: context, source: "Suggested by local Gemma")
        }
    }

    private func expire(after seconds: Int) {
        expiry?.cancel()
        deadline = .now.advanced(by: .seconds(seconds))
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.clear("Remaining actions expired. Plan again.") }
        }
    }

    func confirm(step: Int, in workspace: SpatialWorkspace) {
        guard completed == step, ContinuousClock.now >= confirmAfter else { return }
        guard let plan, plan.tools.indices.contains(step),
              workspace.showPlanner, NSApp.isActive, ContinuousClock.now < deadline,
              let original, original == workspace.agentContext(),
              original.available.contains(plan.tools[step]) else {
            clear("Context changed or plan expired. Remaining actions canceled.")
            return
        }
        let tool = plan.tools[step]
        guard workspace.performConfirmedTool(tool) else {
            clear("Could not verify step \(step + 1). Remaining actions canceled.")
            return
        }
        // Shield activation stops capture and dismisses the planner synchronously.
        guard workspace.showPlanner else { return }
        if step + 1 == plan.tools.count {
            workspace.showPlanner = false
            return
        }
        let next = workspace.agentContext()
        guard (tool == .privacy ? next.privateWork : next.privateWork == original.privateWork), next.goal == original.goal,
              plan.tools.dropFirst(step + 1).allSatisfy(next.available.contains) else {
            clear("Context changed after step \(step + 1). Remaining actions canceled.")
            return
        }
        self.original = next
        confirmAfter = .now.advanced(by: .milliseconds(600))
        completed += 1
        status = tool == .briefing ? "Briefing queued for speech" : "Step \(completed) verified"
        expire(after: 15)
    }
}

struct AgentPanel: View {
    @ObservedObject var workspace: SpatialWorkspace
    @ObservedObject var planner: AgentPlanner

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Christmas planner").font(.headline)
            TextField("Start a focus timer then open room controls", text: $planner.request)
                .onSubmit { planner.propose(in: workspace) }
                .disabled(planner.completed > 0)
            if planner.plan == nil {
                Menu("Choose a goal") {
                    ForEach(DemoGoal.allCases, id: \.self) { goal in
                        Button(goal.rawValue) {
                            planner.request = goal.rawValue
                            planner.pursue(goal, in: workspace.agentContext())
                        }
                    }
                }
            }
            Text(planner.status).font(.callout).foregroundStyle(.secondary)
            if let plan = planner.plan {
                let step = planner.completed
                ForEach(plan.tools.indices, id: \.self) { index in
                    let tool = plan.tools[index]
                    VStack(alignment: .leading, spacing: 3) {
                        Label(tool.rawValue, systemImage: index < step ? "checkmark.circle.fill" : "\(index + 1).circle")
                            .font(.headline)
                        Text(tool.effect).font(.callout).foregroundStyle(.secondary)
                    }
                    .opacity(index < step ? 0.55 : 1)
                }
                Button("Confirm step \(step + 1) of \(plan.tools.count)") {
                    planner.confirm(step: step, in: workspace)
                }.buttonStyle(.borderedProminent).id(step)
            } else {
                Button(planner.request.isEmpty ? "Suggest from context" : "Plan with Gemma") {
                    planner.propose(in: workspace)
                }
            }
            if planner.plan == nil || (planner.completed == 0 && planner.request.isEmpty) {
                let tools = planner.plan?.tools ?? []
                Menu(tools.isEmpty ? "Choose a tool manually" : "Add another step") {
                    ForEach(AgentTool.allCases, id: \.self) { tool in
                        Button(tool.rawValue) { planner.append(tool, in: workspace.agentContext()) }
                            .disabled(AgentPlan(tools + [tool], in: workspace.agentContext()) == nil)
                    }
                }
                .disabled(tools.count == 3 || tools.last == .shield)
            }
            Divider()
            Text("Confirm each step within 15 seconds. Cancel leaves completed actions in place.").font(.caption)
            Button(planner.completed == 0 ? "Cancel" : "Cancel remaining steps") { workspace.showPlanner = false }
        }
        .frame(width: 360, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding()
    }
}
