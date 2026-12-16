import Foundation

enum SyncKind: String { case steps, heartRate = "heart rate", spo2 = "SpO2", sleep }

struct SyncJob {
    let kind: SyncKind
    var day = 0 // days ago, for per-day requests
}

struct HRLogState {
    var size = 0
    var rangeMinutes = 5
    var base = 0      // wall-clock seconds of the first slot
    var readings = 0
}

/// Downloads the band's stored history (steps, heart-rate log, SpO2, sleep) one request at a time
/// and saves it in HistoryStore. Runs after every connect and every 10 minutes.
extension BLEManager {
    static let historyDays = 7

    func startHistorySync() {
        guard qcReady, !syncing else { return }
        syncing = true
        let days = 0..<Self.historyDays
        syncQueue = days.map { SyncJob(kind: .steps, day: $0) }
            + days.map { SyncJob(kind: .heartRate, day: $0) }
            + [SyncJob(kind: .spo2), SyncJob(kind: .sleep)]
        addLog("History sync started")
        runNextJob()
    }

    func runNextJob() {
        jobTimeout?.cancel()
        guard qcReady else {
            syncing = false
            return
        }
        guard !syncQueue.isEmpty else {
            currentJob = nil
            syncing = false
            lastSync = Date()
            store.setMeta("lastSync", String(Date().timeIntervalSince1970))
            historyVersion += 1
            addLog("History sync finished")
            return
        }
        let job = syncQueue.removeFirst()
        currentJob = job
        switch job.kind {
        case .steps:
            requestSteps(dayOffset: job.day)
        case .heartRate:
            hrLog = HRLogState()
            let day = Calendar.current.date(byAdding: .day, value: -job.day, to: Date())!
            sendQC(QC.hrLogRequest(day: day), "HR log")
        case .spo2:
            v2Buffer = []
            sendV2(QC.spo2HistoryRequest, "SpO2 history")
        case .sleep:
            v2Buffer = []
            sendV2(QC.sleepHistoryRequest, "Sleep history")
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.currentJob?.kind == job.kind else { return }
            self.addLog("  \(job.kind.rawValue) history (day -\(job.day)) timed out — skipping")
            self.runNextJob()
        }
        jobTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    func finishJob(_ kind: SyncKind) {
        guard currentJob?.kind == kind else { return }
        currentJob = nil
        jobTimeout?.cancel()
        DispatchQueue.main.async { [weak self] in self?.runNextJob() }
    }

    // MARK: Steps (0x43) — one packet per 15-minute slot

    func handleStepsPacket(_ b: [UInt8]) {
        let isToday = stepsDayOffset == 0
        if b[1] == 0xFF { // no data for that day
            if isToday {
                steps = 0
                stepsUpdated = Date()
            }
            finishJob(.steps)
            return
        }
        if b[1] == 0xF0 { newCalorieProtocol = b[3] == 1; return } // header
        let current = Int(b[5]), total = Int(b[6])
        var cal = Int(b[7]) | Int(b[8]) << 8
        if newCalorieProtocol { cal *= 10 }
        let slotSteps = Int(b[9]) | Int(b[10]) << 8
        let slotDistance = Int(b[11]) | Int(b[12]) << 8
        let slot = Int(b[4])
        let comps = DateComponents(year: 2000 + QC.fromBCD(b[1]), month: QC.fromBCD(b[2]), day: QC.fromBCD(b[3]),
                                   hour: slot / 4, minute: (slot % 4) * 15)
        if let date = Calendar.current.date(from: comps) {
            store.addSteps(date, steps: slotSteps, calories: cal, distance: slotDistance)
        }
        stepAccum.steps += slotSteps
        stepAccum.calories += cal
        stepAccum.distance += slotDistance
        guard current >= total - 1 else { return }
        if isToday {
            if steps != stepAccum.steps {
                addLog("  steps today: \(stepAccum.steps), distance \(stepAccum.distance) m")
            }
            if let old = steps, stepAccum.steps > old { lastStepAt = Date() }
            steps = stepAccum.steps
            calories = stepAccum.calories / 1000
            distanceMeters = stepAccum.distance
            stepsUpdated = Date()
            historyVersion += 1
        }
        finishJob(.steps)
    }

    // MARK: Heart-rate log (0x15)
    // [0x15, 0, size, rangeMinutes] header; packet 1 = [0x15, 1, ts(4 LE), 9 values];
    // packets 2… = [0x15, n, 13 values]; 0xFF = no data.

    func handleHRLogPacket(_ b: [UInt8]) {
        switch b[1] {
        case 0xFF:
            finishJob(.heartRate)
        case 0:
            hrLog.size = Int(b[2])
            hrLog.rangeMinutes = max(1, Int(b[3]))
        default:
            let n = Int(b[1])
            let values: ArraySlice<UInt8>
            let firstIndex: Int
            if n == 1 {
                hrLog.base = Int(b[2]) | Int(b[3]) << 8 | Int(b[4]) << 16 | Int(b[5]) << 24
                values = b[6...14]
                firstIndex = 0
            } else {
                values = b[2...14]
                firstIndex = 9 + (n - 2) * 13
            }
            for (i, v) in values.enumerated() where v > 0 {
                let wall = hrLog.base + (firstIndex + i) * hrLog.rangeMinutes * 60
                store.addHeartRate(QC.dateFromWallClock(wall), Int(v), source: "log")
                hrLog.readings += 1
            }
            if n >= hrLog.size - 1 {
                if hrLog.readings > 0, let day = currentJob?.day {
                    addLog("  heart rate log (day -\(day)): \(hrLog.readings) readings")
                }
                finishJob(.heartRate)
            }
        }
    }

    // MARK: V2 "big data" (SpO2 0x2A, sleep 0x27)
    // [0xBC, type, length(2 LE), 2 bytes, payload…]; may span several notifications.

    func handleV2(_ d: Data) {
        let bytes = [UInt8](d)
        if bytes.first == 0xBC, bytes.count >= 4, v2Buffer.isEmpty || v2Buffer.count >= v2Expected {
            v2Buffer = bytes
            v2Expected = (Int(bytes[2]) | Int(bytes[3]) << 8) + 6
        } else {
            v2Buffer += bytes
        }
        guard !v2Buffer.isEmpty, v2Buffer.count >= v2Expected else { return }
        let buf = v2Buffer
        v2Buffer = []
        switch buf[1] {
        case 0x2A: parseSpO2(buf)
        case 0x27: parseSleep(buf)
        default: addLog("  unknown big-data type 0x\(String(format: "%02X", buf[1]))")
        }
    }

    private func dayStart(daysAgo: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: -daysAgo, to: Calendar.current.startOfDay(for: Date()))!
    }

    /// Payload: repeated [daysAgo, 24 × (min, max)].
    private func parseSpO2(_ buf: [UInt8]) {
        var i = 6, count = 0
        while i + 49 <= buf.count {
            let day = dayStart(daysAgo: Int(buf[i]))
            i += 1
            for hour in 0..<24 {
                let lo = Int(buf[i]), hi = Int(buf[i + 1])
                i += 2
                if lo > 0, hi > 0, let t = Calendar.current.date(byAdding: .hour, value: hour, to: day) {
                    store.addSpO2(t, (lo + hi) / 2)
                    count += 1
                }
            }
        }
        addLog("  SpO2 history: \(count) hourly readings")
        historyVersion += 1
        finishJob(.spo2)
    }

    /// Payload: [days, then per day: daysAgo, dayBytes, start(2 LE, min), end(2 LE, min), (stage, minutes)…].
    /// Stages (as reported by other QC devices): 2 light, 3 deep, 4 REM, 5 awake.
    private func parseSleep(_ buf: [UInt8]) {
        addLog("  sleep raw: \(Data(buf).hex)") // format not yet confirmed on this band — keep for checking
        guard buf.count > 6 else { finishJob(.sleep); return }
        let days = Int(buf[6])
        var i = 7, stages = 0
        for _ in 0..<days {
            guard i + 6 <= buf.count else { break }
            let daysAgo = Int(buf[i]), dayBytes = Int(buf[i + 1])
            i += 2
            let end = min(i + dayBytes, buf.count)
            let startMin = Int(buf[i]) | Int(buf[i + 1]) << 8
            let endMin = Int(buf[i + 2]) | Int(buf[i + 3]) << 8
            i += 4
            var t = dayStart(daysAgo: daysAgo).addingTimeInterval(Double(startMin) * 60)
            if startMin > endMin { t = t.addingTimeInterval(-86400) } // started the evening before
            while i + 1 < end {
                let stage = Int(buf[i]), minutes = Int(buf[i + 1])
                i += 2
                store.addSleep(t, stage: stage, minutes: minutes)
                t = t.addingTimeInterval(Double(minutes) * 60)
                stages += 1
            }
            i = end
        }
        addLog("  sleep history: \(days) night(s), \(stages) stages")
        historyVersion += 1
        finishJob(.sleep)
    }
}
