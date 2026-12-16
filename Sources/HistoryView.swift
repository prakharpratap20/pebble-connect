import SwiftUI
import Charts

/// Day-by-day view of everything stored in HistoryStore.
struct HistoryView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var dayOffset = 0
    @State private var data = DayData()

    struct DayData {
        var heartRate: [HistoryStore.HRPoint] = []
        var steps: [(date: Date, steps: Int, calories: Int, distance: Int)] = []
        var spo2: [HistoryStore.Sample] = []
        var sleep: [HistoryStore.SleepStage] = []
    }

    private var cal: Calendar { Calendar.current }
    private var day: Date { cal.date(byAdding: .day, value: -dayOffset, to: cal.startOfDay(for: Date()))! }
    private var dayRange: DateInterval { cal.dateInterval(of: .day, for: day)! }
    /// Chart time range: past days show the whole day; today shows midnight → an hour past now (at least 6 h).
    private var xDomain: ClosedRange<Date> {
        guard dayOffset == 0 else { return dayRange.start...dayRange.end }
        let nextHour = cal.dateInterval(of: .hour, for: Date())!.end.addingTimeInterval(3600)
        let end = min(max(nextHour, dayRange.start.addingTimeInterval(6 * 3600)), dayRange.end)
        return dayRange.start...end
    }
    /// Hour-label spacing that keeps roughly 4–8 labels whatever the range.
    private var axisStride: Int {
        let hours = xDomain.upperBound.timeIntervalSince(xDomain.lowerBound) / 3600
        return hours <= 8 ? 1 : hours <= 16 ? 2 : 6
    }

    /// The night that ends on the selected day: noon the day before → noon.
    private var nightRange: DateInterval {
        DateInterval(start: day.addingTimeInterval(-12 * 3600), duration: 24 * 3600)
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("History").font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Picker("Day", selection: $dayOffset) {
                    ForEach((0..<BLEManager.historyDays).reversed(), id: \.self) { o in
                        Text(label(for: o)).tag(o)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 470)
                syncStatus
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            HStack(spacing: 10) { heartRateCard; stepsCard }
            HStack(spacing: 10) { spo2Card; sleepCard }
        }
        .frame(maxHeight: .infinity)
        .task(id: "\(dayOffset)-\(ble.historyVersion)") { load() }
    }

    @ViewBuilder private var syncStatus: some View {
        HStack(spacing: 6) {
            if ble.syncing {
                ProgressView().controlSize(.small)
                Text("Syncing…").font(.caption).foregroundStyle(.secondary)
            } else if let last = ble.lastSync {
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    Text("Synced \(last.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))")
                        .font(.caption).foregroundStyle(.secondary)
                        .id(ctx.date)
                }
            }
        }
    }

    private func load() {
        let s = HistoryStore.shared
        data = DayData(heartRate: s.heartRate(in: dayRange), steps: s.steps(in: dayRange),
                       spo2: s.spo2(in: dayRange), sleep: s.sleep(in: nightRange))
    }

    private func label(for offset: Int) -> String {
        if offset == 0 { return "Today" }
        if offset == 1 { return "Yesterday" }
        let d = cal.date(byAdding: .day, value: -offset, to: Date())!
        return d.formatted(.dateTime.weekday(.abbreviated).day())
    }

    // MARK: Cards

    private var heartRateCard: some View {
        let bpms = data.heartRate.map(\.bpm)
        let summary = bpms.isEmpty ? ""
            : "avg \(bpms.reduce(0, +) / bpms.count) · min \(bpms.min()!) · max \(bpms.max()!) bpm"
        let live = smoothedLive
        let logged = data.heartRate.filter { $0.source != "live" }
        return card("Heart rate", "heart.fill", .red, summary, empty: data.heartRate.isEmpty) {
            Chart {
                ForEach(live) { p in
                    LineMark(x: .value("Time", p.date), y: .value("BPM", p.bpm),
                             series: .value("Segment", p.source))
                        .foregroundStyle(.red.opacity(0.6))
                        .interpolationMethod(.monotone)
                }
                ForEach(logged) { p in
                    PointMark(x: .value("Time", p.date), y: .value("BPM", p.bpm))
                        .foregroundStyle(.red)
                }
            }
            .chartXScale(domain: xDomain)
            .chartYScale(domain: .automatic(includesZero: false))
            .chartXAxis { hourAxis }
        }
    }

    /// Live per-minute readings averaged into 5-minute blocks; gaps over 15 minutes break the line.
    private var smoothedLive: [HistoryStore.HRPoint] {
        let live = data.heartRate.filter { $0.source == "live" }
        let buckets = Dictionary(grouping: live) { p in
            Int(p.date.timeIntervalSince1970) / 300 * 300
        }
        var out: [HistoryStore.HRPoint] = []
        var segment = 0
        var lastStart: Int?
        for start in buckets.keys.sorted() {
            if let l = lastStart, start - l > 900 { segment += 1 }
            lastStart = start
            let vals = buckets[start]!.map(\.bpm)
            out.append(.init(date: Date(timeIntervalSince1970: TimeInterval(start + 150)),
                             bpm: vals.reduce(0, +) / vals.count, source: "live-\(segment)"))
        }
        return out
    }

    private var stepsCard: some View {
        let total = data.steps.reduce(0) { $0 + $1.steps }
        let km = Double(data.steps.reduce(0) { $0 + $1.distance }) / 1000
        let kcal = data.steps.reduce(0) { $0 + $1.calories } / 1000
        return card("Steps", "figure.walk", .green,
                    "\(total) steps · \(String(format: "%.2f", km)) km · \(kcal) kcal",
                    empty: data.steps.isEmpty) {
            Chart(data.steps, id: \.date) { s in
                BarMark(x: .value("Hour", s.date, unit: .hour), y: .value("Steps", s.steps))
                    .foregroundStyle(.green)
            }
            .chartXScale(domain: xDomain)
            .chartXAxis { hourAxis }
        }
    }

    private var spo2Card: some View {
        let vals = data.spo2.map(\.value)
        let summary = vals.isEmpty ? ""
            : "avg \(vals.reduce(0, +) / vals.count)% · min \(vals.min()!)%"
        return card("Blood oxygen (SpO2)", "drop.fill", .blue, summary, empty: data.spo2.isEmpty) {
            Chart(data.spo2) { s in
                LineMark(x: .value("Time", s.date), y: .value("SpO2", s.value)).foregroundStyle(.blue.opacity(0.5))
                PointMark(x: .value("Time", s.date), y: .value("SpO2", s.value)).foregroundStyle(.blue)
            }
            .chartXScale(domain: xDomain)
            .chartYScale(domain: 85...100)
            .chartXAxis { hourAxis }
        }
    }

    private var sleepCard: some View {
        let asleep = data.sleep.filter { $0.stage != 5 }.reduce(0) { $0 + $1.minutes }
        let summary = data.sleep.isEmpty ? ""
            : "\(asleep / 60)h \(asleep % 60)m asleep"
        return card("Sleep (night before)", "bed.double.fill", .indigo, summary,
                    empty: data.sleep.isEmpty, emptyText: "No sleep recorded for this night") {
            Chart(data.sleep) { s in
                BarMark(xStart: .value("Start", s.start), xEnd: .value("End", s.end),
                        y: .value("Stage", Self.stageName(s.stage)))
                    .foregroundStyle(by: .value("Stage", Self.stageName(s.stage)))
            }
            .chartForegroundStyleScale([
                "Awake": Color.orange, "REM": Color.cyan, "Light": Color.indigo.opacity(0.6), "Deep": Color.indigo,
            ])
            .chartYScale(domain: ["Awake", "REM", "Light", "Deep"])
            .chartYAxis { AxisMarks(position: .leading) }
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 3)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour())
                }
            }
            .chartLegend(.hidden)
            .padding(.top, 6)
        }
    }

    static func stageName(_ s: Int) -> String {
        switch s {
        case 2: return "Light"
        case 3: return "Deep"
        case 4: return "REM"
        case 5: return "Awake"
        default: return "Stage \(s)"
        }
    }

    private var hourAxis: some AxisContent {
        AxisMarks(values: .stride(by: .hour, count: axisStride)) { _ in
            AxisGridLine()
            AxisValueLabel(format: .dateTime.hour())
        }
    }

    private func card<C: View>(_ title: String, _ icon: String, _ color: Color, _ summary: String,
                               empty: Bool = false, emptyText: String = "No data for this day",
                               @ViewBuilder chart: () -> C) -> some View {
        VStack(spacing: 4) {
            HStack {
                Label(title, systemImage: icon).font(.subheadline.bold()).foregroundStyle(color)
                Spacer()
                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            chart()
                .frame(minHeight: 70, maxHeight: .infinity)
                .opacity(empty ? 0.25 : 1)
                .overlay {
                    if empty { Text(emptyText).font(.caption).foregroundStyle(.secondary) }
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .card()
    }
}
