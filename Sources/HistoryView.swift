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
        let pts = smoothedHR
        let bpms = pts.map(\.bpm)
        let summary = bpms.isEmpty ? ""
            : "avg \(bpms.reduce(0, +) / bpms.count) · min \(bpms.min()!) · max \(bpms.max()!) bpm"
        let lo = Double(((bpms.min() ?? 60) - 5) / 10 * 10), hi = Double(((bpms.max() ?? 100) + 14) / 10 * 10)
        let single = Set(Dictionary(grouping: pts, by: \.source).filter { $0.value.count == 1 }.keys)
        return card("Heart rate", "heart.fill", .red, summary, empty: pts.isEmpty) {
            Chart {
                ForEach(pts) { p in
                    AreaMark(x: .value("Time", p.date), yStart: .value("Base", lo), yEnd: .value("BPM", Double(p.bpm)),
                             series: .value("Segment", p.source))
                        .foregroundStyle(.linearGradient(colors: [.red.opacity(0.3), .red.opacity(0.02)],
                                                         startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("Time", p.date), y: .value("BPM", p.bpm),
                             series: .value("Segment", p.source))
                        .foregroundStyle(.red)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                    if single.contains(p.source) {
                        PointMark(x: .value("Time", p.date), y: .value("BPM", p.bpm))
                            .foregroundStyle(.red).symbolSize(20)
                    }
                }
            }
            .chartXScale(domain: xDomain)
            .chartYScale(domain: lo...hi)
            .chartXAxis { hourAxis }
        }
    }

    /// Every reading (live and band-logged) as one series: 10-minute medians, then a 3-point
    /// median across neighbours to drop one-off spikes. Gaps over 40 minutes break the line.
    private var smoothedHR: [HistoryStore.HRPoint] {
        func median(_ v: [Int]) -> Int { let s = v.sorted(); return s[s.count / 2] }
        let buckets = Dictionary(grouping: data.heartRate.filter { (30...220).contains($0.bpm) }) {
            Int($0.date.timeIntervalSince1970) / 600 * 600
        }
        var segments: [[(t: Int, bpm: Int)]] = []
        var lastT: Int?
        for t in buckets.keys.sorted() {
            if lastT == nil || t - lastT! > 2400 { segments.append([]) }
            lastT = t
            segments[segments.count - 1].append((t, median(buckets[t]!.map(\.bpm))))
        }
        var out: [HistoryStore.HRPoint] = []
        for (n, seg) in segments.enumerated() {
            for (i, p) in seg.enumerated() {
                let bpm = seg.count < 3 ? p.bpm
                    : median([seg[max(i - 1, 0)].bpm, p.bpm, seg[min(i + 1, seg.count - 1)].bpm])
                out.append(.init(date: Date(timeIntervalSince1970: TimeInterval(p.t + 300)),
                                 bpm: bpm, source: "seg-\(n)"))
            }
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

    /// One night's totals, from its stages (stage 5 = awake).
    struct NightSummary {
        let bed: Date, wake: Date
        let deep: Int, light: Int, rem: Int, awake: Int
        var asleep: Int { deep + light + rem }
        init?(_ stages: [HistoryStore.SleepStage]) {
            guard let f = stages.first, let l = stages.last else { return nil }
            bed = f.start; wake = l.end
            func sum(_ k: Int) -> Int { stages.filter { $0.stage == k }.reduce(0) { $0 + $1.minutes } }
            deep = sum(3); light = sum(2); rem = sum(4); awake = sum(5)
        }
    }

    /// Every stored night, oldest first. A night is the noon-to-noon window it ends in.
    private var allNights: [NightSummary] {
        let end = cal.startOfDay(for: Date()).addingTimeInterval(36 * 3600)
        let stages = HistoryStore.shared.sleep(in: DateInterval(start: end.addingTimeInterval(-60 * 86400), end: end))
        let byNight = Dictionary(grouping: stages) { cal.startOfDay(for: $0.start.addingTimeInterval(12 * 3600)) }
        return byNight.keys.sorted().compactMap { NightSummary(byNight[$0]!) }
    }

    private var sleepCard: some View {
        let night = NightSummary(data.sleep)
        let nights = allNights
        let title = dayOffset == 0 ? "Last night" : "Night before \(label(for: dayOffset).lowercased())"
        return card("Sleep", "bed.double.fill", .indigo, "", empty: false) {
            HStack(alignment: .top, spacing: 0) {
                if let night {
                    sleepColumn(title, total: night.asleep, times: "\(Self.clock(night.bed)) – \(Self.clock(night.wake))",
                                deep: night.deep, light: night.light, rem: night.rem, awake: night.awake)
                } else {
                    emptyColumn(title, "No sleep recorded")
                }
                Divider().padding(.horizontal, 14)
                if nights.isEmpty {
                    emptyColumn("Average", "No nights yet")
                } else {
                    averageColumn(nights)
                }
            }
            .padding(.top, 4)
        }
    }

    private func averageColumn(_ nights: [NightSummary]) -> some View {
        let n = nights.count
        func avg(_ k: KeyPath<NightSummary, Int>) -> Int { (nights.reduce(0) { $0 + $1[keyPath: k] } + n / 2) / n }
        return sleepColumn("Average · \(n) night\(n == 1 ? "" : "s")", total: avg(\.asleep),
                           times: "\(Self.avgClock(nights.map(\.bed))) – \(Self.avgClock(nights.map(\.wake)))",
                           deep: avg(\.deep), light: avg(\.light), rem: avg(\.rem), awake: avg(\.awake))
    }

    private func sleepColumn(_ title: String, total: Int, times: String,
                             deep: Int, light: Int, rem: Int, awake: Int) -> some View {
        let all = max(1, deep + light + rem + awake)
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(Self.hm(total)).font(.title2.bold()).monospacedDigit()
            Text(times).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            Spacer(minLength: 4)
            ForEach([(3, "Deep", deep), (2, "Light", light), (4, "REM", rem), (5, "Awake", awake)], id: \.0) { k, name, m in
                HStack(spacing: 6) {
                    Circle().fill(Self.stageColor(k)).frame(width: 7, height: 7)
                    Text(name).font(.caption)
                    Spacer()
                    Text(Self.hm(m)).font(.caption).monospacedDigit()
                    Text("\(Int((Double(m) * 100 / Double(all)).rounded()))%").font(.caption).foregroundStyle(.secondary)
                        .monospacedDigit().frame(width: 32, alignment: .trailing)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emptyColumn(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func hm(_ m: Int) -> String { m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m" }
    static func clock(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }
    /// Average clock time across nights, measured from noon so times either side of midnight average sensibly.
    static func avgClock(_ ds: [Date]) -> String {
        let c = Calendar.current
        let mins = ds.map { d -> Int in
            let k = c.dateComponents([.hour, .minute], from: d)
            return ((k.hour! + 12) % 24) * 60 + k.minute!                   // minutes since noon
        }
        let a = (mins.reduce(0, +) + mins.count / 2) / mins.count
        let t = c.date(bySettingHour: ((a / 60) + 12) % 24, minute: a % 60, second: 0, of: Date())!
        return clock(t)
    }

    static func stageRow(_ s: Int) -> Int {
        switch s { case 3: return 0; case 2: return 1; case 4: return 2; default: return 3 }
    }

    static func stageColor(_ s: Int) -> Color {
        switch s { case 3: return .indigo; case 2: return .indigo.opacity(0.55); case 4: return .cyan; default: return .orange }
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
