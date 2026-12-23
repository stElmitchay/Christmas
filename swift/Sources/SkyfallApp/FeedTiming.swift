import Foundation

/// Measures delivered frames and processing age. Gaps are not hardware drop counts.
struct FeedTiming {
    private var start: Double?
    private var previous: Double?
    private var ages: [Double] = []
    private var gaps = 0
    private(set) var summary = "Sampling…"

    mutating func record(captured: Double, received: Double, gap: Double) {
        guard received >= captured else { return }
        if let previous, captured - previous > gap { gaps += 1 }
        previous = captured
        if start == nil { start = received }
        ages.append((received - captured) * 1000)
        guard let start, received - start >= 2 || ages.count >= 240 else { return }
        let p95 = ages.sorted()[Int(ceil(0.95 * Double(ages.count))) - 1]
        let rate = Double(ages.count - 1) / max(received - start, 0.001)
        summary = String(format: "%.1f fps · p95 %.0f ms · %d gaps", rate, p95, gaps)
        ages.removeAll(keepingCapacity: true)
        gaps = 0
        self.start = nil
    }
}
