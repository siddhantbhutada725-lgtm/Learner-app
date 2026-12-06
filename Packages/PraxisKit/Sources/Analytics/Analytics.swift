import Foundation

/// Event-to-rollup projections, metric definitions, small-sample guards, chart preparation.
///
/// Landing in **M8**. Everything here is a *projection* — rebuildable from the `event`
/// journal and never authoritative (ADR-009).
public enum Analytics {
    public static let plannedMilestone = "M8"
}

public struct ChartDataPoint: Sendable, Equatable {
    public let x: Double
    public let y: Double
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct ChartDataPreparer: Sendable {
    public init() {}
    /// Largest-Triangle-Three-Buckets is intentionally deterministic and keeps a 2k cap.
    public func downsample(_ points: [ChartDataPoint], to maxPoints: Int) -> [ChartDataPoint] {
        guard points.count > maxPoints, maxPoints >= 3 else { return points }
        var result: [ChartDataPoint] = [points[0]]
        let bucketCount = maxPoints - 2
        let bucketSize = Double(points.count - 2) / Double(bucketCount)
        for bucket in 0..<bucketCount {
            let start = Int(Double(bucket) * bucketSize) + 1
            let end = min(points.count - 1, Int(Double(bucket + 1) * bucketSize) + 1)
            guard start < end else { continue }
            let averageX = points[start..<end].reduce(0.0) { $0 + $1.x } / Double(end - start)
            let averageY = points[start..<end].reduce(0.0) { $0 + $1.y } / Double(end - start)
            let candidate = points[start..<end].max { pointA, pointB in
                abs((pointA.y - averageY) * (points[result.count - 1].x - averageX)
                    - (points[result.count - 1].y - averageY) * (pointA.x - averageX))
                <
                abs((pointB.y - averageY) * (points[result.count - 1].x - averageX)
                    - (points[result.count - 1].y - averageY) * (pointB.x - averageX))
            }
            if let candidate { result.append(candidate) }
        }
        result.append(points[points.count - 1])
        return result
    }
}
