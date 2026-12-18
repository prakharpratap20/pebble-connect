import Foundation
import CoreBluetooth

struct DiscoveredDevice: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int
    var lastSeen: Date
    var advertisedServices: [CBUUID]
    var manufacturerData: Data?
}

struct LogEntry: Identifiable {
    let id = UUID()
    let date: Date
    let text: String
}

enum KnownUUIDs {
    static let heartRateService = CBUUID(string: "180D")
    static let heartRateMeasurement = CBUUID(string: "2A37")
    static let batteryService = CBUUID(string: "180F")
    static let batteryLevel = CBUUID(string: "2A19")
    static let deviceInfo = CBUUID(string: "180A")

    static let names: [String: String] = [
        "1800": "Generic Access", "1801": "Generic Attribute",
        "180A": "Device Information", "180D": "Heart Rate", "180F": "Battery",
        "1814": "Running Speed & Cadence", "1816": "Cycling Speed & Cadence",
        "181C": "User Data", "1822": "Pulse Oximeter", "FEE7": "Tencent / WeChat (common on Chinese wearables)",
        "2A00": "Device Name", "2A01": "Appearance", "2A04": "Conn. Parameters",
        "2A05": "Service Changed",
        "2A19": "Battery Level", "2A23": "System ID", "2A24": "Model Number",
        "2A25": "Serial Number", "2A26": "Firmware Revision", "2A27": "Hardware Revision",
        "2A28": "Software Revision", "2A29": "Manufacturer Name",
        "2A37": "Heart Rate Measurement", "2A38": "Body Sensor Location",
        "2A39": "Heart Rate Control Point", "2A53": "RSC Measurement",
        "2A5F": "PLX Continuous Measurement",
    ]

    static func name(for uuid: CBUUID) -> String? { names[uuid.uuidString.uppercased()] }
}

extension Data {
    var hex: String { map { String(format: "%02X", $0) }.joined(separator: " ") }
    var ascii: String {
        String(map { (0x20...0x7E).contains($0) ? Character(UnicodeScalar($0)) : "." })
    }
    init?(hexString: String) {
        let clean = hexString.replacingOccurrences(of: "0x", with: "")
            .filter { $0.isHexDigit }
        guard clean.count % 2 == 0, !clean.isEmpty else { return nil }
        var bytes = [UInt8]()
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        self.init(bytes)
    }
}

final class BLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var state: CBManagerState = .unknown
    @Published var isScanning = false
    @Published var devices: [UUID: DiscoveredDevice] = [:]
    @Published var connected: CBPeripheral? { didSet { keepAwake?.bandConnected = connected != nil } }
    /// Holds off idle sleep while connected on mains power, so live heart rate keeps flowing.
    private var keepAwake: KeepAwake?
    @Published var connectionStatus = "Not connected"
    @Published var services: [CBService] = []
    @Published var values: [ObjectIdentifier: Data] = [:]
    @Published var log: [LogEntry] = []
    @Published var heartRate: Int?
    @Published var heartRateHistory: [(Date, Int)] = []
    @Published var battery: Int?
    @Published var refreshTick = 0

    // QC watch protocol state
    @Published var qcReady = false
    @Published var spo2: Int?
    @Published var charging: Bool?
    @Published var steps: Int?
    @Published var calories: Int?
    @Published var distanceMeters: Int?
    @Published var measuring: QC.Reading?
    private var qcWrite: CBCharacteristic?
    private var qcNotify: CBCharacteristic?
    var qcV2Write: CBCharacteristic?
    var qcV2Notify: CBCharacteristic?
    private var measureTimer: Timer?
    var stepAccum = (steps: 0, calories: 0, distance: 0)
    var newCalorieProtocol = false

    // History sync state (see HistorySync.swift)
    let store = HistoryStore.shared
    @Published var lastSync: Date?
    @Published var syncing = false
    @Published var historyVersion = 0 {
        didSet { latestSpO2 = store.latestSpO2() }
    }
    @Published var latestSpO2: HistoryStore.Sample?
    /// Last 48 h of battery readings, used for the fractional estimate.
    @Published var batteryReadings: [BatteryEstimator.Reading] = []

    func recordBattery(_ level: Int, charging isCharging: Bool) {
        battery = level
        charging = isCharging
        let r = BatteryEstimator.Reading(date: Date(), level: level, charging: isCharging)
        store.addBattery(r.date, level: level, charging: isCharging)
        batteryReadings.append(r)
        let cutoff = Date().addingTimeInterval(-48 * 3600)
        batteryReadings.removeAll { $0.date < cutoff }
    }
    var syncQueue: [SyncJob] = []
    var currentJob: SyncJob?
    var jobTimeout: DispatchWorkItem?
    var hrLog = HRLogState()
    var v2Buffer: [UInt8] = []
    var v2Expected = 0
    var stepsDayOffset = 0
    private var liveMinute: (start: Date, sum: Int, count: Int)?
    @Published var heartRateIsEstimate = false
    private var rrBuffer: [Int] = []
    private var lastRR: Int?

    // File log + command inbox (so tools outside the app can read/drive it)
    static let baseDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("PebbleConnect")
    static let logDir = baseDir.appendingPathComponent("logs")
    static let commandFile = baseDir.appendingPathComponent("control/commands.txt")
    private var logHandle: FileHandle?
    var commandTimer: Timer?
    /// How often the band records heart rate on its own (minutes), for history while disconnected.
    static let hrLogInterval = 5

    /// The only device this app will ever connect to.
    static let targetName = "PBL Qore_EB01"
    private var targetID: UUID? {
        get { UserDefaults.standard.string(forKey: "targetPeripheralID").flatMap(UUID.init) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "targetPeripheralID") }
    }
    private var retryWork: DispatchWorkItem?

    // Live mode: everything streams/polls automatically while connected.
    @Published var stepsUpdated: Date?
    /// When the step count last went up (the band pushes a count on every step).
    @Published var lastStepAt: Date?

    // Move reminders (see MoveReminder.swift)
    @Published var remindersEnabled = !UserDefaults.standard.bool(forKey: "remindersOff") {
        didSet { UserDefaults.standard.set(!remindersEnabled, forKey: "remindersOff") }
    }
    var reminderTimer: Timer?
    var lastReminderAt: Date?
    var readySince: Date?
    @Published var lastHeartbeat: Date?
    private var liveTimers: [Timer] = []
    private var lastHRLog = Date.distantPast
    private var lastActivityLog = Date.distantPast

    private var central: CBCentralManager!

    override init() {
        super.init()
        keepAwake = KeepAwake(log: { [weak self] in self?.addLog($0) })
        openLogFile()
        latestSpO2 = store.latestSpO2()
        batteryReadings = store.batteryReadings(since: Date().addingTimeInterval(-48 * 3600))
        lastSync = store.meta("lastSync").flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
        central = CBCentralManager(delegate: self, queue: .main)
        startCommandInbox()
        LoginItem.ensureRegistered { [weak self] in self?.addLog($0) }
        setupMoveReminders()
    }

    private func openLogFile() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.logDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.commandFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let file = Self.logDir.appendingPathComponent("session-\(f.string(from: Date())).log")
        fm.createFile(atPath: file.path, contents: nil)
        logHandle = try? FileHandle(forWritingTo: file)
        let latest = Self.logDir.appendingPathComponent("latest.log")
        try? fm.removeItem(at: latest)
        try? fm.createSymbolicLink(at: latest, withDestinationURL: file)
    }

    // MARK: Actions

    func startScan() {
        guard state == .poweredOn else { return }
        devices.removeAll()
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        isScanning = true
        addLog("Scanning…")
        // Also surface devices already connected to this Mac.
        let already = central.retrieveConnectedPeripherals(withServices: [
            KnownUUIDs.heartRateService, KnownUUIDs.batteryService, KnownUUIDs.deviceInfo,
        ])
        for p in already {
            devices[p.identifier] = DiscoveredDevice(
                id: p.identifier, peripheral: p, name: (p.name ?? "Unknown") + " (system-connected)",
                rssi: 0, lastSeen: Date(), advertisedServices: [], manufacturerData: nil)
        }
    }

    func stopScan() {
        central.stopScan()
        isScanning = false
        addLog("Scan stopped")
    }

    /// Make sure a connection to the watch exists or is pending. Safe to call any time.
    func ensureConnected() {
        guard state == .poweredOn, connected == nil else { return }
        if let id = targetID, let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            // A pending connect never times out: CoreBluetooth completes it whenever the watch is in range.
            connectPeripheral(p, label: Self.targetName)
        }
        // Also scan, in case the watch's identifier is not known yet (or changed).
        if !isScanning { startScan() }
    }

    func connect(_ device: DiscoveredDevice) {
        guard device.name == Self.targetName else {
            addLog("Ignoring \(device.name) — this app only connects to \(Self.targetName)")
            return
        }
        if connected?.identifier == device.id { return } // already connected or connecting
        if let c = connected { central.cancelPeripheralConnection(c) }
        connectPeripheral(device.peripheral, label: device.name)
    }

    private func connectPeripheral(_ p: CBPeripheral, label: String) {
        resetConnectionState()
        connectionStatus = "Connecting to \(label)…"
        addLog(connectionStatus)
        p.delegate = self
        connected = p
        central.connect(p, options: nil)
    }

    func read(_ c: CBCharacteristic) {
        connected?.readValue(for: c)
    }

    func toggleNotify(_ c: CBCharacteristic) {
        connected?.setNotifyValue(!c.isNotifying, for: c)
    }

    func subscribeAll() {
        for s in services {
            for c in s.characteristics ?? []
            where (c.properties.contains(.notify) || c.properties.contains(.indicate)) && !c.isNotifying {
                connected?.setNotifyValue(true, for: c)
            }
        }
    }

    func write(_ hex: String, to c: CBCharacteristic) {
        guard let data = Data(hexString: hex) else {
            addLog("Invalid hex: \(hex)")
            return
        }
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        connected?.writeValue(data, for: c, type: type)
        addLog("→ WRITE \(c.uuid.uuidString): \(data.hex)")
    }

    func clearLog() { log.removeAll() }

    func logText() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return log.map { "\(f.string(from: $0.date))  \($0.text)" }.joined(separator: "\n")
    }

    // MARK: QC watch commands

    func sendQC(_ data: Data, _ label: String) {
        guard let p = connected, let c = qcWrite else {
            addLog("Watch command channel not ready")
            return
        }
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        p.writeValue(data, for: c, type: type)
        if !["Continue", "Steps today", "Battery", "HR log"].contains(label) { addLog("→ \(label): \(data.hex)") }
    }

    func sendV2(_ data: Data, _ label: String) {
        guard let p = connected, let c = qcV2Write else { addLog("V2 channel not ready"); return }
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        p.writeValue(data, for: c, type: type)
        addLog("→ \(label) (V2): \(data.hex)")
    }

    func syncTime() { sendQC(QC.setTime(), "Set time") }
    func requestBattery() { sendQC(QC.batteryRequest, "Battery") }
    func findWatch() { sendQC(QC.findDeviceRequest, "Find watch") }

    func requestSteps(dayOffset: Int = 0) {
        stepAccum = (0, 0, 0)
        stepsDayOffset = dayOffset
        sendQC(QC.stepsRequest(dayOffset: UInt8(dayOffset)), "Steps today")
    }

    /// Called once the watch is ready: start continuous heart rate and periodic refreshes.
    private func startLiveSession() {
        stopLiveTimers()
        syncTime()
        sendQC(QC.packet(QC.Cmd.hrLogSettings, [0x01]), "Read HR logging")
        requestBattery()
        requestSteps()
        startMeasuring(.heartRate)
        let every = { (secs: TimeInterval, body: @escaping (BLEManager) -> Void) in
            let t = Timer.scheduledTimer(withTimeInterval: secs, repeats: true) { [weak self] _ in
                if let self, self.qcReady { body(self) }
            }
            self.liveTimers.append(t)
        }
        every(30) { m in if !m.syncing { m.requestSteps() } }
        every(600) { $0.startHistorySync() } // every 10 min: new hourly SpO2 shows up quickly
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.startHistorySync() }
        every(300) { $0.requestBattery() }
        every(5) { m in
            // Watchdog: restart the heart rate stream if the watch stopped sending.
            let last = m.lastHeartbeat ?? .distantPast
            if Date().timeIntervalSince(last) > 20, m.measuring == .heartRate,
               Date().timeIntervalSince(m.hrStartedAt) > 20 {
                m.addLog("Heart rate stream went quiet — restarting it")
                m.startMeasuring(.heartRate)
            }
        }
    }

    private func stopLiveTimers() {
        liveTimers.forEach { $0.invalidate() }
        liveTimers = []
    }

    private var hrStartedAt = Date.distantPast

    func startMeasuring(_ r: QC.Reading) {
        measureTimer?.invalidate()
        if r == .heartRate { hrStartedAt = Date() }
        measuring = r
        rrBuffer = []
        lastRR = nil
        sendQC(QC.realTime(r, .start), r == .heartRate ? "Start HR" : "Start SpO2")
        // The watch stops a live reading unless it is periodically told to continue.
        measureTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.sendQC(QC.realTime(r, .continue), "Continue")
        }
    }

    func stopMeasuring(_ r: QC.Reading) {
        measureTimer?.invalidate()
        measureTimer = nil
        measuring = nil
        sendQC(QC.realTimeStop(r), r == .heartRate ? "Stop HR" : "Stop SpO2")
    }

    /// Keeps at most one chart point per second (10 minutes of history) and logs every 30 s.
    private func recordHeartRate(_ bpm: Int) {
        heartRate = bpm
        let now = Date()
        let minute = Calendar.current.dateInterval(of: .minute, for: now)!.start
        if let m = liveMinute, m.start != minute {
            store.addHeartRate(m.start, m.sum / m.count, source: "live")
            historyVersion += 1
            liveMinute = nil
        }
        liveMinute = (minute, (liveMinute?.sum ?? 0) + bpm, (liveMinute?.count ?? 0) + 1)
        if let last = heartRateHistory.last, now.timeIntervalSince(last.0) < 1 { return }
        heartRateHistory.append((now, bpm))
        if heartRateHistory.count > 600 { heartRateHistory.removeFirst() }
        if now.timeIntervalSince(lastHRLog) >= 30 {
            lastHRLog = now
            addLog("  heart rate ~\(bpm) bpm\(heartRateIsEstimate ? " (estimate)" : "")")
        }
    }

    private func handleQC(_ d: Data) {
        guard d.count == 16 else { return }
        let b = [UInt8](d)
        if !QC.checksumOK(d) { addLog("  (checksum mismatch)") }
        if b[0] & 0x80 != 0 {
            addLog("  watch reported an error for command 0x\(String(format: "%02X", b[0] & 0x7F))")
            return
        }
        switch b[0] {
        case QC.Cmd.battery:
            recordBattery(Int(b[1]), charging: b[2] != 0)
            addLog("  battery \(b[1])%\(b[2] != 0 ? " (charging)" : "")")
        case QC.Cmd.notification:
            handleNotification(b)
        case QC.Cmd.setTime:
            addLog("  time set")
        case QC.Cmd.realTimeStart:
            let type = QC.Reading(rawValue: b[1])
            if b[2] != 0 { addLog("  measurement error code \(b[2])"); return }
            let v = Int(b[3])
            if type == .heartRate { lastHeartbeat = Date() }
            if type == .heartRate, v == 0 {
                // This firmware leaves byte 3 at 0 and streams what looks like the
                // beat-to-beat (RR) interval in ms as a little-endian UInt16 at bytes 6–7.
                let rr = Int(b[6]) | Int(b[7]) << 8
                guard (250...2000).contains(rr) else { return }
                if rr != lastRR {
                    rrBuffer.append(rr)
                    if rrBuffer.count > 10 { rrBuffer.removeFirst() }
                }
                lastRR = rr
                guard rrBuffer.count >= 5 else { return }
                let median = rrBuffer.sorted()[rrBuffer.count / 2]
                let bpm = Int((60000.0 / Double(median)).rounded())
                heartRateIsEstimate = true
                recordHeartRate(bpm)
                return
            }
            guard v > 0 else { return } // 0 = still warming up
            if type == .heartRate {
                heartRateIsEstimate = false
                recordHeartRate(v)
            } else if type == .spo2 {
                spo2 = v
                addLog("  SpO2 \(v)%")
            }
        case QC.Cmd.steps:
            handleStepsPacket(b)
        case QC.Cmd.hrLog:
            handleHRLogPacket(b)
        case QC.Cmd.hrLogSettings:
            // Read reply: [0x16, 0x01, enabled(1=on), intervalMinutes, …]
            if b[1] == 0x01 {
                let on = b[2] == 1, interval = Int(b[3])
                if on && interval == Self.hrLogInterval {
                    addLog("  band heart rate logging: every \(interval) min")
                } else {
                    addLog("  band heart rate logging was \(on ? "every \(interval) min" : "off") — setting every \(Self.hrLogInterval) min")
                    sendQC(QC.packet(QC.Cmd.hrLogSettings, [0x02, 0x01, UInt8(Self.hrLogInterval)]), "Set HR logging")
                }
            }
        default:
            break
        }
    }

    private func handleNotification(_ b: [UInt8]) {
        func be3(_ i: Int) -> Int { Int(b[i]) << 16 | Int(b[i + 1]) << 8 | Int(b[i + 2]) }
        switch b[1] {
        case QC.Notify.battery:
            recordBattery(Int(b[2]), charging: b[3] != 0)
            addLog("  battery \(b[2])%\(b[3] != 0 ? " (charging)" : " (not charging)")")
        case QC.Notify.liveActivity:
            // Sent by the band on every step: [2..4] steps, [5..7] calories (cal, not kcal), [8..10] metres.
            if let old = steps, be3(2) > old { lastStepAt = Date() }
            steps = be3(2)
            calories = be3(5) / 1000
            distanceMeters = be3(8)
            stepsUpdated = Date()
            if Date().timeIntervalSince(lastActivityLog) >= 30 {
                lastActivityLog = Date()
                addLog("  live activity: \(be3(2)) steps, \(be3(5) / 1000) kcal, \(be3(8)) m")
            }
        case QC.Notify.newSteps:
            addLog("  watch has new step data — fetching")
            requestSteps()
        case QC.Notify.newHeartRate:
            addLog("  watch recorded new heart rate data")
        case QC.Notify.newSpO2:
            addLog("  watch recorded new SpO2 data")
        default:
            addLog("  unknown notification subtype 0x\(String(format: "%02X", b[1]))")
        }
    }

    private func resetConnectionState() {
        stopLiveTimers()
        jobTimeout?.cancel()
        syncQueue = []
        currentJob = nil
        syncing = false
        liveMinute = nil
        lastHeartbeat = nil
        stepsUpdated = nil
        measureTimer?.invalidate()
        measureTimer = nil
        measuring = nil
        qcReady = false
        qcWrite = nil
        qcNotify = nil
        spo2 = nil
        charging = nil
        steps = nil
        calories = nil
        distanceMeters = nil
        services = []
        values = [:]
        heartRate = nil
        heartRateHistory = []
        battery = nil
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    func addLog(_ text: String) {
        let now = Date()
        log.append(LogEntry(date: now, text: text))
        if let h = logHandle, let line = "\(Self.isoFormatter.string(from: now))  \(text)\n".data(using: .utf8) {
            h.write(line)
        }
        if log.count > 5000 { log.removeFirst(log.count - 5000) }
    }

    // MARK: Central delegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        state = central.state
        addLog("Bluetooth state: \(stateText)")
        if central.state == .poweredOn {
            ensureConnected()
        } else {
            // Bluetooth went off/reset: drop our state; we reconnect when it is back on.
            connected = nil
            qcReady = false
            connectionStatus = "Waiting for Bluetooth"
        }
    }

    var stateText: String {
        switch state {
        case .poweredOn: return "On"
        case .poweredOff: return "Off"
        case .unauthorized: return "Not allowed (System Settings → Privacy & Security → Bluetooth)"
        case .unsupported: return "Unsupported"
        case .resetting: return "Resetting"
        default: return "Unknown"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name ?? "Unknown"
        let svcs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        if var existing = devices[peripheral.identifier] {
            existing.rssi = RSSI.intValue
            existing.lastSeen = Date()
            if existing.name == "Unknown" { existing.name = name }
            if !svcs.isEmpty { existing.advertisedServices = svcs }
            if mfg != nil { existing.manufacturerData = mfg }
            devices[peripheral.identifier] = existing
        } else {
            devices[peripheral.identifier] = DiscoveredDevice(
                id: peripheral.identifier, peripheral: peripheral, name: name, rssi: RSSI.intValue,
                lastSeen: Date(), advertisedServices: svcs, manufacturerData: mfg)
        }
        // Connect to the watch as soon as a scan sees it (if we are not already on it).
        if let d = devices[peripheral.identifier], d.name == Self.targetName,
           connected?.identifier != peripheral.identifier {
            if let c = connected { central.cancelPeripheralConnection(c) } // stale pending connect
            addLog("Found \(d.name) by scan — connecting")
            connectPeripheral(peripheral, label: d.name)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        retryWork?.cancel()
        targetID = peripheral.identifier
        if isScanning { stopScan() }
        connectionStatus = "Connected to \(peripheral.name ?? Self.targetName)"
        addLog(connectionStatus + " — discovering services…")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectionStatus = "Failed to connect — retrying"
        addLog("Connect failed: \(error?.localizedDescription ?? "unknown") — retrying in 3 s")
        connected = nil
        scheduleRetry()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // Ignore the disconnect of a device we already switched away from.
        if let c = connected, c.identifier != peripheral.identifier { return }
        connectionStatus = "Disconnected"
        measureTimer?.invalidate()
        measureTimer = nil
        measuring = nil
        qcReady = false
        stopLiveTimers()
        jobTimeout?.cancel()
        syncQueue = []
        currentJob = nil
        syncing = false
        addLog("Disconnected\(error.map { ": \($0.localizedDescription)" } ?? "") — reconnecting")
        connected = nil
        // Re-issue a pending connect right away; it completes as soon as the watch is reachable.
        connectPeripheral(peripheral, label: Self.targetName)
        connectionStatus = "Reconnecting to \(Self.targetName)…"
    }

    private func scheduleRetry() {
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.ensureConnected() }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // MARK: Peripheral delegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { addLog("Service discovery error: \(error.localizedDescription)") }
        services = peripheral.services ?? []
        addLog("Found \(services.count) services")
        for s in services { peripheral.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error { addLog("Characteristic discovery error: \(error.localizedDescription)") }
        let label = KnownUUIDs.name(for: service.uuid).map { " (\($0))" } ?? ""
        addLog("Service \(service.uuid.uuidString)\(label): \(service.characteristics?.count ?? 0) characteristics")
        if service.uuid == QC.serviceV2 {
            for c in service.characteristics ?? [] {
                if c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) { qcV2Write = c }
                if c.properties.contains(.notify) { qcV2Notify = c }
            }
        }
        if service.uuid == QC.service {
            for c in service.characteristics ?? [] {
                if c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) { qcWrite = c }
                if c.properties.contains(.notify) { qcNotify = c }
            }
            if qcWrite != nil, qcNotify != nil {
                qcReady = true
                readySince = Date()
                addLog("Watch protocol detected (QC Wireless) — controls enabled")
            }
        }
        for c in service.characteristics ?? [] {
            if c.properties.contains(.read) { peripheral.readValue(for: c) }
            let autoSubscribe = c === qcNotify || c.uuid == QC.wechatPedometer
                || (service.uuid == QC.serviceV2 && c.properties.contains(.notify))
            if autoSubscribe, c.properties.contains(.notify) || c.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: c)
            }
            if c.uuid == KnownUUIDs.heartRateMeasurement || c.uuid == KnownUUIDs.batteryLevel,
               c.properties.contains(.notify) {
                peripheral.setNotifyValue(true, for: c)
            }
        }
        refreshTick += 1
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let error {
            addLog("Read error \(c.uuid.uuidString): \(error.localizedDescription)")
            return
        }
        guard let data = c.value else { return }
        values[ObjectIdentifier(c)] = data
        let isActivityPush = data.count > 1 && data[0] == QC.Cmd.notification && data[1] == QC.Notify.liveActivity
        let isStreamPacket = c === qcNotify
            && ([QC.Cmd.steps, QC.Cmd.hrLog].contains(data.first ?? 0) || isActivityPush
                || (data.first == QC.Cmd.realTimeStart && data.count > 1 && data[1] == QC.Reading.heartRate.rawValue))
        if !isStreamPacket { addLog("← \(c.uuid.uuidString): \(data.hex)   |\(data.ascii)|") }

        if c.uuid == KnownUUIDs.heartRateMeasurement, let bpm = Self.parseHeartRate(data) {
            heartRate = bpm
            heartRateHistory.append((Date(), bpm))
            if heartRateHistory.count > 600 { heartRateHistory.removeFirst() }
        } else if c.uuid == KnownUUIDs.batteryLevel, let b = data.first {
            battery = Int(b)
        } else if c === qcNotify {
            handleQC(data)
        } else if c === qcV2Notify {
            handleV2(data)
        } else if c.uuid == QC.wechatPedometer {
            let p = QC.parseWeChatPedometer(data)
            if let s = p.steps { steps = s }
            if let d = p.distance { distanceMeters = d }
            if let k = p.calories { calories = k }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        if let error {
            addLog("Notify error \(c.uuid.uuidString): \(error.localizedDescription)")
        } else {
            addLog("\(c.isNotifying ? "Subscribed to" : "Unsubscribed from") \(c.uuid.uuidString)")
            if c === qcNotify, c.isNotifying { startLiveSession() }
        }
        refreshTick += 1
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if let error { addLog("Write error \(c.uuid.uuidString): \(error.localizedDescription)") }
    }

    /// Standard Bluetooth Heart Rate Measurement (0x2A37) parser.
    static func parseHeartRate(_ data: Data) -> Int? {
        guard let flags = data.first else { return nil }
        if flags & 0x01 == 0 {
            return data.count >= 2 ? Int(data[1]) : nil
        } else {
            return data.count >= 3 ? Int(UInt16(data[1]) | UInt16(data[2]) << 8) : nil
        }
    }
}
