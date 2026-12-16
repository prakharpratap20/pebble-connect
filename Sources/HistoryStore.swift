import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Local SQLite store for everything downloaded from (or streamed by) the band.
/// Timestamps are real Unix epoch seconds.
final class HistoryStore {
    static let shared = HistoryStore()
    static let url = BLEManager.baseDir.appendingPathComponent("data/history.sqlite")

    struct HRPoint: Identifiable { let date: Date; let bpm: Int; let source: String; var id: String { "\(date.timeIntervalSince1970)\(source)" } }
    struct Sample: Identifiable { let date: Date; let value: Int; var id: Date { date } }
    struct SleepStage: Identifiable { let start: Date; let stage: Int; let minutes: Int; var id: Date { start }
        var end: Date { start.addingTimeInterval(Double(minutes) * 60) } }

    private var db: OpaquePointer?

    private init() {
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        sqlite3_open(Self.url.path, &db)
        sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS heart_rate(ts INTEGER NOT NULL, bpm INTEGER NOT NULL, source TEXT NOT NULL,
                                                  PRIMARY KEY(ts, source));
            CREATE TABLE IF NOT EXISTS steps(ts INTEGER PRIMARY KEY, steps INTEGER, calories INTEGER, distance INTEGER);
            CREATE TABLE IF NOT EXISTS spo2(ts INTEGER PRIMARY KEY, value INTEGER);
            CREATE TABLE IF NOT EXISTS sleep(ts INTEGER PRIMARY KEY, stage INTEGER, minutes INTEGER);
            CREATE TABLE IF NOT EXISTS battery(ts INTEGER PRIMARY KEY, level INTEGER, charging INTEGER);
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
            """, nil, nil, nil)
    }

    // MARK: Writes

    func addHeartRate(_ date: Date, _ bpm: Int, source: String) {
        run("INSERT OR REPLACE INTO heart_rate VALUES(?,?,?)", [ts(date), bpm, source])
    }
    func addSteps(_ date: Date, steps: Int, calories: Int, distance: Int) {
        run("INSERT OR REPLACE INTO steps VALUES(?,?,?,?)", [ts(date), steps, calories, distance])
    }
    func addSpO2(_ date: Date, _ value: Int) {
        run("INSERT OR REPLACE INTO spo2 VALUES(?,?)", [ts(date), value])
    }
    func addSleep(_ date: Date, stage: Int, minutes: Int) {
        run("INSERT OR REPLACE INTO sleep VALUES(?,?,?)", [ts(date), stage, minutes])
    }
    func addBattery(_ date: Date, level: Int, charging: Bool) {
        run("INSERT OR REPLACE INTO battery VALUES(?,?,?)", [ts(date), level, charging ? 1 : 0])
    }
    func batteryReadings(since: Date) -> [BatteryEstimator.Reading] {
        var out: [BatteryEstimator.Reading] = []
        query("SELECT ts,level,charging FROM battery WHERE ts>=? ORDER BY ts", [ts(since)]) {
            out.append(.init(date: date($0, 0), level: Int(sqlite3_column_int64($0, 1)),
                             charging: sqlite3_column_int64($0, 2) != 0))
        }
        return out
    }
    func setMeta(_ key: String, _ value: String) {
        run("INSERT OR REPLACE INTO meta VALUES(?,?)", [key, value])
    }

    // MARK: Reads

    func meta(_ key: String) -> String? {
        var out: String?
        query("SELECT value FROM meta WHERE key=?", [key]) { out = String(cString: sqlite3_column_text($0, 0)) }
        return out
    }
    func heartRate(in r: DateInterval) -> [HRPoint] {
        var out: [HRPoint] = []
        query("SELECT ts,bpm,source FROM heart_rate WHERE ts>=? AND ts<? ORDER BY ts", [ts(r.start), ts(r.end)]) {
            out.append(HRPoint(date: date($0, 0), bpm: Int(sqlite3_column_int64($0, 1)),
                               source: String(cString: sqlite3_column_text($0, 2))))
        }
        return out
    }
    /// 15-minute step slots: (slot start, steps, calories×1000 kcal, metres)
    func steps(in r: DateInterval) -> [(date: Date, steps: Int, calories: Int, distance: Int)] {
        var out: [(Date, Int, Int, Int)] = []
        query("SELECT ts,steps,calories,distance FROM steps WHERE ts>=? AND ts<? ORDER BY ts", [ts(r.start), ts(r.end)]) {
            out.append((date($0, 0), Int(sqlite3_column_int64($0, 1)), Int(sqlite3_column_int64($0, 2)),
                        Int(sqlite3_column_int64($0, 3))))
        }
        return out.map { (date: $0.0, steps: $0.1, calories: $0.2, distance: $0.3) }
    }
    func spo2(in r: DateInterval) -> [Sample] {
        var out: [Sample] = []
        query("SELECT ts,value FROM spo2 WHERE ts>=? AND ts<? ORDER BY ts", [ts(r.start), ts(r.end)]) {
            out.append(Sample(date: date($0, 0), value: Int(sqlite3_column_int64($0, 1))))
        }
        return out
    }
    func latestSpO2() -> Sample? {
        var out: Sample?
        query("SELECT ts,value FROM spo2 ORDER BY ts DESC LIMIT 1", []) {
            out = Sample(date: date($0, 0), value: Int(sqlite3_column_int64($0, 1)))
        }
        return out
    }
    func sleep(in r: DateInterval) -> [SleepStage] {
        var out: [SleepStage] = []
        query("SELECT ts,stage,minutes FROM sleep WHERE ts>=? AND ts<? ORDER BY ts", [ts(r.start), ts(r.end)]) {
            out.append(SleepStage(start: date($0, 0), stage: Int(sqlite3_column_int64($0, 1)),
                                  minutes: Int(sqlite3_column_int64($0, 2))))
        }
        return out
    }

    // MARK: SQLite helpers

    private func ts(_ d: Date) -> Int { Int(d.timeIntervalSince1970) }
    private func date(_ st: OpaquePointer?, _ col: Int32) -> Date {
        Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(st, col)))
    }
    private func bind(_ st: OpaquePointer?, _ args: [Any]) {
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            if let v = a as? Int { sqlite3_bind_int64(st, idx, Int64(v)) }
            else if let v = a as? String { sqlite3_bind_text(st, idx, v, -1, SQLITE_TRANSIENT) }
        }
    }
    private func run(_ sql: String, _ args: [Any]) {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        bind(st, args)
        sqlite3_step(st)
        sqlite3_finalize(st)
    }
    private func query(_ sql: String, _ args: [Any], _ row: (OpaquePointer?) -> Void) {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        bind(st, args)
        while sqlite3_step(st) == SQLITE_ROW { row(st) }
        sqlite3_finalize(st)
    }
}
