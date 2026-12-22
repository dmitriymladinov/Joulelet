import AppKit
import SQLite3
import SwiftUI

// An AppKit hit target receives pressure stages before SwiftUI finishes a click.
struct DayPress: NSViewRepresentable {
    let hint: String
    let action: (Bool) -> Void
    func makeNSView(context: Context) -> Target {
        let view = Target()
        view.pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryDeepClick)
        view.setAccessibilityElement(false)
        return view
    }
    func updateNSView(_ view: Target, context: Context) {
        view.action = action
        view.toolTip = hint
    }

    final class Target: NSView {
        var action: ((Bool) -> Void)?
        private var tracking = false
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            tracking = true
        }
        override func pressureChange(with event: NSEvent) {
            if tracking && event.stage == 2 {
                tracking = false
                action?(true)
            }
        }
        override func mouseUp(with event: NSEvent) {
            guard tracking else { return }
            tracking = false
            if bounds.contains(convert(event.locationInWindow, from: nil)) {
                action?(event.clickCount >= 2)
            }
        }
    }
}

struct Quarter {
    var total = 0.0
    var seconds = 0.0
    var charging = false
    var level: Double? { seconds > 0 ? total / seconds : nil }
}

struct UsageHour {
    let start: Date
    let label: String
    let range: String
    var drain: Int?
    var screen: Int?
    var quarters = Array(repeating: Quarter(), count: 4)

    static func slots(for date: Date, calendar: Calendar) -> [UsageHour] {
        guard let day = calendar.dateInterval(of: .day, for: date) else { return [] }
        let count = Int(ceil(day.duration / 3600))
        return (0..<count).map { i in
            let t = day.start.addingTimeInterval(Double(i) * 3600)
            let next = t.addingTimeInterval(3600)
            let h = String(format: "%02d", calendar.component(.hour, from: t))
            let end = i + 1 == count ? "24" : String(format: "%02d", calendar.component(.hour, from: next))
            return UsageHour(start: t, label: h, range: "\(h):00–\(end):00")
        }
    }

    // Weight each reading by time until the next one. Include the reading
    // before midnight, but don't fill long shutdowns or future intervals.
    static func loadLevels(_ db: OpaquePointer?, into days: inout [UsageDay], until now: Date) {
        guard let first = days.first?.id else { return }
        let limit = 1800.0
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let query = """
        SELECT timestamp, Level, IsCharging FROM PLBatteryAgent_EventBackward_BatteryUI
        WHERE timestamp BETWEEN ? AND ? AND Level BETWEEN 0 AND 100 ORDER BY timestamp
        """
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_double(stmt, 1, first.timeIntervalSince1970 - limit)
        sqlite3_bind_double(stmt, 2, now.timeIntervalSince1970)
        var samples: [(time: Double, level: Double, charging: Bool)] = []
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { return }
            samples.append((sqlite3_column_double(stmt, 0), sqlite3_column_double(stmt, 1),
                            sqlite3_column_int(stmt, 2) == 1))
        }
        guard !samples.isEmpty else { return }
        var k = 0
        for d in days.indices {
            for h in days[d].hours.indices {
                let hour = days[d].hours[h].start.timeIntervalSince1970
                for q in 0..<4 {
                    let start = hour + 900 * Double(q)
                    let end = min(start + 900, now.timeIntervalSince1970)
                    guard end > start else { return }
                    while k+1 < samples.count && samples[k+1].time <= start { k += 1 }
                    var bucket = Quarter()
                    var i = k
                    while i < samples.count && samples[i].time < end {
                        let sample = samples[i]
                        let next = i+1 < samples.count ? samples[i+1].time : end
                        let elapsed = min(next, end, sample.time + limit) - max(start, sample.time)
                        if elapsed > 0 {
                            bucket.total += sample.level * elapsed
                            bucket.seconds += elapsed
                            bucket.charging = bucket.charging || sample.charging
                        }
                        i += 1
                    }
                    days[d].hours[h].quarters[q] = bucket
                }
            }
        }
    }
}

struct DayGraphs: View {
    let day: UsageDay
    @State private var hovered: Int?
    @State private var pinned: Int?
    private var focus: Int? { hovered ?? pinned }
    private var selected: UsageHour? {
        guard let focus, day.hours.indices.contains(focus) else { return nil }
        return day.hours[focus]
    }
    private var screenTime: String {
        guard let selected else { return day.screenText }
        guard let seconds = selected.screen else { return "—" }
        if seconds > 0 && seconds < 60 { return "< " + L.minutes(1) }
        return L.minutes(min(60, (seconds + 30) / 60))
    }
    private var spent: String {
        if let selected { return selected.drain.map { $0 == 0 ? "0 %" : "−\($0) %" } ?? "—" }
        return day.drain == nil ? L.text("noData") : L.format("spent", day.energyText)
    }
    var body: some View {
        VStack(spacing: 10) {
            chart(screen: false)
            Divider()
            chart(screen: true)
        }
    }

    private func chart(screen: Bool) -> some View {
        let title = screen ? L.text("screen") : L.text("level")
        let value = screen ? screenTime : spent
        let ticks = screen ? [60,30,0].map(L.minutes) : ["100 %", "50 %", "0 %"]
        let width: CGFloat = 262
        let height: CGFloat = 78
        let step = width / CGFloat(max(day.hours.count, 1))
        let empty = screen ? day.screen == nil : !day.hours.contains { $0.quarters.contains { $0.level != nil } }
        return VStack(spacing: 9) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                if !screen, let selected {
                    Text(selected.range).font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color.primary.opacity(0.82))
                }
                Text(value).font(.system(size: 14, weight: .bold).monospacedDigit())
            }.frame(height: 18).lineLimit(1).minimumScaleFactor(0.86)
            HStack(alignment: .top, spacing: 4) {
                ZStack(alignment: .topLeading) {
                    Plot(hours: day.hours, screen: screen, focus: focus, height: height)
                    ForEach(day.hours.indices, id: \.self) { i in
                        if let h = Int(day.hours[i].label), h % 3 == 0 {
                            Text(day.hours[i].label)
                                .font(.system(size: 10, weight: .medium).monospacedDigit())
                                .foregroundStyle(Color.primary.opacity(0.72))
                                .offset(x: CGFloat(i) * step + 2, y: height + 14)
                        }
                    }
                    if empty {
                        Text(L.text("noData")).font(.caption).foregroundStyle(.secondary)
                            .frame(width: width, height: height)
                    }
                }
                .frame(width: width, height: height + 28)
                .overlay(alignment: .topLeading) {
                    // The charging strip and time labels below the grid are display-only.
                    Color.clear
                        .frame(width: width, height: height)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let p): hovered = index(at: p, step: step, height: height)
                            case .ended: hovered = nil
                            }
                        }
                        .onTapGesture { point in
                            guard let i = index(at: point, step: step, height: height) else { return }
                            pinned = pinned == i ? nil : i
                        }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(screen ? title : L.text("usage"))
                .accessibilityValue([selected?.range, value].compactMap { $0 }.joined(separator: ", "))
                .accessibilityAdjustableAction { direction in
                    let next = (focus ?? -1) + (direction == .increment ? 1 : -1)
                    pinned = day.hours.indices.contains(next) ? next : nil
                }
                ZStack(alignment: .topTrailing) {
                    ForEach(0..<3) { i in
                        Text(ticks[i]).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                            .foregroundStyle(Color.primary.opacity(0.70))
                            .frame(width: 38, height: 12, alignment: .trailing)
                            .offset(y: CGFloat(i) * height / 2 - 6)
                    }
                }
            }
        }
    }
    private func index(at point: CGPoint, step: CGFloat, height: CGFloat) -> Int? {
        guard point.y >= 0, point.y < height else { return nil }
        let i = Int(floor(point.x / step))
        guard day.hours.indices.contains(i), day.hours[i].start <= Date() else { return nil }
        return i
    }
}

private struct Plot: View {
    let hours: [UsageHour]
    let screen: Bool
    let focus: Int?
    let height: CGFloat
    var body: some View {
        Canvas { context, size in
            guard !hours.isEmpty else { return }
            let step = size.width / CGFloat(hours.count)
            let green = Color(nsColor: .systemGreen)
            let blue = Color(nsColor: .systemBlue)
            let grid = Color.primary.opacity(0.19)
            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color, _ radius: CGFloat = 0) {
                context.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: radius), with: .color(color))
            }
            if let focus {
                rect(CGFloat(focus) * step, 0, step, height, (screen ? blue : green).opacity(0.20), 2)
            }
            for n in 0...4 {
                rect(0, CGFloat(n) * height / 4, size.width, 0.5, grid)
            }
            for i in hours.indices where (Int(hours[i].label) ?? 1) % 3 == 0 {
                var line = Path()
                line.move(to: CGPoint(x: CGFloat(i) * step, y: 0))
                line.addLine(to: CGPoint(x: CGFloat(i) * step, y: height + 26))
                context.stroke(line, with: .color(grid), style: StrokeStyle(lineWidth: 0.6, dash: [2, 2]))
            }
            rect(size.width - 0.5, 0, 0.5, height, grid)
            var chargeStart: CGFloat?
            func endCharge(at x: CGFloat) {
                guard let start = chargeStart else { return }
                chargeStart = nil
                rect(start, 0, x - start, height, green.opacity(0.18))
                if x - start >= 14 {
                    let icon = Image(systemName: "bolt.fill").renderingMode(.template)
                    var bolt = context.resolve(icon)
                    bolt.shading = .color(green)
                    let center = (start + x) / 2
                    rect(start, height + 5, center - start - 4, 3, green, 1.5)
                    rect(center + 4, height + 5, x - center - 4, 3, green, 1.5)
                    context.draw(bolt, in: CGRect(x: center - 3.5, y: height + 1, width: 7, height: 11))
                } else {
                    rect(start, height + 5, x - start, 3, green, 1.5)
                }
            }
            for (i, hour) in hours.enumerated() {
                let x = CGFloat(i) * step
                let alpha = focus == nil || focus == i ? 1.0 : 0.60
                if screen {
                    guard let s = hour.screen, s > 0 else { continue }
                    let h = max(1, height * min(1, CGFloat(s) / 3600))
                    rect(x + step * 0.16, height - h, step * 0.68, h, blue.opacity(alpha), 1.6)
                } else {
                    let pitch = step / 4
                    for (j, q) in hour.quarters.enumerated() {
                        let left = x + CGFloat(j) * pitch
                        if q.charging {
                            if chargeStart == nil { chargeStart = left }
                        } else { endCharge(at: left) }
                        guard let level = q.level, level > 0 else { continue }
                        let h = max(1, height * level / 100)
                        let color = level <= 10 && !q.charging ? Color(nsColor: .systemRed) : green
                        rect(left + 0.35, height - h, pitch - 0.7, h, color.opacity(alpha), 0.8)
                    }
                }
            }
            endCharge(at: size.width)
        }
    }
}
