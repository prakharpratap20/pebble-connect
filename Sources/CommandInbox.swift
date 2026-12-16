import Foundation

/// Lets scripts (or Claude) drive the app: append lines to
/// ~/PebbleConnect/control/commands.txt and they are executed, then the file is removed.
/// Results appear in ~/PebbleConnect/logs/latest.log.
///
/// Commands:
///   connect                 (re)connect to PBL Qore_EB01 and wait until it is ready
///   scan
///   reminder on|off|test     move reminders
///   sync                    download stored history now
///   battery | steps | time | find | subscribe-all
///   hr start|stop           live heart rate
///   spo2 start|stop         live SpO2
///   qc <cmd> [payload…]     send a raw QC packet; checksum added (e.g. `qc 43 00 0F 00 5F 01`)
///   v2 <bytes…>             write raw bytes to the V2 (big data) channel
///   wait <seconds>          pause before running the following lines
extension BLEManager {
    func startCommandInbox() {
        commandTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.pollCommands()
        }
    }

    private func pollCommands() {
        let url = Self.commandFile
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: url)
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        runCommands(lines)
    }

    private func waitUntilReady(_ remaining: [String], deadline: Date) {
        if qcReady {
            runCommands(remaining)
        } else if Date() > deadline {
            addLog("[cmd] gave up waiting for the watch; dropped \(remaining.count) command(s)")
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.waitUntilReady(remaining, deadline: deadline)
            }
        }
    }

    private func runCommands(_ lines: [String]) {
        var rest = lines[...]
        while let line = rest.popFirst() {
            let parts = line.split(separator: " ").map(String.init)
            let cmd = parts[0].lowercased()
            let arg = parts.count > 1 ? parts[1].lowercased() : ""
            if cmd == "wait", let secs = Double(arg) {
                addLog("[cmd] wait \(arg)s")
                let remaining = Array(rest)
                DispatchQueue.main.asyncAfter(deadline: .now() + secs) { [weak self] in
                    self?.runCommands(remaining)
                }
                return
            }
            addLog("[cmd] \(line)")
            switch cmd {
            case "connect":
                ensureConnected()
                // Hold the remaining lines until the watch is ready (up to 90 s).
                waitUntilReady(Array(rest), deadline: Date().addingTimeInterval(90))
                return
            case "scan": startScan()
            case "reminder":
                switch arg {
                case "test": notify(title: "Time to move", body: "Test reminder from Pebble Connect.")
                case "off": remindersEnabled = false
                default: remindersEnabled = true
                }
            case "sync": startHistorySync()
            case "battery": requestBattery()
            case "steps": requestSteps()
            case "time": syncTime()
            case "find": findWatch()
            case "subscribe-all": subscribeAll()
            case "hr": arg == "stop" ? stopMeasuring(.heartRate) : startMeasuring(.heartRate)
            case "spo2": arg == "stop" ? stopMeasuring(.spo2) : startMeasuring(.spo2)
            case "v2":
                let bytes = parts.dropFirst().compactMap { UInt8($0, radix: 16) }
                guard !bytes.isEmpty, bytes.count == parts.count - 1 else { addLog("[cmd] bad v2 bytes"); continue }
                sendV2(Data(bytes), "Raw")
            case "qc":
                let bytes = parts.dropFirst().compactMap { UInt8($0, radix: 16) }
                guard let first = bytes.first, bytes.count == parts.count - 1 else {
                    addLog("[cmd] bad qc bytes"); continue
                }
                sendQC(QC.packet(first, Array(bytes.dropFirst())), "Raw 0x\(String(format: "%02X", first))")
            default:
                addLog("[cmd] unknown command: \(cmd)")
            }
        }
    }
}
