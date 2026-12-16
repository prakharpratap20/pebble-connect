import SwiftUI
import CoreBluetooth
import Charts
import AppKit

@main
struct PebbleConnectApp: App {
    @StateObject private var ble = BLEManager()

    var body: some Scene {
        WindowGroup("Pebble Connect") {
            DetailView()
                .environmentObject(ble)
                .frame(minWidth: 900, minHeight: 580)
        }
        .defaultSize(width: 1024, height: 624)

        Window("Log & Developer Details", id: "log") {
            LogWindow().environmentObject(ble).frame(minWidth: 700, minHeight: 500)
        }
    }
}

struct LogWindow: View {
    @EnvironmentObject var ble: BLEManager
    var body: some View {
        TabView {
            LogView().tabItem { Text("Log") }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Button("Subscribe to all notifications") { ble.subscribeAll() }
                        .disabled(ble.connected == nil)
                    ForEach(ble.services, id: \.self) { s in ServiceView(service: s) }
                }
                .padding()
                .id(ble.refreshTick)
            }
            .tabItem { Text("Developer details") }
        }
        .padding()
    }
}

/// Shared look for every card so all tiles line up.
struct CardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(10)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.quaternary))
    }
}
extension View { func card() -> some View { modifier(CardStyle()) } }

struct DetailView: View {
    @EnvironmentObject var ble: BLEManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 10) {
            header
            MetricsView()
            HistoryView()
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Three equal columns: status | name | actions.
    private var header: some View {
        HStack {
            HStack(spacing: 8) {
                Circle()
                    .fill(ble.qcReady ? Color.green : (ble.connected != nil ? Color.orange : Color.gray))
                    .frame(width: 10, height: 10)
                Text(ble.qcReady ? "Connected" : (ble.connected != nil ? "Connecting…" : "Waiting for band"))
                    .foregroundStyle(.secondary)
                if ble.state != .poweredOn {
                    Text("Bluetooth \(ble.stateText)").foregroundStyle(.red).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 0) {
                Text("Pebble Qore").font(.title2.bold())
                Text(BLEManager.targetName).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)

            HStack {
                Button(ble.remindersEnabled ? "Reminders" : "Reminders off",
                       systemImage: ble.remindersEnabled ? "figure.walk.motion" : "figure.stand") {
                    ble.remindersEnabled.toggle()
                }
                .help(ble.remindersEnabled ? "Move reminders on: notify after 60 min without steps (not 11 PM–7 AM). Click to turn off."
                                           : "Move reminders off. Click to turn on.")
                .foregroundStyle(ble.remindersEnabled ? Color.primary : Color.secondary)
                Button("Find band", systemImage: "bell.and.waves.left.and.right") { ble.findWatch() }
                    .disabled(!ble.qcReady)
                Button("Log", systemImage: "list.bullet.rectangle") { openWindow(id: "log") }
            }
            .controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

struct MetricsView: View {
    @EnvironmentObject var ble: BLEManager
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 6)

    var body: some View {
        // Re-render every second so "live" badges and relative times stay current.
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let now = ctx.date
            let hrLive = ble.lastHeartbeat.map { now.timeIntervalSince($0) < 6 } ?? false
            LazyVGrid(columns: columns, spacing: 10) {
                tile(ble.heartRateIsEstimate ? "Heart rate (est.)" : "Heart rate", "heart.fill", .red,
                     ble.heartRate.map { "\($0)" }, "bpm",
                     note: hrLive ? "live" : (ble.qcReady ? "waiting for sensor…" : "—"), live: hrLive) {
                    sparkline
                }
                tile("Steps today", "figure.walk", .green, ble.steps.map { "\($0)" }, "steps",
                     note: stepsNote(now), live: stepping(now)) { EmptyView() }
                tile("Distance", "map.fill", .teal,
                     ble.distanceMeters.map { String(format: "%.2f", Double($0) / 1000) }, "km",
                     note: "today") { EmptyView() }
                tile("Calories", "flame.fill", .orange, ble.calories.map { "\($0)" }, "kcal",
                     note: "today") { EmptyView() }
                batteryTile(now)
                tile("Blood oxygen", "drop.fill", .blue, ble.latestSpO2.map { "\($0.value)" }, "%",
                     note: ble.latestSpO2.map { "at \($0.date.formatted(date: .omitted, time: .shortened))" }
                        ?? "no reading yet") { EmptyView() }
            }
        }
    }

    /// Last 10 minutes of live heart rate, tiny.
    @ViewBuilder private var sparkline: some View {
        if ble.heartRateHistory.count > 1 {
            Chart(ble.heartRateHistory, id: \.0) { p in
                LineMark(x: .value("Time", p.0), y: .value("BPM", p.1))
                    .foregroundStyle(.red)
                    .interpolationMethod(.catmullRom)
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartYScale(domain: .automatic(includesZero: false))
            .frame(height: 14)
            .padding(.horizontal, 8)
        }
    }

    private func batteryTile(_ now: Date) -> some View {
        let est = ble.battery == nil ? nil : BatteryEstimator.estimate(ble.batteryReadings, now: now)
        let value = est.map { String(format: "%.2f", $0.value) } ?? ble.battery.map { "\($0)" }
        let note: String
        if let est {
            let left = est.hoursLeft.map { h in h >= 1 ? "\(Int(h))h \(Int(h * 60) % 60)m" : "\(Int(h * 60))m" } ?? ""
            note = "est. \(String(format: "%+.1f%%/h", est.ratePerHour)) · \(left) \(est.ratePerHour < 0 ? "left" : "to full")"
        } else if let c = ble.charging {
            note = "\(c ? "charging" : "on battery") · learning rate…"
        } else {
            note = "—"
        }
        return tile("Battery", ble.charging == true ? "battery.100.bolt" : "battery.75", .primary,
                    value, "%", note: note) {
            ProgressView(value: est?.value ?? Double(ble.battery ?? 0), total: 100)
                .tint((ble.battery ?? 100) <= 20 ? .red : .green)
                .padding(.horizontal, 16)
        }
    }

    private func stepping(_ now: Date) -> Bool {
        ble.lastStepAt.map { now.timeIntervalSince($0) < 10 } ?? false
    }

    private func stepsNote(_ now: Date) -> String {
        if ble.steps == nil { return "—" }
        if stepping(now) { return "counting live" }
        guard let last = ble.lastStepAt else { return "up to date" }
        let s = Int(now.timeIntervalSince(last))
        let when = s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60) min" : "\(s / 3600)h \(s % 3600 / 60)m"
        return "last step \(when) ago"
    }

    private func tile<Extra: View>(_ title: String, _ icon: String, _ color: Color, _ value: String?,
                                   _ unit: String, note: String, live: Bool = false,
                                   @ViewBuilder extra: () -> Extra) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 5) {
                Label(title, systemImage: icon).font(.subheadline).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.8)
                if live { Circle().fill(.red).frame(width: 6, height: 6) }
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value ?? "—")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                Text(unit).font(.caption).foregroundStyle(.secondary)
            }
            ZStack { Color.clear; extra() }.frame(height: 14) // same height in every tile
            Text(note).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, minHeight: 90)
        .card()
    }
}

struct ServiceView: View {
    @EnvironmentObject var ble: BLEManager
    let service: CBService
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(service.uuid.uuidString).font(.headline.monospaced())
                if let n = KnownUUIDs.name(for: service.uuid) {
                    Text(n).foregroundStyle(.secondary)
                } else {
                    Text("custom / vendor").foregroundStyle(.orange)
                }
            }
            ForEach(service.characteristics ?? [], id: \.self) { c in
                CharacteristicRow(characteristic: c)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct CharacteristicRow: View {
    @EnvironmentObject var ble: BLEManager
    let characteristic: CBCharacteristic
    @State private var showWrite = false
    @State private var hex = ""

    var props: String {
        let p = characteristic.properties
        var out: [String] = []
        if p.contains(.read) { out.append("read") }
        if p.contains(.write) { out.append("write") }
        if p.contains(.writeWithoutResponse) { out.append("writeNR") }
        if p.contains(.notify) { out.append("notify") }
        if p.contains(.indicate) { out.append("indicate") }
        return out.joined(separator: " · ")
    }

    var body: some View {
        let c = characteristic
        let value = ble.values[ObjectIdentifier(c)]
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(c.uuid.uuidString).font(.callout.monospaced())
                    if let n = KnownUUIDs.name(for: c.uuid) { Text(n).font(.callout).foregroundStyle(.secondary) }
                }
                Text(props).font(.caption).foregroundStyle(.secondary)
                if let value {
                    Text(value.hex).font(.caption.monospaced()).textSelection(.enabled)
                    Text(value.ascii).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if c.properties.contains(.read) { Button("Read") { ble.read(c) } }
            if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                Button(c.isNotifying ? "Unsubscribe" : "Subscribe") { ble.toggleNotify(c) }
            }
            if c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) {
                Button("Write…") { showWrite = true }
                    .popover(isPresented: $showWrite) {
                        VStack(alignment: .leading) {
                            Text("Hex bytes to write to \(c.uuid.uuidString)").font(.caption)
                            TextField("e.g. AB 00 04 FF", text: $hex).frame(width: 260)
                                .font(.body.monospaced())
                                .onSubmit { ble.write(hex, to: c); showWrite = false }
                            Button("Send") { ble.write(hex, to: c); showWrite = false }
                        }
                        .padding()
                    }
            }
        }
        .padding(.leading, 12)
        .padding(.vertical, 2)
    }
}

struct LogView: View {
    @EnvironmentObject var ble: BLEManager
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Log").font(.headline)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ble.logText(), forType: .string)
                }
                Button("Save…") { save() }
                Button("Clear") { ble.clearLog() }
            }
            .padding(6)
            ScrollViewReader { proxy in
                List(ble.log) { e in
                    Text("\(e.date.formatted(date: .omitted, time: .standard))  \(e.text)")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .id(e.id)
                }
                .onChange(of: ble.log.count) {
                    if let last = ble.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "pebble-ble-log.txt"
        if panel.runModal() == .OK, let url = panel.url {
            try? ble.logText().write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
