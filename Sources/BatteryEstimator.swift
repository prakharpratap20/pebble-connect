import Foundation

/// The band only reports whole battery percentages. This estimates the value between
/// steps from how fast the level has been changing (time between recent 1% steps).
struct BatteryEstimate {
    let value: Double        // estimated percentage
    let ratePerHour: Double  // negative while draining
    let hoursLeft: Double?   // to empty (draining) or full (charging)
}

enum BatteryEstimator {
    struct Reading { let date: Date; let level: Int; let charging: Bool }

    /// A level change only counts as a precise "step" if we were also listening just before it.
    static let maxGap: TimeInterval = 180

    static func estimate(_ readings: [Reading], now: Date = Date()) -> BatteryEstimate? {
        guard let last = readings.last else { return nil }
        // Only use the current charge/discharge run.
        var run: [Reading] = []
        for r in readings.reversed() {
            if r.charging != last.charging { break }
            run.insert(r, at: 0)
        }
        // Moments where the level stepped by 1 in the expected direction, observed closely.
        var steps: [Reading] = []
        for (prev, cur) in zip(run, run.dropFirst())
        where cur.date.timeIntervalSince(prev.date) <= maxGap
            && abs(cur.level - prev.level) == 1
            && (last.charging ? cur.level > prev.level : cur.level < prev.level) {
            steps.append(cur)
        }
        guard steps.count >= 2, let lastStep = steps.last, lastStep.level == last.level else { return nil }
        let recent = Array(steps.suffix(6))
        let hours = recent.last!.date.timeIntervalSince(recent.first!.date) / 3600
        guard hours > 0 else { return nil }
        let rate = Double(recent.last!.level - recent.first!.level) / hours
        // Assume the band rounds: at the step the true value crossed the half-way mark.
        let L = Double(lastStep.level)
        let start = rate < 0 ? L + 0.5 : L - 0.5
        let elapsed = now.timeIntervalSince(lastStep.date) / 3600
        let value = min(max(start + rate * elapsed, L - 0.5), L + 0.49)
        let left: Double? = rate < 0 ? value / -rate : (100 - value) / rate
        return BatteryEstimate(value: min(max(value, 0), 100), ratePerHour: rate, hoursLeft: left)
    }
}
