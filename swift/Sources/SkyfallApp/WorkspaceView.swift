import SwiftUI

private let frost = Color(red: 0.46, green: 0.98, blue: 0.86)
private let night = Color(red: 0.025, green: 0.051, blue: 0.087)

struct WorkspaceView: View {
    @ObservedObject var workspace: SpatialWorkspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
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
                .help("Independent emergency stop (⇧⌘⎋). Halts camera, Air Control, replay and automation while keeping an active Ghost Shield veil.")
                Button {
                    if workspace.running { workspace.stop(userInitiated: true) } else { workspace.start() }
                } label: {
                    Label(workspace.running ? "Pause camera" : "Resume camera",
                          systemImage: workspace.running ? "video.fill" : "video.slash.fill")
                }.buttonStyle(.borderedProminent).tint(.teal)
            }.controlSize(.large)

            ContextStatus(workspace: workspace, monitor: workspace.officeMonitor)

            if workspace.diagnostics {
                HStack {
                    Text("Desk · " + (workspace.running ? workspace.deskTiming.summary : "Off"))
                    Spacer()
                    if workspace.officeMonitor.running {
                        Text("Office · " + workspace.officeMonitor.timing.summary)
                    }
                    Text("Thermal · " + String(describing: ProcessInfo.processInfo.thermalState))
                }.font(.caption.monospaced())
                HStack {
                    Text(workspace.inputMetrics)
                    Spacer()
                    Text("Last · " + workspace.lastInput).foregroundStyle(frost)
                }.font(.caption.monospaced()).padding(8).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }

            if !workspace.accessibilityGranted {
                HStack(spacing: 10) {
                    Image(systemName: "hand.tap.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("This session can’t send clicks or scrolls to other apps")
                            .font(.callout.weight(.semibold))
                        Text("Already allowed Christmas? Quit and reopen it. Otherwise, follow the macOS prompt.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Check access") {
                        workspace.requestAccessibilityPermission()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
                .padding(10)
                .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(.orange.opacity(0.45)))
                .task {
                    while !Task.isCancelled && !workspace.accessibilityGranted {
                        try? await Task.sleep(for: .seconds(1))
                        if !Task.isCancelled { workspace.refreshAccessibility() }
                    }
                }
            }

            GeometryReader { geo in
                let size = geo.size
                ZStack {
                    backdrop
                    if workspace.page.isCardGrid {
                        if let frame = workspace.frame {
                            Image(decorative: frame.image, scale: 1).resizable()
                            LinearGradient(colors: [.black.opacity(0.55), .clear, .clear, .black.opacity(0.72)],
                                           startPoint: .top, endPoint: .bottom)
                        } else { idle }
                        chrome
                        ForEach(WorkspaceApp.allCases, id: \.self) { app in
                            Button { workspace.select(app, open: true) } label: {
                                FloatingCard(app: app, page: workspace.page,
                                             selected: workspace.selected == app,
                                             hovering: workspace.hover == app, progress: workspace.airSnapshot.pinchProgress,
                                             handMap: workspace.handMap, timerTool: workspace.timerTool)
                                .frame(width: size.width * 0.23, height: size.height * 0.29)
                            }
                            .buttonStyle(.plain)
                            .id(workspace.label(app))
                            .transition(reduceMotion ? .identity : .scale(scale: 0.82).combined(with: .opacity))
                            .position(x: size.width * app.anchor.x, y: size.height * app.anchor.y)
                        }
                        if let frame = workspace.frame {
                            HandOverlay(frame: frame, showMap: workspace.handMap)
                                .allowsHitTesting(false)
                        }
                    } else if workspace.page == .office {
                        VStack(spacing: 0) {
                            ScrollView {
                                OfficeSceneView(workspace: workspace, monitor: workspace.officeMonitor)
                                    .padding(.horizontal, 16)
                                    .padding(.top, 14)
                            }
                            Spacer(minLength: 6)
                            tabBar.padding(.bottom, 12)
                        }
                    } else if workspace.page == .room {
                        VStack(spacing: 0) {
                            RoomSceneView(workspace: workspace)
                                .padding(.horizontal, 16)
                                .padding(.top, 14)
                            Spacer(minLength: 6)
                            tabBar.padding(.bottom, 12)
                        }
                    } else {
                        VStack(spacing: 0) {
                            TrainSceneView(workspace: workspace, recorder: workspace.gestureRecorder)
                                .padding(.horizontal, 16)
                                .padding(.top, 14)
                            Spacer(minLength: 6)
                            tabBar.padding(.bottom, 12)
                        }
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
                    Text(workspace.result ?? workspace.selected.map { workspace.label($0) + " selected" } ?? defaultTitle)
                        .font(.headline)
                    Text(hint).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 10) {
                    if workspace.ignoredBystanders > 0 {
                        Label("\(workspace.ignoredBystanders) far blocked", systemImage: "person.slash.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    Toggle("Away 5s", isOn: $workspace.autoLockAwayEnabled)
                        .toggleStyle(.switch).tint(.teal)
                        .help("Covers screen after 5s away and reveals automatically when you sit back down (or OS Locks in Desk settings).")
                    Toggle("Air Control", isOn: $workspace.airControlEnabled)
                        .toggleStyle(.switch).tint(.teal)
                        .help("Direct fingertip cursor, click/drag, 2-finger scroll & three-finger swipes inside ANY app.")
                }
            }
        }
        .padding(16).frame(minWidth: 740, minHeight: 660)
        .background(night).preferredColorScheme(.dark)
    }

    private var defaultTitle: String {
        switch workspace.page {
        case .office: "Office intelligence · anonymous tracking & walk-up briefing"
        case .room: "Cross-room signal · armed presets & stretch rejection"
        case .train: "Gesture lab · desk proximity calibration, Spaces & 30×69 landmark recorder"
        default: "Point and pinch to open · switch apps for system-wide Air Control"
        }
    }

    private var policyBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(workspace.accessibilityGranted ? frost : .orange)
                .frame(width: 7, height: 7)
            Button { workspace.diagnostics.toggle() } label: {
                Label(workspace.inputState, systemImage: "waveform.path.ecg").font(.caption2.monospaced())
            }.buttonStyle(.plain).help("Show hand tracking diagnostics")
            Text("·").foregroundStyle(.secondary)
            if let away = workspace.awayCountdown {
                Text("\(workspace.awayMode == .privacyVeil ? "VEIL" : "LOCK") IN \(Int(ceil(away)))s")
                    .font(.caption2.monospaced().weight(.bold))
                    .foregroundStyle(.orange)
            } else {
                Text(workspace.operatorPresent ? "SEATED (\(workspace.detectedFaceCount))" : "AWAY")
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(workspace.operatorPresent ? .white : .orange)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.white.opacity(0.08), in: Capsule())
    }

    private var ghostShieldStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("GHOST SHIELD · LIVE PRESENCE & SYNTHETIC REPLAY")
                    .font(.caption.monospaced().weight(.bold))
                    .foregroundStyle(frost)
                Spacer()
                Picker("Away mode", selection: $workspace.awayMode) {
                    ForEach(AwayProtectionMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 155)
                Toggle("2nd-person shield", isOn: $workspace.liveBystanderShieldEnabled)
                    .toggleStyle(.switch).controlSize(.mini).tint(.teal)
                    .help("Raises Ghost Shield LIVE when a second person appears in camera view (manual owner restore required).")
            }
            HStack(spacing: 8) {
                Button("Enroll my face (RAM only)") {
                    workspace.enrollOwnerFace()
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
                .controlSize(.small)
                if workspace.ownerEnrolledCount > 0 {
                    Button("Clear") { workspace.clearOwnerFace() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if let match = workspace.lastOwnerMatch {
                    Text(String(format: "%@ (dist %.2f · %d prints)", match.matched ? "OWNER VERIFIED" : "UNRECOGNISED", match.distance, match.enrolledCount))
                        .font(.caption2.monospaced().weight(.bold))
                        .foregroundStyle(match.matched ? frost : .orange)
                } else {
                    Text(workspace.ownerEnrolledCount == 0
                         ? "Not enrolled · Touch ID required to unlock veil"
                         : "Enrolled (\(workspace.ownerEnrolledCount) RAM prints · never saved to disk)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 8) {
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
                Spacer()
                Text("Manual restore always requires Touch ID / Mac password.")
                    .font(.caption2).foregroundStyle(.secondary)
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
        if workspace.page == .office {
            return "Use one camera for a staged walk or select a second room camera. No video is saved."
        }
        if workspace.page == .room {
            return "Arm locally before triggering. Ordinary stretches and cropped frames are ignored; external devices stay simulated."
        }
        if workspace.page == .train {
            return "Record anonymized 30×69 hand landmark windows (zero video saved), then train BiGRU/LSTM/TCN locally with PyTorch."
        }
        return "In any app: point · pinch to click · thumb + middle to right-click · 2 fingers scroll · 3 swipe · open palm returns."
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
            Text(workspace.running ? "Starting camera…" : "Camera paused").font(.title3.bold())
            Text("Video stays on this Mac.\nPinch to click or drag · 2 fingers to scroll in any app.")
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
            tabBar
            Label("Point and pinch to open · Switch apps for cursor, click, drag & 2-finger scroll", systemImage: "hand.point.up.left.fill")
                .font(.caption.weight(.medium)).shadow(radius: 3)
        }.padding(16)
    }

    private var tabBar: some View {
        HStack(spacing: 2) {
            ForEach(WorkspacePage.allCases, id: \.self) { page in tab(page) }
        }.padding(4).background(.black.opacity(0.65), in: Capsule())
    }

    private func tab(_ page: WorkspacePage) -> some View {
        let active = page == workspace.page
        return Button {
            if !active { workspace.switchPage(page) }
        } label: {
            Label(page.rawValue, systemImage: page.symbol).font(.caption.bold())
                .padding(.horizontal, 9).padding(.vertical, 6)
                .foregroundStyle(active ? night : .white)
                .background(active ? frost : .clear, in: Capsule())
        }.buttonStyle(.plain)
    }
}

// MARK: - Scene 2 · Office Intelligence & Walk-up Briefing

private struct OfficeSceneView: View {
    @ObservedObject var workspace: SpatialWorkspace

    @ObservedObject var monitor: OfficeMonitor
    private var metrics: OfficeMetrics { monitor.live ? monitor.tracker.metrics : workspace.officeTracker.metrics }
    private var forecast: ForecastEvaluation { workspace.officeForecast }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(monitor.live ? (monitor.running ? "OFFICE · LIVE" : "OFFICE · LAST SESSION") : "OFFICE · SYNTHETIC REPLAY", systemImage: "building.2.fill")
                    .font(.caption.monospaced().weight(.bold))
                    .foregroundStyle(frost)
                Spacer()
                Button("Replay session") { workspace.startOfficeReplay() }
                    .buttonStyle(.borderedProminent).tint(.teal)
                    .disabled(workspace.officeReplayRunning || monitor.running)
                Button("5s spoken briefing") { workspace.requestWalkUpBriefing() }
                    .buttonStyle(.bordered)
            }

            OfficeControls(workspace: workspace, monitor: monitor)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    if monitor.live && monitor.showCamera, let frame = monitor.frame {
                        RoomPreview(monitor: monitor, frame: frame)
                    } else {
                        Text(monitor.live ? (monitor.calibrated ? "FLOOR · 6 × 4 M" : "CAMERA VIEW · UNCALIBRATED") : "ANONYMOUS FLOOR PATHS (NO IDENTIFICATION)")
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.secondary)
                        Canvas { context, size in
                            let sx = size.width / 6.0
                            let sy = size.height / 4.0
                            if !monitor.live || monitor.calibrated {
                                let deskRect = CGRect(x: 0, y: size.height - 1.2 * sy, width: 1.2 * sx, height: 1.2 * sy)
                                context.fill(Path(deskRect), with: .color(.teal.opacity(0.28)))
                                context.stroke(Path(deskRect), with: .color(frost.opacity(0.7)), lineWidth: 1)
                                context.draw(Text("DESK").font(.caption2.monospaced()).foregroundStyle(frost),
                                             at: CGPoint(x: deskRect.midX, y: deskRect.midY))

                                let meetRect = CGRect(x: 0.5 * sx, y: size.height - 3.8 * sy, width: 2.3 * sx, height: 1.4 * sy)
                                let meetColor: Color = !metrics.coverageKnown ? .orange : (metrics.meetingRoomOccupied == true ? .mint : .white)
                                context.fill(Path(meetRect), with: .color(meetColor.opacity(0.16)))
                                context.stroke(Path(meetRect), with: .color(meetColor.opacity(0.6)), lineWidth: 1)
                                let meetLabel = !metrics.coverageKnown ? "MEETING · UNKNOWN" : (metrics.meetingRoomOccupied == true ? "MEETING · OCCUPIED" : "MEETING · NONE SEEN")
                                context.draw(Text(meetLabel).font(.caption2.monospaced()).foregroundStyle(meetColor),
                                             at: CGPoint(x: meetRect.midX, y: meetRect.midY))

                            }
                            let doorX = monitor.live ? monitor.tracker.doorwayX : 5.0
                            var door = Path()
                            door.move(to: CGPoint(x: doorX * sx, y: 0))
                            door.addLine(to: CGPoint(x: doorX * sx, y: size.height))
                            context.stroke(door, with: .color(.orange.opacity(0.8)), style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                            context.draw(Text("DOOR").font(.caption2.monospaced()).foregroundStyle(.orange),
                                         at: CGPoint(x: (doorX + 0.35) * sx, y: 14))

                            for track in metrics.activeTracks {
                                var trailPath = Path()
                                for (idx, pt) in track.trail.enumerated() {
                                    let p = CGPoint(x: pt.x * sx, y: size.height - pt.y * sy)
                                    if idx == 0 { trailPath.move(to: p) } else { trailPath.addLine(to: p) }
                                }
                                context.stroke(trailPath, with: .color(frost.opacity(0.6)), lineWidth: 2)
                                let cur = CGPoint(x: track.x * sx, y: size.height - track.y * sy)
                                context.fill(Path(ellipseIn: CGRect(x: cur.x - 6, y: cur.y - 6, width: 12, height: 12)), with: .color(frost))
                                context.draw(Text("#\(track.id)").font(.caption2.monospaced()).foregroundStyle(.white),
                                             at: CGPoint(x: cur.x + 12, y: cur.y - 8))
                            }
                        }
                        .frame(height: 190)
                        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.12)))
                    }
                }
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 8) {
                    metricRow("Entries / Visits", "\(metrics.entries)")
                    metricRow("Exits", "\(metrics.exits)")
                    metricRow("Est. Occupancy", "\(metrics.currentOccupancy)")
                    metricRow("Doorway pauses ignored", "\(metrics.doorwayPausesIgnored)")
                    metricRow("Meeting room", !metrics.coverageKnown ? "Unknown" : (metrics.meetingRoomOccupied == true ? "Occupied" : "None seen"))
                    if monitor.live {
                        metricRow("In view", "\(monitor.frame?.boxes.count ?? 0)")
                    } else { metricRow("Coverage", metrics.coverageKnown ? "Visible" : "Obscured") }
                }
                .padding(10)
                .frame(width: 230)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            }

            if monitor.live {
                LiveOfficeDetails(monitor: monitor)
            } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("15-MIN ARRIVAL BINS (SYNTHETIC HISTORY · n=\(forecast.evalSampleCount) eval bins)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(forecast.unusualTrafficNow ? "UNUSUAL SPIKE (MAD)" : "NORMAL RANGE")
                        .font(.caption2.monospaced().weight(.bold))
                        .foregroundStyle(forecast.unusualTrafficNow ? .orange : frost)
                }
                HStack(alignment: .bottom, spacing: 4) {
                    let maxBin = max(1, forecast.bins.max() ?? 1)
                    ForEach(Array(forecast.bins.enumerated()), id: \.offset) { idx, count in
                        let isLast = idx == forecast.bins.count - 1
                        RoundedRectangle(cornerRadius: 3)
                            .fill(isLast && forecast.unusualTrafficNow ? Color.orange : frost.opacity(0.75))
                            .frame(height: max(6, CGFloat(count) / CGFloat(maxBin) * 48))
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: 52)
                HStack(spacing: 14) {
                    Text(String(format: "Persistence MAE: %.2f (next: %.1f)", forecast.persistenceMAE, forecast.nextPersistence))
                    Text(String(format: "Lagged OLS MAE: %.2f (next: %.1f)", forecast.laggedRegressionMAE, forecast.nextLaggedRegression))
                    Spacer()
                    Text("Winner: \(forecast.winner)").foregroundStyle(frost).fontWeight(.semibold)
                }
                .font(.caption2.monospaced())
            }
            .padding(10)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))

            }
            if let text = workspace.briefingText, !monitor.running {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.teal.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.caption.monospaced().weight(.semibold))
        }
    }
}

// MARK: - Scene 4 · Cross-Room Signal & Physical Actions

private struct RoomSceneView: View {
    @ObservedObject var workspace: SpatialWorkspace

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("CROSS-ROOM SIGNAL · LIVE BODY POSE & ARMED PRESETS", systemImage: "figure.wave")
                    .font(.caption.monospaced().weight(.bold))
                    .foregroundStyle(frost)
                Spacer()
                Toggle("Live Body Pose", isOn: $workspace.liveBodyPoseEnabled)
                    .toggleStyle(.switch).controlSize(.mini).tint(.teal)
                if let until = workspace.armedUntil {
                    TimelineView(.periodic(from: .now, by: 1)) { clock in
                        let left = max(0, Int(ceil(until.timeIntervalSince(clock.date))))
                        Text(left > 0 ? "ARMED · \(left)s" : "EXPIRED")
                            .font(.caption.monospaced().weight(.bold))
                            .foregroundStyle(left > 0 ? frost : .orange)
                    }
                } else {
                    Text("DISARMED")
                        .font(.caption.monospaced().weight(.bold))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("1. SELECT & ARM ONE FIXED MAPPING (ONE-SHOT)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("Preset", selection: $workspace.selectedRoomPreset) {
                        ForEach(RoomPreset.allCases) { preset in
                            Text("\(preset.rawValue) [\(preset.adapterStatus)]").tag(preset)
                        }
                    }
                    .labelsHidden()
                    HStack(spacing: 8) {
                        Button("Arm for 60s") { workspace.armSelectedRoomPreset(durationSeconds: 60) }
                            .buttonStyle(.borderedProminent).tint(.teal)
                        Button("Disarm") { workspace.disarmRoomPreset() }
                            .buttonStyle(.bordered)
                            .disabled(workspace.armedUntil == nil)
                    }
                    Text("High pose confidence never triggers a disarmed or expired preset. Firing disarms automatically.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))

                VStack(alignment: .leading, spacing: 8) {
                    Text("ADAPTER MIRROR")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack {
                        Image(systemName: workspace.roomAdapter.simulatedLampOn ? "lamp.desk.fill" : "lamp.desk")
                            .foregroundStyle(workspace.roomAdapter.simulatedLampOn ? .yellow : .secondary)
                        Text(workspace.roomAdapter.simulatedLampLabel)
                            .font(.caption.monospaced())
                    }
                    HStack {
                        Image(systemName: "person.crop.circle.badge.clock")
                            .foregroundStyle(frost)
                        Text(workspace.roomAdapter.simulatedMeetingStatus)
                            .font(.caption.monospaced())
                    }
                    Text("External status publishing stays disabled without explicit authorization.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            }

            // Live body pose camera preview + synthetic pose replay controls
            HStack(spacing: 12) {
                ZStack(alignment: .bottomLeading) {
                    if let frame = workspace.frame {
                        Image(decorative: frame.image, scale: 1).resizable()
                        if let body = workspace.liveBodyPose {
                            BodyPoseOverlay(pose: body)
                        }
                    } else {
                        Color.black.opacity(0.4)
                    }
                    Text(workspace.liveBodyPose.map { "LIVE · \($0.personCount) body · \(assessmentLabel)" } ?? "LIVE BODY POSE OFF")
                        .font(.caption2.monospaced().weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(6)
                }
                .frame(width: 240, height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(frost.opacity(0.3)))

                VStack(alignment: .leading, spacing: 8) {
                    Text("2. LIVE CROSS-ROOM SIGNAL OR SYNTHETIC REPLAY")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Step back so shoulders & hips show, arm a preset, try a wide stretch (ignored), then hold ONE arm straight up for 1.2s.")
                        .font(.caption2).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(CrossRoomScenario.allCases) { scenario in
                            Button(scenario.rawValue) {
                                workspace.runCrossRoomScenario(scenario)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(workspace.crossRoomRunning)
                        }
                    }
                    Text("Status: \(assessmentLabel)")
                        .font(.caption.monospaced())
                        .foregroundStyle(frost)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("RECENT POLICY RECEIPTS")
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                if workspace.router.receipts.isEmpty {
                    Text("No receipts yet.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(workspace.router.receipts.prefix(4)) { receipt in
                        HStack(spacing: 6) {
                            Text(receipt.status.rawValue.uppercased())
                                .font(.caption2.monospaced().weight(.bold))
                                .foregroundStyle(receipt.status == .executed ? frost : .orange)
                            Text(receipt.action).font(.caption.weight(.semibold))
                            Text("— \(receipt.reason)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            Spacer()
                            Text(receipt.mode.rawValue).font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var assessmentLabel: String {
        switch workspace.crossRoomAssessment {
        case .idle: "Idle"
        case let .holding(elapsed, required): String(format: "Holding raised arm %.1fs / %.1fs", elapsed, required)
        case let .triggered(hold, height): String(format: "Deliberate hold triggered (%.1fs, height %.2fx torso)", hold, height)
        case .ordinaryStretchIgnored: "Ordinary stretch ignored"
        case .rejectedCropped: "Cropped upper body rejected"
        case .rejectedAmbiguousGroup: "Ambiguous group rejected"
        }
    }
}

private struct BodyPoseOverlay: View {
    let pose: BodyPoseSample

    var body: some View {
        Canvas { context, size in
            func pt(_ p: CGPoint?) -> CGPoint? {
                p.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
            }
            let pairs: [(CGPoint?, CGPoint?)] = [
                (pose.leftShoulder, pose.rightShoulder),
                (pose.leftHip, pose.rightHip),
                (pose.leftShoulder, pose.leftHip),
                (pose.rightShoulder, pose.rightHip),
                (pose.leftShoulder, pose.leftWrist),
                (pose.rightShoulder, pose.rightWrist)
            ]
            var path = Path()
            for (a, b) in pairs {
                if let pa = pt(a), let pb = pt(b) {
                    path.move(to: pa)
                    path.addLine(to: pb)
                }
            }
            context.stroke(path, with: .color(frost), lineWidth: 2.5)
            for raw in [pose.leftShoulder, pose.rightShoulder, pose.leftHip, pose.rightHip, pose.leftWrist, pose.rightWrist] {
                if let p = pt(raw) {
                    context.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)), with: .color(.white))
                }
            }
        }
    }
}

// MARK: - Task 05 · Hands-Free Gesture Training Studio, Proximity Calibration & Desktop Shortcuts

private struct TrainSceneView: View {
    @ObservedObject var workspace: SpatialWorkspace
    @ObservedObject var recorder: GestureDatasetRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Label("GESTURE TRAINING STUDIO · 12 CLASSES · 30×69 LANDMARKS", systemImage: "brain.head.profile")
                    .font(.caption.monospaced().weight(.bold))
                    .foregroundStyle(frost)
                Spacer()
                Toggle("Beep cues", isOn: $recorder.soundCues)
                    .toggleStyle(.switch).controlSize(.mini).tint(.teal)
                Text("Direct pointer").font(.caption.monospaced()).foregroundStyle(frost)
            }

            HStack(spacing: 12) {
                // Live camera preview with huge countdown/capture overlay + proximity badge
                VStack(alignment: .leading, spacing: 6) {
                    ZStack {
                        if let frame = workspace.frame {
                            Image(decorative: frame.image, scale: 1).resizable()
                            HandOverlay(frame: frame, showMap: true)
                        } else {
                            Color.black.opacity(0.45)
                        }
                        phaseOverlay
                        VStack {
                            Spacer()
                            HStack(spacing: 6) {
                                Text(workspace.liveOperatorPalmPx.map { "Palm \(Int($0))px" } ?? "No desk hand")
                                Text("Gate ≥\(Int(workspace.minOperatorPalmPx))px").foregroundStyle(frost)
                                if workspace.ignoredBystanders > 0 {
                                    Text("· \(workspace.ignoredBystanders) far blocked").foregroundStyle(.orange)
                                }
                                Spacer()
                                if recorder.recording {
                                    Text("Frames: \(recorder.currentClipValidFrames)/30")
                                        .foregroundStyle(recorder.currentClipValidFrames >= 30 ? frost : .orange)
                                }
                            }
                            .font(.caption2.monospaced().weight(.semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black.opacity(0.75), in: Capsule())
                            .padding(6)
                        }
                    }
                    .frame(height: 178)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(phaseBorderColor, lineWidth: recorder.recording ? 3 : 1))

                    HStack(spacing: 8) {
                        Button("Calibrate desk distance") {
                            workspace.calibrateDeskDistance()
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                        Button("Undo last clip") {
                            recorder.undoLastClip()
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(recorder.recording || recorder.lastClipID == nil)
                        Button("Compare trackers") { workspace.startComparison() }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(recorder.recording || !workspace.running || !workspace.airControlEnabled)
                            .help("Compare 90 stationary frames in memory with local MediaPipe. No mouse events or video files.")
                    }
                    HStack {
                        Text(String(format: "Pinch %.2f", workspace.pinchThreshold))
                        Slider(value: $workspace.pinchThreshold, in: 0.10...0.35, step: 0.01)
                        Button("Reset") { workspace.pinchThreshold = 0.19 }
                    }.font(.caption.monospaced())
                    Text(workspace.comparison.isEmpty ? workspace.inputMetrics : workspace.comparison)
                        .font(.caption2.monospaced()).foregroundStyle(frost).lineLimit(2)
                }
                .frame(maxWidth: .infinity)

                // Hands-free batch controls
                VStack(alignment: .leading, spacing: 8) {
                    Text("SESSION & SPLIT (KEEP SESSIONS SEPARATE)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("train-01", text: $recorder.sessionID)
                            .textFieldStyle(.roundedBorder)
                            .disabled(recorder.recording)
                        Picker("Split", selection: $recorder.split) {
                            ForEach(DatasetSplit.allCases) { s in Text(s.rawValue.uppercased()).tag(s) }
                        }
                        .labelsHidden().frame(width: 82)
                        .disabled(recorder.recording)
                    }

                    Text("TARGET GESTURE & REPS")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("Class", selection: $recorder.activeLabel) {
                        ForEach(GestureClass.allCases) { cls in
                            let count = recorder.inventory.clipCountsByClass[recorder.split]?[cls] ?? 0
                            Text("\(cls.displayName) [\(count)]").tag(cls)
                        }
                    }
                    .labelsHidden()
                    .disabled(recorder.recording)

                    HStack(spacing: 6) {
                        Picker("Reps", selection: $recorder.batchReps) {
                            Text("1 rep").tag(1)
                            Text("10 reps").tag(10)
                            Text("20 reps").tag(20)
                        }
                        .labelsHidden().frame(width: 82)
                        .disabled(recorder.recording)

                        if recorder.recording {
                            Button("Stop Batch") { recorder.stop() }
                                .buttonStyle(.borderedProminent).tint(.orange)
                                .frame(maxWidth: .infinity)
                        } else {
                            Button("Start Batch") { recorder.startBatch() }
                                .buttonStyle(.borderedProminent).tint(.teal)
                                .frame(maxWidth: .infinity)
                                .disabled(!workspace.running)
                        }
                    }

                    Button("Record 30s Continuous Idle (Hard Negatives)") {
                        recorder.startContinuousIdle(durationSeconds: 30)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .disabled(recorder.recording || !workspace.running)

                    Text(recorder.lastMessage)
                        .font(.caption2.monospaced())
                        .foregroundStyle(frost)
                        .lineLimit(2)
                }
                .padding(10)
                .frame(width: 305)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            }

            // 12-class clip coverage grid for the selected split
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("\(recorder.split.rawValue.uppercased()) COVERAGE BY CLASS (CLICK A TILE TO SELECT · TARGET 30+ CMD / 60+ IDLE)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("python3 studio/experiments/train_gestures.py")
                        .font(.caption2.monospaced()).foregroundStyle(frost)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 6), spacing: 5) {
                    ForEach(GestureClass.allCases) { cls in
                        let count = recorder.inventory.clipCountsByClass[recorder.split]?[cls] ?? 0
                        let target = recorder.split == .train ? cls.targetClipsPerTrain : max(10, cls.targetClipsPerTrain / 2)
                        let selected = recorder.activeLabel == cls
                        let done = count >= target
                        Button {
                            if !recorder.recording { recorder.activeLabel = cls }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cls.shortName).font(.caption2.weight(.semibold)).lineLimit(1)
                                Text("\(count)/\(target)")
                                    .font(.caption2.monospaced().weight(.bold))
                                    .foregroundStyle(done ? frost : .secondary)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(selected ? frost.opacity(0.22) : .white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(selected ? frost : (done ? frost.opacity(0.4) : .white.opacity(0.08)), lineWidth: selected ? 1.5 : 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(9)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var phaseBorderColor: Color {
        switch recorder.phase {
        case .idle: .white.opacity(0.14)
        case .countdown: .yellow
        case .capturing: frost
        case .rest: .indigo
        }
    }

    @ViewBuilder
    private var phaseOverlay: some View {
        switch recorder.phase {
        case .idle:
            EmptyView()
        case let .countdown(rem, rep, total):
            VStack(spacing: 4) {
                Text("GET READY · REP \(rep)/\(total)").font(.caption.monospaced().weight(.bold)).foregroundStyle(.yellow)
                Text(String(format: "%.1fs", rem)).font(.system(size: 36, weight: .bold, design: .monospaced)).foregroundStyle(.yellow)
                Text(recorder.activeLabel.displayName).font(.caption.weight(.semibold))
            }
            .padding(12)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 14))
        case let .capturing(rem, rep, total, isIdle):
            VStack(spacing: 4) {
                Text(isIdle ? "ACT NATURALLY (TYPE / REST / MOVE)" : "PERFORM NOW · REP \(rep)/\(total)")
                    .font(.caption.monospaced().weight(.bold)).foregroundStyle(frost)
                Text(String(format: "%.1fs", rem)).font(.system(size: 34, weight: .bold, design: .monospaced)).foregroundStyle(frost)
                Text(recorder.activeLabel.displayName).font(.caption.weight(.semibold))
            }
            .padding(12)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
        case let .rest(rem, rep, total):
            VStack(spacing: 4) {
                Text("RELAX · NEXT REP \(rep + 1)/\(total)").font(.caption.monospaced().weight(.bold)).foregroundStyle(.white)
                Text(String(format: "%.1fs", rem)).font(.title2.monospaced().bold()).foregroundStyle(.secondary)
            }
            .padding(10)
            .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 12))
        }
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

private struct ContextStatus: View {
    @ObservedObject var workspace: SpatialWorkspace
    @ObservedObject var monitor: OfficeMonitor


    var body: some View {
        HStack(spacing: 6) {
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                let state = workspace.worldState(at: ProcessInfo.processInfo.systemUptime)
                let decision = ContextReasoner.evaluate(state)
                Label(decision.title, systemImage: decision.icon)
                    .font(.callout).foregroundStyle(decision.goal == .privacy ? Color.orange : frost)
                    .lineLimit(1).help(decision.reason)
                Button("Why?") { workspace.explanation = decision }
                    .controlSize(.small)
            }
            .popover(item: $workspace.explanation) { snapshot in
                VStack(alignment: .leading, spacing: 10) {
                    Text("Decision at selection").font(.caption).foregroundStyle(.secondary)
                    Label(snapshot.title, systemImage: snapshot.icon).font(.headline)
                    Text(snapshot.reason)
                    Text(snapshot.limit).foregroundStyle(.secondary)
                    Divider()
                    Text("Recommendations are advisory. Separately armed protections can act.").font(.caption)
                }
                .frame(width: 320, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding()
            }
            Spacer()
            Button("Inspect", systemImage: "viewfinder") { workspace.showInspector = true }
                .controlSize(.small)
                .disabled(!workspace.running || workspace.showPlanner || workspace.gestureRecorder.recording)
                .popover(isPresented: $workspace.showInspector) {
                    InspectionPanel(workspace: workspace, session: workspace.inspection)
                }
            Button("Plan", systemImage: "list.bullet.rectangle") { workspace.showPlanner = true }
                .controlSize(.small)
                .disabled(!workspace.running)
                .popover(isPresented: $workspace.showPlanner) {
                    AgentPanel(workspace: workspace, planner: workspace.planner)
                }
            Toggle("Private work", isOn: $workspace.privateWork)
                .toggleStyle(.switch).controlSize(.small).tint(.teal)
                .disabled(!workspace.running)
                .help("Mark this session as sensitive. Automatic protection requires separate opt-in. Resets when the desk camera stops.")
            if monitor.running {
                if workspace.privateWork && monitor.calibrated && !monitor.mapping {
                    Toggle("Auto shield", isOn: $monitor.protectApproaches)
                        .toggleStyle(.switch).controlSize(.small)
                        .help("Cover displays on a sustained predicted approach. One use. May detect your own track.")
                } else {
                    Text("Office live").font(.caption).foregroundStyle(frost)
                }
                Button("Stop office feed", systemImage: "video.fill") { monitor.stop() }
                    .tint(.orange).controlSize(.small)
            }
        }
    }
}
