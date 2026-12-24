// Appended to the application source (without its entry point) by tests/run.sh.
// No system settings, login items or other applications are changed.
extension BatteryPanelController {
    @discardableResult
    func checkPanel(_ mode: PercentageMode, state: BatteryState, health: BatteryHealthInfo, appCount: Int) -> CGFloat {
        let rows = (0..<appCount).map { i in
            TopEnergyApp(name: "Sample \(i + 1)", cpuPercent: Double(appCount - i) * 6.4, icon: nil, app: nil)
        }
        energyRows = rows
        var launchEnabled = false
        readLaunchAtLogin = { launchEnabled }
        let (card, raw) = buildContentView(state: state, health: health, topApps: rows, mode: mode)
        let stack = raw as! NSStackView
        let height = ceil(max(stack.fittingSize.height + 26, minCardHeight))
        // Keep the rounded card at its requested position, with room for the blur.
        let frame = NSRect(x: 90, y: 80, width: 336, height: height)
        installCard(card, at: frame)
        defer { panel.contentView = nil }
        precondition(!panel.hasShadow && !panel.isOpaque && panel.contentView is PanelShadowContainerView)
        precondition(panel.alphaValue == 1.0)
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
                if let row = label.superview as? InteractiveHoverRow {
                    precondition(label.bounds.height <= row.bounds.height + 0.5,
                                 "Vertically clipped \(label.stringValue) \(label.bounds.height)/\(row.bounds.height)")
                }
            }
            view.subviews.forEach(inspect)
        }
        inspect(stack)
        var actions: [String] = []
        onToggleLaunchAtLogin = { next in
            launchEnabled = next
            actions.append("login:\(next)")
            return next
        }
        onToggleLowPower = { actions.append("power") }
        onSelectEnergyMode = { actions.append("mode:\($0.rawValue)") }
        onOpenActivityMonitor = { actions.append("monitor") }
        onOpenBatterySettings = { actions.append("settings") }
        onQuit = { actions.append("quit") }
        func collectButtons(_ view: NSView) -> [InteractiveHoverRow] {
            var out: [InteractiveHoverRow] = []
            if let row = view as? InteractiveHoverRow { out.append(row) }
            for sub in view.subviews { out.append(contentsOf: collectButtons(sub)) }
            return out
        }
        func findLogin(_ view: NSView) -> LaunchAtLoginButton? {
            if let btn = view as? LaunchAtLoginButton { return btn }
            for sub in view.subviews {
                if let found = findLogin(sub) { return found }
            }
            return nil
        }
        func findQuit(_ view: NSView) -> PowerQuitButton? {
            if let btn = view as? PowerQuitButton { return btn }
            for sub in view.subviews {
                if let found = findQuit(sub) { return found }
            }
            return nil
        }
        let buttons = collectButtons(stack)
        if !state.hasBattery {
            precondition(buttons.count == 1 && energyBadges.isEmpty && pctLabel?.stringValue == "—")
            return height
        }
        let loginBtn = findLogin(stack)
        let quitBtn = findQuit(stack)
        if let meta = metaLabel {
            precondition(meta.maximumNumberOfLines == 1 && meta.bounds.height <= 18,
                         "Metadata wrapped onto multiple lines: \(meta.stringValue) height=\(meta.bounds.height)")
        }
        precondition(loginBtn != nil && loginBtn?.toolTip == L.text("launchAtLogin"))
        precondition(quitBtn != nil && quitBtn?.toolTip == L.text("quitJoulelet"))
        precondition(loginBtn?.isAccessibilityElement() == true && quitBtn?.isAccessibilityElement() == true)
        if state.supportsHighPower {
            buttons.prefix(3).forEach { $0.onClick?() }
            buttons.suffix(2).forEach { $0.onClick?() }
            precondition(loginBtn?.accessibilityPerformPress() == true)
            precondition(quitBtn?.accessibilityPerformPress() == true)
            precondition(actions == ["mode:0", "mode:1", "mode:2", "monitor", "settings", "login:true", "quit"], "Unexpected actions: \(actions)")
        } else {
            buttons.first?.onClick?()
            buttons.suffix(2).forEach { $0.onClick?() }
            precondition(loginBtn?.accessibilityPerformPress() == true)
            precondition(quitBtn?.accessibilityPerformPress() == true)
            precondition(actions == ["power", "monitor", "settings", "login:true", "quit"], "Unexpected actions: \(actions)")
        }
        // Verify tab 2 matches tab 1 height exactly (zero window stretch on switch).
        showingWeek = true
        for row in stack.arrangedSubviews.dropFirst() { row.removeFromSuperview() }
        populate(stack, state: state, health: health, topApps: rows, mode: mode)
        stack.layoutSubtreeIfNeeded()
        let weekHeight = ceil(max(stack.fittingSize.height + 26, minCardHeight))
        precondition(weekHeight == height, "Tab height mismatch: battery=\(height) week=\(weekHeight)")
        showingWeek = false
        return height
    }

    func checkEnergyRowScaling(state: BatteryState, health: BatteryHealthInfo) {
        let h2 = checkPanel(.beside, state: state, health: health, appCount: 2)
        let h3 = checkPanel(.beside, state: state, health: health, appCount: 3)
        let h4 = checkPanel(.beside, state: state, health: health, appCount: 4)
        precondition(h2 == h3 && h3 == h4, "Adaptive energy rows changed card height: 2=\(h2), 3=\(h3), 4=\(h4)")
        let m2 = EnergyRowMetrics.forCount(2)
        let m3 = EnergyRowMetrics.forCount(3)
        let m4 = EnergyRowMetrics.forCount(4)
        precondition(m2.rowHeight > m3.rowHeight && m3.rowHeight > m4.rowHeight)
        precondition(m2.iconSize > m3.iconSize && m3.iconSize > m4.iconSize)
        precondition(m2.nameFontSize > m3.nameFontSize && m3.nameFontSize > m4.nameFontSize)
    }

    func renderAppsPreview(count: Int, dark: Bool, to path: String) {
        let state = BatteryState(percent: 26, isCharging: false, isPluggedIn: false, isCharged: false,
            isLowPowerMode: false, timeRemainingMinutes: 236)
        let info = BatteryHealthInfo(cycleCount: 143, maxCapacityPercent: "97%", condition: L.text("normal"))
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }
        let sampleNames = ["OpenBot", "Dia", "Telegram", "Activity Monitor"]
        let samplePcts = [9.7, 2.4, 2.1, 2.0]
        let rows: [TopEnergyApp] = (0..<count).map { i in
            let fallbackIcon = running.indices.contains(i) ? running[i].icon : NSWorkspace.shared.icon(forFile: "/System/Applications/Utilities/Activity Monitor.app")
            return TopEnergyApp(name: sampleNames[i], cpuPercent: samplePcts[i], icon: fallbackIcon, app: nil)
        }
        energyRows = rows
        let (card, raw) = buildContentView(state: state, health: info, topApps: rows, mode: .beside)
        let stack = raw as! NSStackView
        let h = ceil(max(stack.fittingSize.height + 26, minCardHeight))
        card.setFrameSize(NSSize(width: 336, height: h))
        let bg = NSView(frame: NSRect(x: 0, y: 0, width: 336, height: h))
        bg.wantsLayer = true
        bg.layer?.backgroundColor = dark
            ? NSColor(srgbRed: 0.16, green: 0.16, blue: 0.15, alpha: 1).cgColor
            : NSColor(srgbRed: 0.94, green: 0.96, blue: 0.99, alpha: 1).cgColor
        bg.addSubview(card)
        let win = NSWindow(contentRect: bg.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        win.contentView = bg
        bg.layoutSubtreeIfNeeded()
        card.layoutSubtreeIfNeeded()
        let rep = bg.bitmapImageRepForCachingDisplay(in: bg.bounds)!
        bg.cacheDisplay(in: bg.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }

    func checkPreload() {
        let state = BatteryState(percent: 76, isCharging: false, isPluggedIn: false,
            isCharged: false, isLowPowerMode: false, timeRemainingMinutes: 412)
        let emptyHealth = BatteryHealthInfo(cycleCount: nil, maxCapacityPercent: nil, condition: nil)
        let fullHealth = BatteryHealthInfo(cycleCount: 1358, maxCapacityPercent: nil, condition: L.text("service"))
        prepare(state: state, mode: .inside, health: emptyHealth)
        precondition(prepared?.supportsHighPower == state.supportsHighPower && prepared?.mode == .inside)
        precondition(prepared?.reduceTransparency == NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        precondition(prepared!.card.frame.height >= minCardHeight && !isShown)
        // Verify prepared card relayouts cleanly if metadata grows to multiple lines.
        let initialHeight = prepared!.card.frame.height
        metaLabel = prepared!.metaLabel
        sourceLabel = prepared!.sourceLabel
        pctLabel = prepared!.pctLabel
        energyBadges = prepared!.energyBadges
        updateLiveLabels(state: state, health: fullHealth)
        prepared!.stack.layoutSubtreeIfNeeded()
        let updatedHeight = ceil(max(prepared!.stack.fittingSize.height + 26.0, minCardHeight))
        precondition(updatedHeight >= initialHeight)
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
let suiteName = "io.github.dmitriymladinov.joulelet.tests.prefs"
let prefs = UserDefaults(suiteName: suiteName)!
prefs.removePersistentDomain(forName: suiteName)
defer { prefs.removePersistentDomain(forName: suiteName) }
precondition(PercentageMode.saved(in: prefs) == .beside)
prefs.set(false, forKey: "showPercent")
precondition(PercentageMode.saved(in: prefs) == .hidden)
for m in PercentageMode.allCases {
    prefs.set(m.rawValue, forKey: "percentageMode")
    precondition(PercentageMode.saved(in: prefs) == m)
}
precondition(MenuMotion.duration == 0)
precondition(MenuMotion.remaining(since: 10, now: 10, reduced: false) == 0)
precondition(MenuMotion.remaining(since: 10, now: 10.2, reduced: false) == 0)
precondition(MenuMotion.remaining(since: 10, now: 10, reduced: true) == 0)
// Verify EnergyAppsReader always guarantees at least 2 apps (up to 4 when heavy)
do {
    typealias C = EnergyAppsReader.Candidate
    let idle = [
        C(pid: 10, name: "Finder", bundleIdentifier: "com.apple.finder", cpu: 0.0, rss: 200, isActive: false),
        C(pid: 20, name: "Telegram", bundleIdentifier: "com.tdesktop.Telegram", cpu: 0.0, rss: 150, isActive: false),
        C(pid: 30, name: "Dia", bundleIdentifier: "company.thebrowser.dia", cpu: 0.0, rss: 900, isActive: false),
    ]
    precondition(EnergyAppsReader.rankAndSelect(idle).map(\.name) == ["Dia", "Telegram"])

    let oneHeavy = [
        C(pid: 10, name: "Finder", bundleIdentifier: "com.apple.finder", cpu: 0.0, rss: 200, isActive: false),
        C(pid: 20, name: "OpenBot", bundleIdentifier: "app.openbot.desktop", cpu: 9.7, rss: 500, isActive: false),
        C(pid: 30, name: "Dia", bundleIdentifier: "company.thebrowser.dia", cpu: 0.6, rss: 900, isActive: false),
        C(pid: 40, name: "Music", bundleIdentifier: "com.apple.Music", cpu: 0.2, rss: 300, isActive: false),
    ]
    precondition(EnergyAppsReader.rankAndSelect(oneHeavy).map(\.name) == ["OpenBot", "Dia"])

    let threeHeavy = [
        C(pid: 10, name: "OpenBot", bundleIdentifier: "app.openbot.desktop", cpu: 12.0, rss: 500, isActive: false),
        C(pid: 20, name: "Dia", bundleIdentifier: "company.thebrowser.dia", cpu: 8.5, rss: 900, isActive: false),
        C(pid: 30, name: "Xcode", bundleIdentifier: "com.apple.dt.Xcode", cpu: 2.1, rss: 1500, isActive: false),
        C(pid: 40, name: "Music", bundleIdentifier: "com.apple.Music", cpu: 1.9, rss: 300, isActive: false),
    ]
    precondition(EnergyAppsReader.rankAndSelect(threeHeavy).map(\.name) == ["OpenBot", "Dia", "Xcode"])

    let fiveHeavy = (1...5).map {
        C(pid: pid_t($0), name: "App\($0)", bundleIdentifier: "com.test.\($0)", cpu: Double($0) * 3.0, rss: 100, isActive: false)
    }
    precondition(EnergyAppsReader.rankAndSelect(fiveHeavy).map(\.name) == ["App5", "App4", "App3", "App2"])
}

let controller = BatteryPanelController()
controller.checkPreload()
controller.checkPanel(.beside, state: .unavailable, health: BatteryHealthInfo(cycleCount: nil, maxCapacityPercent: nil, condition: nil), appCount: 0)
precondition(JouleletRenderer.statusBarImage(for: .unavailable, mode: .inside).tiffRepresentation != nil)
for mode in PercentageMode.allCases {
    for percent in [0, 1, 20, 50, 89, 100] {
        for flags in 0..<4 {
            let state = BatteryState(percent: percent, isCharging: flags == 1, isPluggedIn: flags == 1 || flags == 2,
                isCharged: flags == 2, isLowPowerMode: flags == 3, timeRemainingMinutes: 759)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let icon = JouleletRenderer.statusBarImage(for: state, mode: mode, appearance: NSAppearance(named: name))
                precondition(icon.size.height == 14 && icon.size.width >= 25 && icon.size.width < 70)
                precondition(icon.representations.count == 2 && icon.representations.allSatisfy { $0 is NSBitmapImageRep })
                precondition(icon.tiffRepresentation != nil)
                let barIcon = JouleletRenderer.statusBarImage(for: state, mode: mode, appearance: NSAppearance(named: name), menuBarHitFill: true)
                precondition(barIcon.size.height == JouleletRenderer.menuBarHeight && barIcon.size.width >= icon.size.width + 7.5 && barIcon.size.width <= icon.size.width + 9.0)
                if let rep2x = barIcon.representations.compactMap({ $0 as? NSBitmapImageRep }).max(by: { $0.pixelsWide < $1.pixelsWide }) {
                    let cornerAlpha = rep2x.colorAt(x: 0, y: 0)?.alphaComponent ?? 0
                    let bottomRightAlpha = rep2x.colorAt(x: rep2x.pixelsWide - 1, y: rep2x.pixelsHigh - 1)?.alphaComponent ?? 0
                    precondition(cornerAlpha > 0 && cornerAlpha <= 0.02 && bottomRightAlpha > 0 && bottomRightAlpha <= 0.02,
                                 "Menu bar hit fill alpha out of range: \(cornerAlpha), \(bottomRightAlpha)")
                }
            }
            if percent == 100 {
                let info = BatteryHealthInfo(cycleCount: 1358, maxCapacityPercent: flags == 3 ? nil : "100%", condition: L.text("service"))
                let counts = [0, 2, 3, 4]
                controller.checkPanel(mode, state: state, health: info, appCount: counts[flags])
                let proState = BatteryState(percent: 100, isCharging: flags == 1, isPluggedIn: flags == 1 || flags == 2,
                    isCharged: flags == 2, isLowPowerMode: flags == 3, timeRemainingMinutes: 759,
                    energyMode: flags == 3 ? .lowPower : (flags == 1 ? .highPower : .automatic), supportsHighPower: true)
                controller.checkPanel(mode, state: proState, health: info, appCount: counts[flags])
                if flags == 0 && mode == .beside {
                    controller.checkEnergyRowScaling(state: state, health: info)
                    controller.checkEnergyRowScaling(state: proState, health: info)
                }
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
    controller.renderAppsPreview(count: 2, dark: true, to: "build/preview-2apps-ru.png")
    controller.renderAppsPreview(count: 3, dark: true, to: "build/preview-3apps-ru.png")
    controller.renderAppsPreview(count: 4, dark: true, to: "build/preview-4apps-ru.png")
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
