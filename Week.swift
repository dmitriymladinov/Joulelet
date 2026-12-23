import SwiftUI
import SQLite3

struct UsageDay: Identifiable {
    let id: Date
    var drain: Int?
    var screen: Int?
    var hours: [UsageHour] = []

    var weekday: String { L.weekday.string(from: id).capitalized(with: L.locale) }
    var date: String { L.date.string(from: id) }

    var energyText: String { drain.map { "\($0) %" } ?? L.text("noData") }
    var screenText: String {
        guard let screen else { return L.text("noData") }
        if screen > 0 && screen < 60 { return "< " + L.minutes(1) }
        return L.duration((screen + 30) / 60)
    }
}

enum WeekReader {
    // The day totals and hourly drill-down share the same aggregates.
    // Level is charge spent in that hour, including discharge across top-ups.
    static let file = "/var/db/powerlog/Library/BatteryLife/CurrentPowerlog.PLSQL"
    static func read(now: Date = Date(), calendar: Calendar = .current, path: String = file) -> [UsageDay] {
        let today = calendar.startOfDay(for: now)
        var days = (-6...0).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: today).map { UsageDay(id: $0) }
        }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard days.count == 7, sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(db, 250)
        for i in days.indices {
            days[i].hours = UsageHour.slots(for: days[i].id, calendar: calendar)
        }
        func fill(_ field: WritableKeyPath<UsageHour, Int?>, _ query: String) {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return }
            sqlite3_bind_double(stmt, 1, days[0].id.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 2, now.timeIntervalSince1970)
            var sums = [Int: Int]()
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else { return }
                guard sqlite3_column_type(stmt, 1) != SQLITE_NULL else { continue }
                let value = Int(sqlite3_column_int64(stmt, 1))
                guard value >= 0, value <= 86400 else { continue }
                let offset = sqlite3_column_double(stmt, 0) - days[0].id.timeIntervalSince1970
                sums[Int(offset / 3600), default: 0] += value
            }
            var slot = 0
            for i in days.indices {
                for j in days[i].hours.indices {
                    days[i].hours[j][keyPath: field] = sums[slot]
                    slot += 1
                }
            }
        }
        fill(\.drain, "SELECT timestamp, Level FROM PLBatteryAgent_Aggregate_UILevel WHERE timestamp BETWEEN ? AND ?")
        fill(\.screen, "SELECT timestamp, ScreenOn FROM PLDisplayAgent_Aggregate_ScreenOn WHERE timestamp BETWEEN ? AND ?")
        for i in days.indices {
            let drain = days[i].hours.compactMap(\.drain)
            let screen = days[i].hours.compactMap(\.screen)
            if !drain.isEmpty { days[i].drain = drain.reduce(0,+) }
            if !screen.isEmpty { days[i].screen = screen.reduce(0,+) }
        }
        UsageHour.loadLevels(db, into: &days, until: now)
        return days.contains { $0.drain != nil || $0.screen != nil } ? days : []
    }
}

struct WeekView: View {
    @MainActor private static var cached: [UsageDay]?
    @MainActor private static var loadedAt: TimeInterval = -.infinity
    @MainActor private static var loading: Task<[UsageDay], Never>?
    @MainActor private static var validCache: [UsageDay]? {
        guard let days = cached else { return nil }
        if let last = days.last, !Calendar.current.isDateInToday(last.id) { return nil }
        return days
    }

    // The preloader and all chart views share one read, including on Macs
    // without a readable PowerLog. Hidden views never start a polling loop.
    @MainActor private static func snapshot() async -> [UsageDay] {
        if let days = validCache, ProcessInfo.processInfo.systemUptime - loadedAt < 30 { return days }
        if let loading { return await loading.value }
        let read = Task.detached(priority: .utility) { WeekReader.read() }
        loading = read
        let days = await read.value
        cached = days
        loadedAt = ProcessInfo.processInfo.systemUptime
        loading = nil
        return days
    }
    @MainActor static func preload() async {
        _ = await snapshot()
    }

    #if UI_TESTS
    private var isFixture = false
    #endif
    @State private var week: [UsageDay]? = WeekView.validCache
    @State private var selected: Date?  // nil follows today across midnight
    @State private var hourly = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let week {
                if week.count == 7 {
                    let index = week.firstIndex { $0.id == selected } ?? 6
                    if hourly {
                        VStack(spacing: 11) {
                            ZStack {
                                Text(week[index].date).font(.system(size: 14, weight: .semibold))
                                    .lineLimit(1).minimumScaleFactor(0.76).frame(width: 132)
                                HStack(spacing: 6) {
                                    Button { showHours(false) } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "chevron.left")
                                            Text(L.text("week"))
                                        }.font(.system(size: 12, weight: .semibold))
                                         .padding(.horizontal, 9).frame(height: 24)
                                         .background(.quaternary, in: Capsule())
                                    }.buttonStyle(.plain)
                                    Spacer()
                                    arrow("chevron.left", L.text("prev"), index - 1, week)
                                    arrow("chevron.right", L.text("next"), index + 1, week)
                                }
                            }
                            DayGraphs(day: week[index]).id(week[index].id)
                        }
                        .transition(.opacity)
                    } else {
                        weekGraphs(week, index)
                            .transition(.opacity)
                    }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "chart.bar").font(.title)
                        Text(L.text("unavailable")).font(.headline)
                        Text(L.text("waiting"))
                            .foregroundStyle(Color.primary.opacity(0.70)).multilineTextAlignment(.center)
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(minWidth: 304, maxWidth: 304, minHeight: 340, maxHeight: .infinity)
        .task {
            #if UI_TESTS
            if isFixture { return }
            #endif
            while !Task.isCancelled {
                let result = await Self.snapshot()
                guard !Task.isCancelled else { return }
                week = result
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }

    private func showHours(_ value: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { hourly = value }
    }

    private func weekGraphs(_ week: [UsageDay], _ index: Int) -> some View {
        VStack(spacing: 12) {
            HStack {
                arrow("chevron.left", L.text("prev"), index - 1, week)
                Spacer()
                Button { showHours(true) } label: {
                    Text(title(index, week)).font(.system(size: 14, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.78)
                }.buttonStyle(.plain).help(L.text("hourly"))
                Spacer()
                arrow("chevron.right", L.text("next"), index + 1, week)
            }
            graph(week, index, screen: false)
            Divider()
            graph(week, index, screen: true)
        }
        .padding(.vertical, 2)
    }

    private func title(_ i: Int, _ days: [UsageDay]) -> String {
        let label = i == 6 ? L.text("today") : i == 5 ? L.text("yesterday") : days[i].weekday
        return "\(label), \(days[i].date)"
    }

    static func shouldOpenHours(tapped: Int, selected: Int, detail: Bool) -> Bool {
        detail || tapped == selected
    }

    private func activateDay(_ i: Int, current: Int, days: [UsageDay], detail: Bool) {
        select(i, days)
        if Self.shouldOpenHours(tapped: i, selected: current, detail: detail) {
            showHours(true)
        }
    }

    private func select(_ i: Int, _ days: [UsageDay]) {
        guard days.indices.contains(i) else { return }
        selected = i == 6 ? nil : days[i].id
    }

    private func arrow(_ symbol: String, _ label: String, _ i: Int, _ days: [UsageDay]) -> some View {
        Button { select(i, days) } label: {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 24).background(.quaternary, in: Capsule())
        }
        .buttonStyle(.plain).disabled(!days.indices.contains(i)).accessibilityLabel(label)
    }

    private func graph(_ days: [UsageDay], _ index: Int, screen: Bool) -> some View {
        let color = Color(nsColor: screen ? .systemBlue : .systemGreen)
        let values = days.map { screen ? $0.screen : $0.drain }
        let peak = values.compactMap { $0 }.max() ?? 0
        let unit = screen ? 3600 : 25
        let step = max(1, (peak + 3 * unit - 1) / (3 * unit)) * unit
        let height = CGFloat(80)
        let name = screen ? L.text("screen") : L.text("usage")
        return VStack(spacing: 0) {
            HStack {
                Text(name).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(screen ? days[index].screenText : days[index].energyText)
                    .font(.system(size: 15, weight: .bold).monospacedDigit())
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.bottom, 11)
            HStack(alignment: .top, spacing: 4) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(days.indices, id: \.self) { i in
                        let value = values[i]
                        let info = screen ? days[i].screenText : days[i].energyText
                        Button { activateDay(i, current: index, days: days, detail: false) } label: {
                            VStack(spacing: 5) {
                                ZStack(alignment: .bottom) {
                                    if let value {
                                        UnevenRoundedRectangle(topLeadingRadius: 5, topTrailingRadius: 5)
                                            .fill(color.opacity(i == index ? 1 : 0.72))
                                            .frame(width: 21, height: value == 0 ? 0 : max(2, height * CGFloat(value) / CGFloat(step * 3)))
                                    } else {
                                        Text("–").foregroundStyle(Color.primary.opacity(0.70)).padding(.bottom, 2)
                                    }
                                }
                                .frame(maxWidth: .infinity).frame(height: height, alignment: .bottom)
                                Text(days[i].weekday)
                                    .font(.system(size: 11, weight: i == index ? .bold : .medium))
                                    .foregroundStyle(Color.primary.opacity(i == index ? 1 : 0.76))
                                    .lineLimit(1).minimumScaleFactor(0.75).frame(width: 34, height: 18)
                            }
                            .frame(maxWidth: .infinity)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: i == index)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .overlay {
                            DayPress(hint: "\(days[i].date) · \(info)\n\(L.text(i == index ? "hourly" : "gesture"))") { detail in
                                activateDay(i, current: index, days: days, detail: detail)
                            }
                        }
                        .accessibilityAction(named: L.text("hourly")) { select(i, days); showHours(true) }
                        .accessibilityLabel("\(name), \(title(i, days)), \(info)")
                        .accessibilityAddTraits(i == index ? .isSelected : [])
                    }
                }
                .background {
                    // Keep one moving highlight per row, including the weekday label.
                    GeometryReader { area in
                        let column = area.size.width / CGFloat(days.count)
                        RoundedRectangle(cornerRadius: 6)
                            .fill(color.opacity(0.24))
                            .frame(width: column, height: area.size.height)
                            .offset(x: CGFloat(index) * column)
                            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 1), value: index)
                    }
                    .allowsHitTesting(false)
                }
                .background(alignment: .top) {
                    VStack(spacing: 0) {
                        ForEach(0..<4) { n in
                            if n != 0 { Spacer() }
                            Rectangle().fill(Color.primary.opacity(0.22)).frame(height: 0.5)
                        }
                    }.frame(height: height)
                }
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(0..<4) { n in
                        if n != 0 { Spacer() }
                        let tick = (3 - n) * step
                        Text(screen ? L.hours(tick / 3600) : "\(tick) %")
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(Color.primary.opacity(0.70))
                            .lineLimit(1).minimumScaleFactor(0.8).frame(height: 12)
                    }
                }.frame(width: 38, height: height + 12, alignment: .trailing).offset(y: -6)
            }
        }
    }
}

// The host stays mounted as the panel body changes, so a click mid-animation
// redirects the original spring instead of creating a second indicator.
struct BatteryTabs: View {
    var onChange: (Bool) -> Void
    @State private var week = false
    @State private var hover: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill((scheme == .dark ? Color.white : Color.black).opacity(scheme == .dark ? 0.18 : 0.11))
                .frame(width: 52, height: 24)
                .offset(x: week ? 54 : 0)
            HStack(spacing: 2) {
                tab(false, "battery.75percent", L.text("battery"))
                tab(true, "chart.bar.fill", L.text("stats"))
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.08), in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
        .frame(width: 304)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.88), value: week)
    }

    private func tab(_ target: Bool, _ icon: String, _ label: String) -> some View {
        let active = week == target
        return Button {
            guard !active else { return }
            week = target
            onChange(target)
        } label: {
            Image(systemName: icon)
                .font(.system(size: 12, weight: active ? .semibold : .medium))
                .foregroundStyle(.primary.opacity(active ? 1 : hover == target ? 0.92 : 0.62))
                .shadow(color: Color.accentColor.opacity(active ? 0.22 : 0), radius: 2)
                .scaleEffect(reduceMotion ? 1 : active ? 1.06 : hover == target ? 1.05 : 1)
                .frame(width: 52, height: 24)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                if inside { hover = target } else if hover == target { hover = nil }
            }
        }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
