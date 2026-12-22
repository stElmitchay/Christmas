import SwiftUI

private let frost = Color(red: 0.46, green: 0.98, blue: 0.86)
private let night = Color(red: 0.025, green: 0.051, blue: 0.087)

struct WorkspaceView: View {
    @ObservedObject var workspace: SpatialWorkspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "snowflake").foregroundStyle(frost).font(.title2)
                Text("Christmas").font(.title2.weight(.semibold))
                policyBadge
                Spacer()
                if !workspace.assistantStarted {
                    Button("Start assistant") { workspace.startAssistant() }
                }
                Button(role: .destructive) {
                    workspace.emergencyStop()
                } label: {
                    Label("Stop", systemImage: "stop.circle.fill")
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .help("Independent emergency stop (⇧⌘⎋). Halts camera, replay and automation while keeping an active Ghost Shield veil.")
                Button {
                    if workspace.running { workspace.stop() } else { workspace.start() }
                } label: {
                    Label(workspace.running ? "Stop camera" : "Start camera",
                          systemImage: workspace.running ? "video.slash.fill" : "video.fill")
                }.buttonStyle(.borderedProminent).tint(.teal)
            }.controlSize(.large)

            GeometryReader { geo in
                let size = geo.size
                ZStack {
                    backdrop
                    if let frame = workspace.frame {
                        Image(decorative: frame.image, scale: 1).resizable()
                        LinearGradient(colors: [.black.opacity(0.58), .clear, .clear, .black.opacity(0.7)],
                                       startPoint: .top, endPoint: .bottom)
                    } else { idle }
                    chrome
                    ForEach(WorkspaceApp.allCases, id: \.self) { app in
                        Button { workspace.select(app, open: true) } label: {
                            FloatingCard(app: app, page: workspace.page,
                                         selected: workspace.selected == app,
                                         hovering: workspace.hover == app, progress: workspace.progress,
                                         handMap: workspace.handMap, timerTool: workspace.timerTool)
                            .frame(width: size.width * 0.23, height: size.height * 0.29)
                        }
                        .buttonStyle(.plain)
                        .id(workspace.label(app))
                        .transition(reduceMotion ? .identity : .scale(scale: 0.82).combined(with: .opacity))
                        .position(x: size.width * app.anchor.x, y: size.height * app.anchor.y)
                    }
                    if let frame = workspace.frame {
                        HandOverlay(frame: frame, showMap: workspace.handMap).allowsHitTesting(false)
                    }
                }
                .animation(reduceMotion ? nil : .spring(duration: 0.32), value: workspace.page)
            }
            .aspectRatio(4/3, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 28))
            .overlay(RoundedRectangle(cornerRadius: 28).stroke(.white.opacity(0.13)))

            if workspace.desk {
                ghostShieldStrip
            }

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(workspace.result ?? workspace.selected.map { workspace.label($0) + " selected" } ?? "Point at a card and pinch")
                        .font(.headline)
                    Text(hint).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle(workspace.desk || workspace.page == .audio ? "Pinch to run" : "Pinch to open", isOn: $workspace.pinchToOpen)
                    .toggleStyle(.switch).tint(.teal)
                    .help("Enables app launches, Safari gestures, audio and desk actions. Stops when the camera stops.")
            }
        }
        .padding(16).frame(minWidth: 680, minHeight: 620)
        .background(night).preferredColorScheme(.dark)
    }

    private var policyBadge: some View {
        HStack(spacing: 6) {
            Text(workspace.router.state.rawValue.uppercased())
                .font(.caption2.monospaced().weight(.bold))
                .foregroundStyle(workspace.router.state == .stopped ? .orange : frost)
            Text("·").foregroundStyle(.secondary)
            Text(workspace.evidenceMode.rawValue)
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.white.opacity(0.08), in: Capsule())
    }

    private var ghostShieldStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("GHOST SHIELD · SYNTHETIC REPLAY")
                    .font(.caption.monospaced().weight(.bold))
                    .foregroundStyle(frost)
                Spacer()
                Picker("Walk", selection: $workspace.selectedScenario) {
                    ForEach(GhostShieldScenario.allCases) { scenario in
                        Text(scenario.rawValue).tag(scenario)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 190)
                Button("Replay → Veil") {
                    workspace.startGhostShieldReplay(workspace.selectedScenario, activateVeil: true)
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
                .disabled(workspace.replayRunning)
                Button("Compare A/B/C") {
                    workspace.runComparisonDryRun()
                }
                .buttonStyle(.bordered)
            }
            if !workspace.comparisonSummaries.isEmpty {
                HStack(spacing: 10) {
                    ForEach(workspace.comparisonSummaries, id: \.scenario) { summary in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(summary.scenario.rawValue).font(.caption.weight(.semibold))
                            Text("Velocity: \(summary.velocityTriggerTime.map { String(format: "%.1fs (%.1fs lead)", $0, summary.velocityLeadSeconds ?? 0) } ?? "Quiet")")
                                .font(.caption2.monospaced()).foregroundStyle(frost)
                            Text("Distance: \(summary.distanceBaselineTriggerTime.map { String(format: "%.1fs", $0) } ?? "Quiet")")
                                .font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            if let latest = workspace.router.receipts.first {
                HStack(spacing: 6) {
                    Text(latest.status.rawValue.uppercased())
                        .font(.caption2.monospaced().weight(.bold))
                        .foregroundStyle(latest.status == .executed ? frost : .orange)
                    Text(latest.action).font(.caption.weight(.semibold))
                    Text("— \(latest.reason)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text(latest.mode.rawValue).font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.1)))
    }

    private var hint: String {
        if !workspace.pinchToOpen { return "Pinch selects. Click to run, or turn on pinch actions." }
        if workspace.page == .audio { return "System media keys require Accessibility access." }
        if workspace.page == .work { return "Safari · two fingers for scroll and tabs with assistant on." }
        return workspace.desk ? "Shield stops the camera. Click Restore displays to return. Stop keeps active veil."
            : "Hold your open hand up in the launched app to return."
    }

    private var backdrop: some View {
        ZStack {
            RadialGradient(colors: [Color.teal.opacity(0.45), Color.indigo.opacity(0.22), night],
                           center: .center, startRadius: 8, endRadius: 440)
            Canvas { context, size in
                for x in stride(from: 12.0, to: size.width, by: 23) {
                    for y in stride(from: 12.0, to: size.height, by: 23) {
                        context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.5, height: 1.5)),
                                     with: .color(.white.opacity(0.14)))
                    }
                }
            }
        }
    }

    private var idle: some View {
        VStack(spacing: 12) {
            ZStack {
                ForEach(0..<5) { ring in
                    Circle().stroke(frost.opacity(0.32 - Double(ring) * 0.06),
                                    style: StrokeStyle(lineWidth: 1, dash: ring % 2 == 0 ? [2, 5] : []))
                        .padding(CGFloat(ring) * 8)
                }
                Image(systemName: "snowflake").font(.system(size: 40, weight: .light))
                    .foregroundStyle(frost).shadow(color: frost, radius: 16)
            }.frame(width: 128, height: 128)
            Text("Ready when you are").font(.title3.bold())
            Text("Start the camera for gestures.\nVideo stays on this Mac.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
        }.offset(y: -16)
    }

    private var chrome: some View {
        VStack {
            HStack {
                Circle().fill(workspace.running ? frost : .gray).frame(width: 7, height: 7)
                Text(workspace.status).font(.callout.weight(.medium))
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { clock in
                    if let end = workspace.timerEnd, let timer = workspace.timerTool {
                        let left = max(0, Int(ceil(end.timeIntervalSince(clock.date))))
                        Text(left > 0 ? String(format: "%@  %02d:%02d", timer.rawValue, left / 60, left % 60) : "Time’s up")
                            .foregroundStyle(frost)
                    } else {
                        Text(clock.date, format: .dateTime.weekday().hour().minute())
                    }
                }.font(.system(.callout, design: .monospaced).weight(.semibold))
            }.shadow(radius: 3)
            Spacer()
            HStack(spacing: 2) {
                ForEach(WorkspacePage.allCases, id: \.self) { page in tab(page) }
            }.padding(4).background(.black.opacity(0.65), in: Capsule())
            Label("Swipe an open hand across the centre", systemImage: "arrow.left.and.right")
                .font(.caption.weight(.medium)).shadow(radius: 3)
        }.padding(16)
    }

    private func tab(_ page: WorkspacePage) -> some View {
        let active = page == workspace.page
        return Button {
            if !active { workspace.switchPage(page) }
        } label: {
            Label(page.rawValue, systemImage: page.symbol).font(.callout.bold())
                .padding(.horizontal, 17).padding(.vertical, 7)
                .foregroundStyle(active ? night : .white)
                .background(active ? frost : .clear, in: Capsule())
        }.buttonStyle(.plain)
    }
}

private struct FloatingCard: View {
    let app: WorkspaceApp
    let page: WorkspacePage
    let selected: Bool
    let hovering: Bool
    let progress: Double
    let handMap: Bool
    let timerTool: DeskTool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var caption: String {
        if page == .audio { return app.audio.title }
        if page == .work { return app.workURL.deletingPathExtension().lastPathComponent }
        if page == .apps { return app.rawValue }
        if timerTool == app.tool { return "End " + app.tool.rawValue.lowercased() }
        switch app.tool {
        case .focus: return "Focus · 25m"
        case .rest: return "Break · 5m"
        case .overlay: return handMap ? "Hide hand map" : "Show hand map"
        case .shield: return "Ghost Shield"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        VStack(spacing: 7) {
            if page == .desk || page == .audio {
                Image(systemName: page == .audio ? app.audio.icon : app.tool.symbol).font(.system(size: 30, weight: .medium))
                    .foregroundStyle(frost).frame(width: 52, height: 52)
                    .background(frost.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
            } else {
                Image(nsImage: page == .work ? NSWorkspace.shared.icon(forFile: app.workURL.path) : app.icon).resizable().frame(width: 58, height: 58)
            }
            Text(caption).font(.headline).lineLimit(1).minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: shape)
        .background(night.opacity(0.5), in: shape)
        .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.10), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)))
        .overlay(shape.stroke(hovering || selected ? frost : .white.opacity(0.2), lineWidth: hovering ? 3 : 1))
        .overlay(alignment: .topTrailing) {
            if hovering && progress > 0 {
                Circle().trim(from: 0, to: progress).stroke(frost, lineWidth: 3)
                    .rotationEffect(.degrees(-90)).frame(width: 20, height: 20).padding(10)
            } else if selected {
                Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(frost).padding(9)
            }
        }
        .shadow(color: hovering ? frost.opacity(0.32) : .black.opacity(0.2), radius: 12, y: 4)
        .scaleEffect(hovering && !reduceMotion ? 1.045 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
    }
}
