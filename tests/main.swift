import Foundation
import SQLite3
assert(WeekReader.read(path:"/nonexistent/unknown.sqlite").isEmpty)
let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
defer { try? FileManager.default.removeItem(at: file) }
var db: OpaquePointer?
precondition(sqlite3_open(file.path, &db) == SQLITE_OK)
let sql = """
CREATE TABLE PLBatteryAgent_Aggregate_UILevel(timestamp REAL,Level INTEGER);
CREATE TABLE PLDisplayAgent_Aggregate_ScreenOn(timestamp REAL,ScreenOn INTEGER);
INSERT INTO PLBatteryAgent_Aggregate_UILevel VALUES (86399,50),(86400,75),(90000,38),(172800,0),(180001,50);
INSERT INTO PLDisplayAgent_Aggregate_ScreenOn VALUES (86400,3600),(90000,123),(172800,42);
"""
precondition(sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK)
sqlite3_close(db)
var cal = Calendar(identifier: .gregorian)
cal.timeZone = TimeZone(secondsFromGMT: 0)!
let rows = WeekReader.read(now: Date(timeIntervalSince1970: 180000), calendar: cal, path: file.path)
precondition(rows.count == 7 && rows[5].energyText == "113 %" && rows[5].screenText == "1 ч 2 мин")
precondition(rows[4].screen == nil && rows[4].drain == 50 && rows[6].drain == 0 && rows[6].screenText == "< 1 мин")
print("OK")

precondition(rows[5].hours.count == 24 && rows[5].hours[0].drain == 75)
precondition(rows[5].hours[1].screen == 123 && rows[5].hours[2].screen == nil)
precondition(rows[6].hours[2].drain == nil && rows[5].hours[0].quarters[0].level == nil)
precondition(sqlite3_open(file.path, &db) == SQLITE_OK)
let battery = """
CREATE TABLE PLBatteryAgent_EventBackward_BatteryUI(timestamp REAL,Level REAL,IsCharging INTEGER);
INSERT INTO PLBatteryAgent_EventBackward_BatteryUI VALUES
 (86390,40,0),(86850,60,1),(87300,70,0),(179900,80,0),(180030,90,1);
"""
precondition(sqlite3_exec(db,battery,nil,nil,nil) == SQLITE_OK)
sqlite3_close(db)
let detail = WeekReader.read(now: Date(timeIntervalSince1970: 180000), calendar: cal, path: file.path)
let first = detail[5].hours[0].quarters
precondition(first[0].level == 50 && first[0].charging)
precondition(first[1].level == 70 && !first[1].charging && first[3].level == nil)
precondition(detail[6].hours[1].quarters[3].level == 80 && detail[6].hours[2].quarters[0].level == nil)
cal.timeZone = TimeZone(identifier: "Europe/Berlin")!
for (month, day, n) in [(3,29,23), (10,25,25)] {
    let t = cal.date(from: DateComponents(year: 2026, month: month, day: day))!
    let slots = UsageHour.slots(for: t, calendar: cal)
    precondition(slots.count == n && slots.first?.label == "00" && slots.last?.label == "23")
}
for day in detail {
    let levels = day.hours.flatMap(\.quarters).compactMap(\.level)
    precondition(levels.allSatisfy { (0...100).contains($0) })
}
print("Hour tests passed")
