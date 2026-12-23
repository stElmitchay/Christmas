import Foundation

@main struct ProfileContext {
    static func main() {
        var motion = DeskMotion()
        var metrics = OfficeMetrics(mode: .live)
        var state = WorldState(desk: .occupied, privateWork: true, officeMapped: true)
        let start = ProcessInfo.processInfo.systemUptime
        var count = 0
        for i in 0..<3000 {
            let time = Double(i) / 15
            metrics.activeTracks = (0..<16).map { id in
                let x = 5.9 - Double((i + id * 6) % 90) / 16
                let y = Double(id % 8) / 2
                return AnonymousTrackState(id: id, x: x, y: y, lastSeen: time, zone: .openFloor, trail: [])
            }
            motion.observe(metrics, at: time)
            for offset in [0.0, 0.033] {
                state.approach = motion.observation(at: time + offset)
                if ContextReasoner.evaluate(state).goal == .privacy { count += 1 }
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print("Synthetic · 3000 office updates · 6000 decisions · privacy", count, "· elapsed seconds", elapsed)
    }
}
