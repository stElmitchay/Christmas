import SwiftUI

struct OfficeControls: View {
    @ObservedObject var workspace: SpatialWorkspace
    @ObservedObject var monitor: OfficeMonitor

    var body: some View {
        HStack(spacing: 10) {
            if monitor.running {
                Button("Stop feed") { monitor.stop() }.tint(.orange).buttonStyle(.borderedProminent)
                Toggle("Camera preview", isOn: $monitor.showCamera).disabled(monitor.mapping)
                Button(monitor.mapping ? "Cancel map" : "Map floor") { monitor.toggleMapping() }
                    .disabled(monitor.frame == nil)
                Toggle("Across tabs", isOn: $monitor.keepAcrossTabs)
                    .help("Keep this feed active while switching tabs until stopped, minimized or closed.")
                Spacer()
                Text(monitor.status).font(.caption.monospaced()).lineLimit(1)
            } else {
                Picker("Source", selection: $monitor.selected) {
                    Text("Use desk camera").tag("")
                    ForEach(monitor.sources) { source in Text(source.name).tag(source.id) }
                }.labelsHidden().frame(maxWidth: 245)
                Button { monitor.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh cameras")
                Stepper("Starting count  \(monitor.baseline)", value: $monitor.baseline, in: 0...500)
                    .fixedSize()
                Spacer()
                Button("Start live") { workspace.startLiveOffice() }
                    .disabled(!workspace.running || workspace.officeReplayRunning || workspace.veil.active)
                    .buttonStyle(.borderedProminent).tint(.teal)
                    .help("Uses the selected camera locally. Stops on tab change unless Across tabs is enabled.")
            }
        }
        .font(.callout)
        .onAppear { monitor.refresh() }
    }
}

struct LiveOfficeDetails: View {
    @ObservedObject var monitor: OfficeMonitor
    private let steps = ["far left", "far right", "near right", "near left"]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if monitor.mapping {
                Text("Tap the \(steps[min(3, monitor.corners.count)]) corner · \(monitor.corners.count + 1) of 4")
                    .font(.headline)
                Text("Use a 6 × 4 m floor rectangle. Applying the map starts a fresh count.")
            } else if monitor.running {
                HStack {
                    Text("Door \(Int(monitor.doorway * 100))%")
                    Slider(value: $monitor.doorway, in: 0.15...0.85, step: 0.01)
                        .onChange(of: monitor.doorway) { _, _ in monitor.resetCounts() }
                    Toggle("Enter to right", isOn: $monitor.reverse)
                        .onChange(of: monitor.reverse) { _, _ in monitor.resetCounts() }
                    Button("Reset counts") { monitor.resetCounts() }
                }
                Text("Moving the door or changing direction resets counts. Cross the line and stay on each side for at least half a second.")
                    .foregroundStyle(.secondary)
            } else { Text(monitor.status).foregroundStyle(.orange) }
            Text(monitor.events.isEmpty ? "No crossings yet" : monitor.events.prefix(3).joined(separator: "   ·   "))
                .font(.caption.monospaced()).foregroundStyle(.mint)
        }.font(.caption).padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct RoomPreview: View {
    @ObservedObject var monitor: OfficeMonitor
    let frame: OfficeFrame

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                Image(decorative: frame.image, scale: 1).resizable()
                Canvas { context, _ in
                    for box in frame.boxes {
                        let rect = CGRect(x: box.minX * size.width, y: box.minY * size.height,
                                          width: box.width * size.width, height: box.height * size.height)
                        context.stroke(Path(rect), with: .color(.mint), lineWidth: 2)
                    }
                    if !monitor.calibrated && !monitor.mapping {
                        let x = size.width * (monitor.reverse ? 1 - monitor.doorway : monitor.doorway)
                        var line = Path()
                        line.move(to: CGPoint(x: x, y: 0))
                        line.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(line, with: .color(.orange), lineWidth: 3)
                    }
                    if monitor.mapping {
                        for (i,p) in monitor.corners.enumerated() {
                            let c = CGPoint(x: p.x * size.width, y: p.y * size.height)
                            context.fill(Path(ellipseIn: CGRect(x: c.x-9, y: c.y-9, width: 18, height: 18)), with: .color(.teal))
                            context.draw(Text("\(i+1)").font(.caption.bold()).foregroundStyle(.white), at: c)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                guard size.width > 0, size.height > 0 else { return }
                monitor.mark(CGPoint(x: location.x/size.width, y: location.y/size.height))
            }
        }
        .aspectRatio(CGFloat(frame.image.width)/CGFloat(frame.image.height), contentMode: .fit)
        .frame(height: 190)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
