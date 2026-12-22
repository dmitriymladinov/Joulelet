// Appended to the application source (without its entry point) by tests/run.sh.
// No system settings, login items or other applications are changed.
extension BatteryPanelController {
    func checkPanel(_ mode: PercentageMode, state: BatteryState, health: BatteryHealthInfo, busy: Bool) {
        let rows = busy ? (1...4).map { TopEnergyApp(name: "Sample \($0)", cpuPercent: Double($0) * 11.9, icon: nil, app: nil) } : []
        energyRows = rows
        let (card, raw) = buildContentView(state: state, health: health, topApps: rows, mode: mode)
        let stack = raw as! NSStackView
        let height = ceil(stack.fittingSize.height + 26)
        // Keep the rounded card at its requested position, with room for the blur.
        let frame = NSRect(x: 90, y: 80, width: 336, height: height)
        installCard(card, at: frame)
        defer { panel.contentView = nil }
        precondition(!panel.hasShadow && !panel.isOpaque && panel.contentView is PanelShadowContainerView)
        precondition(panel.convertToScreen(card.convert(card.bounds, to: nil)) == frame)
        let margin = frame.minY - panel.frame.minY
        precondition(margin - PanelShadowContainerView.drop >= 4 * PanelShadowContainerView.blur)
        precondition(frame.minX - panel.frame.minX == margin && panel.frame.maxX - frame.maxX == margin)
        card.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        func inspect(_ view: NSView) {
            if let label = view as? NSTextField, let font = label.font {
                let width = (label.stringValue as NSString).size(withAttributes: [.font: font]).width
                if label.maximumNumberOfLines == 1 {
                    precondition(width <= label.bounds.width + 2, "Clipped \(label.stringValue) \(width)/\(label.bounds.width)")
                }
                let box = label.convert(label.bounds, to: card)
                precondition(box.minX >= -0.5 && box.maxX <= 336.5 && box.minY >= -1 && box.maxY <= height + 1,
                             "Out of bounds: \(label.stringValue) \(box) \(height)")
            }
            view.subviews.forEach(inspect)
        }
        inspect(stack)
        var actions: [String] = []
        onToggleLowPower = { actions.append("power") }
        onSelectEnergyMode = { actions.append("mode:\($0.rawValue)") }
        onOpenActivityMonitor = { actions.append("monitor") }
        onOpenBatterySettings = { actions.append("settings") }
        let buttons = stack.arrangedSubviews.compactMap { $0 as? InteractiveHoverRow }
        if !state.hasBattery {
            precondition(buttons.count == 1 && energyBadges.isEmpty && pctLabel?.stringValue == "—")
            return
        }
        if state.supportsHighPower {
            buttons.prefix(3).forEach { $0.onClick?() }
            buttons.suffix(2).forEach { $0.onClick?() }
            precondition(actions == ["mode:0", "mode:1", "mode:2", "monitor", "settings"])
        } else {
            buttons.first?.onClick?()
            buttons.suffix(2).forEach { $0.onClick?() }
            precondition(actions == ["power", "monitor", "settings"])
        }
        // Verify tab 2 matches tab 1 height exactly (zero window stretch on switch).
        showingWeek = true
        for row in stack.arrangedSubviews.dropFirst() { row.removeFromSuperview() }
        populate(stack, state: state, health: health, topApps: rows, mode: mode)
        stack.layoutSubtreeIfNeeded()
        let weekHeight = ceil(max(stack.fittingSize.height + 26, minCardHeight))
        precondition(weekHeight == height, "Tab height mismatch: battery=\(height) week=\(weekHeight)")
        showingWeek = false
    }

    func checkPreload() {
        let state = BatteryState(percent: 76, isCharging: false, isPluggedIn: false,
            isCharged: false, isLowPowerMode: false, timeRemainingMinutes: 412)
        let health = BatteryHealthInfo(cycleCount: 230, maxCapacityPercent: "96%", condition: nil)
        prepare(state: state, mode: .inside, health: health)
        precondition(prepared?.state == state && prepared?.mode == .inside)
        precondition(prepared!.card.frame.height >= minCardHeight && !isShown)
        prepared = nil
    }

    func renderProPreview(to path: String) {
        let proState = BatteryState(percent: 100, isCharging: false, isPluggedIn: false, isCharged: false,
            isLowPowerMode: false, timeRemainingMinutes: 410, energyMode: .highPower, supportsHighPower: true)
        let info = BatteryHealthInfo(cycleCount: 142, maxCapacityPercent: "97%", condition: L.text("normal"))
        energyRows = []
        let (card, raw) = buildContentView(state: proState, health: info, topApps: [], mode: .inside)
        let stack = raw as! NSStackView
        let h = ceil(stack.fittingSize.height + 26)
        card.setFrameSize(NSSize(width: 336, height: h))
        let bg = NSView(frame: NSRect(x: 0, y: 0, width: 336, height: h))
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor(srgbRed: 0.94, green: 0.96, blue: 0.99, alpha: 1).cgColor
        bg.addSubview(card)
        let win = NSWindow(contentRect: bg.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .aqua)
        win.contentView = bg
        bg.layoutSubtreeIfNeeded()
        card.layoutSubtreeIfNeeded()
        let rep = bg.bitmapImageRepForCachingDisplay(in: bg.bounds)!
        bg.cacheDisplay(in: bg.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}

let uiApp = NSApplication.shared
let lang = CommandLine.arguments[1]
let bundle = Bundle.main
let actual = bundle.preferredLocalizations.first!
precondition(actual == lang, "Expected \(lang), got \(actual)")
func strings(_ name: String) -> [String:String] {
    let path = bundle.resourceURL!.appendingPathComponent(name + ".lproj/Localizable.strings")
    return try! PropertyListSerialization.propertyList(from: Data(contentsOf: path), format:nil) as! [String:String]
}
let english = strings("en")
let current = strings(lang)
precondition(Set(english.keys) == Set(current.keys))
for (key, text) in current {
    precondition(!text.isEmpty && L.text(key) == text, "Missing \(lang) \(key)")
    if english[key]!.contains("%@") {
        precondition(L.format(key,"123").components(separatedBy: "123").count == 2)
    }
}
let suiteName = "JouleletTest." + UUID().uuidString
let prefs = UserDefaults(suiteName: suiteName)!
defer { prefs.removePersistentDomain(forName: suiteName) }
precondition(PercentageMode.saved(in: prefs) == .beside)
prefs.set(false, forKey: "showPercent")
precondition(PercentageMode.saved(in: prefs) == .hidden)
for m in PercentageMode.allCases {
    prefs.set(m.rawValue, forKey: "percentageMode")
    precondition(PercentageMode.saved(in: prefs) == m)
}
precondition(MenuMotion.remaining(since: 10, now: 10, reduced: false) == MenuMotion.duration)
precondition(MenuMotion.remaining(since: 10, now: 10.2, reduced: false) == 0)
precondition(MenuMotion.remaining(since: 10, now: 10, reduced: true) == 0)
precondition(abs(MenuMotion.remaining(since: 10, now: 10.04, reduced: false) - 0.06) < 0.0001)
let controller = BatteryPanelController()
controller.checkPreload()
controller.checkPanel(.beside, state: .unavailable, health: BatteryHealthInfo(cycleCount: nil, maxCapacityPercent: nil, condition: nil), busy: false)
precondition(JouleletRenderer.statusBarImage(for: .unavailable, mode: .inside).tiffRepresentation != nil)
for mode in PercentageMode.allCases {
    for percent in [0, 1, 20, 50, 89, 100] {
        for flags in 0..<4 {
            let state = BatteryState(percent: percent, isCharging: flags == 1, isPluggedIn: flags == 1 || flags == 2,
                isCharged: flags == 2, isLowPowerMode: flags == 3, timeRemainingMinutes: 759)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let icon = JouleletRenderer.statusBarImage(for: state, mode: mode, appearance: NSAppearance(named: name))
                precondition(icon.size.height == 14 && icon.size.width >= 25 && icon.size.width < 70)
                precondition(icon.tiffRepresentation != nil)
            }
            if percent == 100 {
                let info = BatteryHealthInfo(cycleCount: 1358, maxCapacityPercent: flags == 3 ? nil : "100%", condition: L.text("service"))
                controller.checkPanel(mode, state: state, health: info, busy: flags % 2 == 0)
                let proState = BatteryState(percent: 100, isCharging: flags == 1, isPluggedIn: flags == 1 || flags == 2,
                    isCharged: flags == 2, isLowPowerMode: flags == 3, timeRemainingMinutes: 759,
                    energyMode: flags == 3 ? .lowPower : (flags == 1 ? .highPower : .automatic), supportsHighPower: true)
                controller.checkPanel(mode, state: proState, health: info, busy: flags % 2 == 0)
            }
        }
    }
}
for offset: CGFloat in [-1920, 0, 1728] {
    let visible = CGRect(x: offset, y: 55, width: 1440, height: 800)
    for x: CGFloat in [0, 100, 660, 900, 1320, 1380] {
        let button = CGRect(x: offset + x, y: 855, width: 60, height: 33)
        let frame = MenuPlacement.frame(button: button, visible: visible, size: CGSize(width: 336, height: 485))
        precondition(visible.contains(frame) && frame.maxY == 850)
        if x >= 200 && x <= 1200 { precondition(abs(frame.midX - button.midX) <= 1.0) }
    }
}
if lang == "ru" {
    controller.renderProPreview(to: "build/pro-modes-ru.png")
}
let days = (0..<7).map { i -> UsageDay in
    let day = Date(timeIntervalSince1970: 1790000000 + Double(i*86400))
    return UsageDay(id: day, drain: 150, screen: 68900, hours: UsageHour.slots(for: day, calendar: .current))
}
for d in days {
    precondition(!d.date.isEmpty && !d.weekday.isEmpty && d.screenText == L.duration(1148))
}
@MainActor func render<V: View>(_ view: V, _ name: String) {
    let host = NSHostingView(rootView: view.padding(10).background(Color.white).environment(\.colorScheme,.light))
    let frame = CGRect(origin: .zero, size: host.fittingSize)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "build/\(lang)-\(name).png"))
}
MainActor.assumeIsolated { render(VStack {
    BatteryTabs { _ in }
    ForEach(PercentageMode.allCases, id: \.self) { mode in
        PercentagePicker(selection: mode, change: { _ in }).frame(width: 304)
    }
    WeekView(fixture: days, detail: false)
    WeekView(fixture: days, detail: true)
    WeekView(fixture: [], detail: false).frame(height: 340)
}, "layout") }
print(lang, current.count, "strings · 25 panel states · 144 icon renders ·", L.text("battery"), days[6].date)
