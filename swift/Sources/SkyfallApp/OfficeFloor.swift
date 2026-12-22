import Foundation
import simd

/// Maps four screen corners (far left, far right, near right, near left)
/// to the existing six-by-four metre reference floor.
struct OfficeFloor {
    private let inverse: simd_double3x3

    init?(_ points: [CGPoint]) {
        guard points.count == 4, points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) else { return nil }
        let p = points.map { SIMD2<Double>($0.x, $0.y) }
        func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { a.x * b.y - a.y * b.x }
        for i in 0..<4 {
            let a = p[(i+1)%4] - p[i], b = p[(i+2)%4] - p[(i+1)%4]
            guard cross(a, b) > 0.01 else { return nil }
        }
        let a = p[1] - p[2], b = p[3] - p[2], c = (p[0] - p[1]) + (p[2] - p[3])
        let g = cross(c,b) / cross(a,b), h = cross(a,c) / cross(a,b)
        let x = p[1] * (1 + g) - p[0], y = p[3] * (1 + h) - p[0]
        let forward = simd_double3x3(columns: (SIMD3(x.x,x.y,g), SIMD3(y.x,y.y,h), SIMD3(p[0].x,p[0].y,1)))
        guard abs(forward.determinant) > 1e-6 else { return nil }
        inverse = forward.inverse
    }

    func project(_ foot: CGPoint) -> CGPoint? {
        let v = inverse * SIMD3<Double>(foot.x, foot.y, 1)
        guard v.z > 1e-6 else { return nil }
        let x = v.x / v.z, y = v.y / v.z
        guard (-0.001...1.001).contains(x), (-0.001...1.001).contains(y) else { return nil }
        return CGPoint(x: min(1,max(0,x))*6, y: (1-min(1,max(0,y)))*4)
    }
}

/// Short-lived track IDs. Closest predicted foot wins, with one match per detection.
struct OfficeAssociation {
    private struct Track {
        var point: CGPoint
        var velocity: CGPoint
        var time: Double
    }
    private var tracks: [Int: Track] = [:]
    private var nextID = 1

    mutating func update(_ feet: [CGPoint], at time: Double) -> [RoomTrackPoint] {
        tracks = tracks.filter { time - $0.value.time <= 0.75 }
        var edges: [(distance: Double, id: Int, index: Int)] = []
        for (id, track) in tracks {
            let dt = time - track.time
            guard dt > 0 else { continue }
            let predicted = CGPoint(x: track.point.x + track.velocity.x * dt,
                                    y: track.point.y + track.velocity.y * dt)
            for (index, point) in feet.enumerated() {
                let distance = hypot(point.x - predicted.x, point.y - predicted.y)
                if distance < 0.42 + dt * 2.2 { edges.append((distance, id, index)) }
            }
        }
        var assignments: [Int: Int] = [:]
        var used = Set<Int>()
        for edge in edges.sorted(by: { $0.distance == $1.distance ? $0.id < $1.id : $0.distance < $1.distance }) {
            guard assignments[edge.index] == nil, used.insert(edge.id).inserted else { continue }
            assignments[edge.index] = edge.id
        }
        var samples: [RoomTrackPoint] = []
        for (index, point) in feet.enumerated() {
            let id = assignments[index] ?? nextID
            if assignments[index] == nil { nextID += 1 }
            var velocity = CGPoint.zero
            if let old = tracks[id] {
                let dt = max(0.05, time - old.time)
                velocity.x = 0.5 * old.velocity.x + 0.5 * (point.x - old.point.x) / dt
                velocity.y = 0.5 * old.velocity.y + 0.5 * (point.y - old.point.y) / dt
            }
            tracks[id] = Track(point: point, velocity: velocity, time: time)
            samples.append(RoomTrackPoint(time: time, trackID: id, x: point.x, y: point.y, occluded: false))
        }
        return samples
    }
}
