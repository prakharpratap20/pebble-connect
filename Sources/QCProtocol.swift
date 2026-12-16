import Foundation
import CoreBluetooth

/// "QC Wireless" watch/ring protocol (as used by QWatch Pro / QRing / Colmi devices).
/// Every command and response is a 16-byte packet: [cmd, 14 payload bytes, checksum],
/// where checksum = sum(bytes 0..14) & 0xFF.
enum QC {
    static let service = CBUUID(string: "6E40FFF0-B5A3-F393-E0A9-E50E24DCCA9E")
    static let serviceV2 = CBUUID(string: "DE5BF728-D711-4E47-AF26-65E3012A5DC7")
    static let wechatService = CBUUID(string: "FEE7")
    static let wechatPedometer = CBUUID(string: "FEA1")

    enum Cmd {
        static let setTime: UInt8 = 0x01
        static let battery: UInt8 = 0x03
        static let steps: UInt8 = 0x43
        static let hrLog: UInt8 = 0x15
        static let hrLogSettings: UInt8 = 0x16
        static let findDevice: UInt8 = 0x50
        static let realTimeStart: UInt8 = 0x69
        static let realTimeStop: UInt8 = 0x6A
        /// Unsolicited status push from the watch; byte 1 is the subtype.
        static let notification: UInt8 = 0x73
    }

    enum Notify {
        static let newHeartRate: UInt8 = 0x01
        static let newSpO2: UInt8 = 0x03
        static let newSteps: UInt8 = 0x04
        static let battery: UInt8 = 0x0C      // [2]=level, [3]=charging
        static let liveActivity: UInt8 = 0x12 // [2..4] steps, [5..7] calories (cal), [8..10] metres (big-endian)
    }

    enum Reading: UInt8 {
        case heartRate = 1
        case spo2 = 3
    }

    enum Action: UInt8 {
        case start = 1, pause = 2, `continue` = 3, stop = 4
    }

    static func packet(_ cmd: UInt8, _ payload: [UInt8] = []) -> Data {
        var b = [UInt8](repeating: 0, count: 16)
        b[0] = cmd
        for (i, v) in payload.prefix(14).enumerated() { b[i + 1] = v }
        b[15] = UInt8(b[0..<15].reduce(0) { $0 + Int($1) } & 0xFF)
        return Data(b)
    }

    static func bcd(_ v: Int) -> UInt8 { UInt8(((v / 10) << 4) | (v % 10)) }
    static func fromBCD(_ b: UInt8) -> Int { Int(b >> 4) * 10 + Int(b & 0x0F) }

    static func setTime(_ date: Date = Date()) -> Data {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return packet(Cmd.setTime, [
            bcd(c.year! % 100), bcd(c.month!), bcd(c.day!),
            bcd(c.hour!), bcd(c.minute!), bcd(c.second!), 1, // 1 = English
        ])
    }

    static let batteryRequest = packet(Cmd.battery)
    static let findDeviceRequest = packet(Cmd.findDevice, [0x55, 0xAA])

    static func realTime(_ r: Reading, _ a: Action) -> Data { packet(Cmd.realTimeStart, [r.rawValue, a.rawValue]) }
    static func realTimeStop(_ r: Reading) -> Data { packet(Cmd.realTimeStop, [r.rawValue, 0, 0]) }

    /// dayOffset 0 = today, 1 = yesterday, …
    static func stepsRequest(dayOffset: UInt8 = 0) -> Data {
        packet(Cmd.steps, [dayOffset, 0x0F, 0x00, 0x5F, 0x01])
    }

    // The band keeps local wall-clock time; timestamps it uses are "local time read as if it were UTC".
    private static var utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private static let fields: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
    static func wallClockSeconds(_ date: Date) -> Int {
        Int(utc.date(from: Calendar.current.dateComponents(fields, from: date))!.timeIntervalSince1970)
    }
    static func dateFromWallClock(_ seconds: Int) -> Date {
        Calendar.current.date(from: utc.dateComponents(fields, from: Date(timeIntervalSince1970: TimeInterval(seconds))))!
    }

    /// Heart-rate log for the local day containing `day`.
    static func hrLogRequest(day: Date) -> Data {
        let s = UInt32(wallClockSeconds(Calendar.current.startOfDay(for: day)))
        return packet(Cmd.hrLog, [UInt8(s & 0xFF), UInt8(s >> 8 & 0xFF), UInt8(s >> 16 & 0xFF), UInt8(s >> 24 & 0xFF)])
    }

    // "Big data" requests on the V2 service
    static let spo2HistoryRequest = Data([0xBC, 0x2A, 0x01, 0x00, 0xFF, 0x00, 0xFF])
    static let sleepHistoryRequest = Data([0xBC, 0x27, 0x01, 0x00, 0xFF, 0x00, 0xFF])

    static func checksumOK(_ d: Data) -> Bool {
        guard d.count == 16 else { return false }
        return UInt8(d.prefix(15).reduce(0) { $0 + Int($1) } & 0xFF) == d[d.startIndex + 15]
    }

    /// WeChat pedometer (FEA1): [flags, steps(3 LE), distance(3 LE)?, calories(3 LE)?]
    static func parseWeChatPedometer(_ d: Data) -> (steps: Int?, distance: Int?, calories: Int?) {
        let b = [UInt8](d)
        guard let flags = b.first else { return (nil, nil, nil) }
        var i = 1
        func next3() -> Int? {
            guard i + 3 <= b.count else { return nil }
            defer { i += 3 }
            return Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16
        }
        let steps = flags & 0x01 != 0 ? next3() : nil
        let dist = flags & 0x02 != 0 ? next3() : nil
        let cal = flags & 0x04 != 0 ? next3() : nil
        return (steps, dist, cal)
    }
}
