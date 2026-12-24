import AppKit
import Foundation
import IOKit
import IOKit.ps
import ServiceManagement
import SwiftUI

// MARK: - Models

enum EnergyMode: Int, CaseIterable, Equatable {
    case automatic = 0
    case lowPower = 1
    case highPower = 2
}

struct BatteryState: Equatable {
    let percent: Int
    let isCharging: Bool
    let isPluggedIn: Bool
    let isCharged: Bool
    let isLowPowerMode: Bool
    let timeRemainingMinutes: Int?
    var energyMode: EnergyMode = .automatic
    var supportsHighPower: Bool = false
    var hasBattery = true
    var percentageText: String { hasBattery ? "\(percent)%" : "—" }
    static let unavailable = BatteryState(percent: 0, isCharging: false, isPluggedIn: false,
        isCharged: false, isLowPowerMode: false, timeRemainingMinutes: nil, hasBattery: false)
}

struct BatteryHealthInfo: Equatable {
    let cycleCount: Int?
    let maxCapacityPercent: String?
    let condition: String?
}

struct TopEnergyApp {
    let name: String
    let cpuPercent: Double
    let icon: NSImage?
    let app: NSRunningApplication?
}

// MARK: - System Readers (Event-driven / On-demand only, background reads)

final class BatteryReader {
    private typealias FeatureAvailableFn = @convention(c) (CFString, CFString) -> DarwinBoolean
    private typealias CopyActivePrefsFn = @convention(c) () -> Unmanaged<CFDictionary>?
    private static let iokitHandle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
    private static let featureAvailableFn: FeatureAvailableFn? = {
        guard let h = iokitHandle, let sym = dlsym(h, "IOPMFeatureIsAvailable") else { return nil }
        return unsafeBitCast(sym, to: FeatureAvailableFn.self)
    }()
    private static let copyActivePrefsFn: CopyActivePrefsFn? = {
        guard let h = iokitHandle, let sym = dlsym(h, "IOPMCopyActivePMPreferences") else { return nil }
        return unsafeBitCast(sym, to: CopyActivePrefsFn.self)
    }()

    static func supportsHighPowerMode(isPluggedIn: Bool) -> Bool {
        guard let fn = featureAvailableFn else { return false }
        let source: CFString = (isPluggedIn ? "AC Power" : "Battery Power") as CFString
        return fn("HighPowerMode" as CFString, source).boolValue
    }

    static func readEnergyMode(isPluggedIn: Bool, supportsHighPower: Bool, fallbackLowPower: Bool) -> EnergyMode {
        if let fn = copyActivePrefsFn,
           let dict = fn()?.takeRetainedValue() as? [String: Any] {
            let sourceKey = isPluggedIn ? "AC Power" : "Battery Power"
            if let section = dict[sourceKey] as? [String: Any],
               let raw = section["LowPowerMode"] as? Int,
               let mode = EnergyMode(rawValue: raw) {
                if mode == .highPower && !supportsHighPower { return fallbackLowPower ? .lowPower : .automatic }
                return mode
            }
        }
        return fallbackLowPower ? .lowPower : .automatic
    }

    static func read() -> BatteryState {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return .unavailable
        }

        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  let type = desc[kIOPSTypeKey as String] as? String,
                  type == kIOPSInternalBatteryType as String else { continue }

            guard let current = desc[kIOPSCurrentCapacityKey as String] as? Int, current >= 0 else { continue }
            let maxCap = max(1, desc[kIOPSMaxCapacityKey as String] as? Int ?? 100)
            let pct = max(0, min(100, Int(round(Double(current) * 100.0 / Double(maxCap)))))

            let powerState = desc[kIOPSPowerSourceStateKey as String] as? String
            let isPlugged = (powerState == kIOPSACPowerValue as String)
            let isCharging = (desc[kIOPSIsChargingKey as String] as? Bool) ?? false
            let isCharged = (desc[kIOPSIsChargedKey as String] as? Bool) ?? (isPlugged && !isCharging && pct >= 100)

            var minutes: Int? = nil
            if isCharging {
                if let t = desc[kIOPSTimeToFullChargeKey as String] as? Int, t > 0, t < 6000 {
                    minutes = t
                } else {
                    minutes = readSmartBatteryMinutes(isCharging: true)
                }
            } else if !isPlugged {
                if let t = desc[kIOPSTimeToEmptyKey as String] as? Int, t > 0, t < 6000 {
                    minutes = t
                } else {
                    let est = IOPSGetTimeRemainingEstimate()
                    if est > 60 && est < 360000 {
                        minutes = Int(est / 60)
                    } else {
                        minutes = readSmartBatteryMinutes(isCharging: false)
                    }
                }
            }

            let highSupported = supportsHighPowerMode(isPluggedIn: isPlugged)
            let energyMode = readEnergyMode(isPluggedIn: isPlugged, supportsHighPower: highSupported, fallbackLowPower: lowPower)

            return BatteryState(percent: pct,
                                isCharging: isCharging,
                                isPluggedIn: isPlugged,
                                isCharged: isCharged,
                                isLowPowerMode: lowPower || energyMode == .lowPower,
                                timeRemainingMinutes: minutes,
                                energyMode: energyMode,
                                supportsHighPower: highSupported)
        }

        return .unavailable
    }

    /// Reads AppleSmartBattery AvgTimeToEmpty / TimeRemaining / AvgTimeToFull
    /// directly via IOKit (the same source Activity Monitor displays, < 0.1 ms).
    private static func readSmartBatteryMinutes(isCharging: Bool) -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var propsRef: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = propsRef?.takeRetainedValue() as? [String: Any] else {
            return nil
        }

        if isCharging {
            if let t = props["AvgTimeToFull"] as? Int, t > 0, t < 6000 { return t }
            if let t = props["TimeRemaining"] as? Int, t > 0, t < 6000 { return t }
        } else {
            if let t = props["AvgTimeToEmpty"] as? Int, t > 0, t < 6000 { return t }
            if let t = props["TimeRemaining"] as? Int, t > 0, t < 6000 { return t }
            if let data = props["BatteryData"] as? [String: Any],
               let t = data["AvgTimeToEmpty"] as? Int, t > 0, t < 6000 {
                return t
            }
        }
        return nil
    }

    /// Reads actual charging power going into the battery in Watts (< 0.1 ms).
    static func readChargingWatts() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var propsRef: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = propsRef?.takeRetainedValue() as? [String: Any] else {
            return nil
        }

        if let telemetry = props["PowerTelemetryData"] as? [String: Any],
           let mw = telemetry["BatteryPower"] as? Int, mw > 100, mw < 300_000 {
            return Double(mw) / 1000.0
        }
        let mv = (props["Voltage"] as? Int) ?? (props["AppleRawBatteryVoltage"] as? Int) ?? 0
        let ma = (props["InstantAmperage"] as? Int) ?? (props["Amperage"] as? Int) ?? 0
        if mv > 0, ma > 0 {
            let watts = (Double(mv) * Double(ma)) / 1_000_000.0
            if watts > 0.1, watts < 300.0 { return watts }
        }
        return nil
    }
}

// Only used for read-only, noninteractive helpers. Drain the pipe while
// the child runs so ps output larger than a pipe buffer cannot stall it.
private enum BatteryProbe {
    static func output(_ path: String, _ arguments: [String], timeout: Double) -> Data? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        try? pipe.fileHandleForWriting.close()
        let deadline = DispatchWorkItem { [weak process] in
            if let process, process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        let output = try? pipe.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        return output
    }
}

final class BatteryHealthReader {
    private static var cached = BatteryHealthInfo(cycleCount: nil, maxCapacityPercent: nil, condition: nil)
    private static var nextRefresh: TimeInterval = 0
    private static var inFlight = false
    private static var listener: ((BatteryHealthInfo) -> Void)?

    // All cache access happens on main. A reopen replaces the waiting client.
    static func readCached(onUpdate: @escaping (BatteryHealthInfo) -> Void) -> BatteryHealthInfo {
        dispatchPrecondition(condition: .onQueue(.main))
        guard ProcessInfo.processInfo.systemUptime >= nextRefresh else { return cached }
        listener = onUpdate
        if !inFlight {
            inFlight = true
            DispatchQueue.global(qos: .utility).async {
                let fresh = fetchNow()
                DispatchQueue.main.async {
                    inFlight = false
                    let ok = fresh.cycleCount != nil || fresh.maxCapacityPercent != nil || fresh.condition != nil
                    if ok { cached = fresh }
                    nextRefresh = ProcessInfo.processInfo.systemUptime + (ok ? 600 : 15)
                    let notify = listener
                    listener = nil
                    notify?(cached)
                }
            }
        }
        return cached
    }

    private static func fetchNow() -> BatteryHealthInfo {
        if let data = BatteryProbe.output("/usr/sbin/system_profiler", ["SPPowerDataType", "-json"], timeout: 8) {
            if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = root["SPPowerDataType"] as? [[String: Any]] {
                for item in list {
                    if let health = item["sppower_battery_health_info"] as? [String: Any] {
                        let cycles = (health["sppower_battery_cycle_count"] as? Int) ?? (health["sppower_battery_cycle_count"] as? String).flatMap(Int.init)
                        let rawMax = (health["sppower_battery_health_maximum_capacity"] as? String)?
                            .replacingOccurrences(of: "\u{00A0}", with: "")
                            .replacingOccurrences(of: " ", with: "")
                        let rawCond = health["sppower_battery_health"] as? String
                        let cond: String?
                        switch rawCond {
                        case "Good", "Normal": cond = L.text("normal")
                        case "Fair": cond = L.text("fair")
                        case "Poor", "Check Battery", "Service Recommended": cond = L.text("service")
                        default: cond = nil
                        }
                        return BatteryHealthInfo(cycleCount: cycles, maxCapacityPercent: rawMax, condition: cond)
                    }
                }
            }
        }
        return BatteryHealthInfo(cycleCount: nil, maxCapacityPercent: nil, condition: nil)
    }
}

struct EnergyRowMetrics: Equatable {
    let headerSpacing: CGFloat
    let rowHeight: CGFloat
    let rowSpacing: CGFloat
    let bottomSpacing: CGFloat
    let iconSize: CGFloat
    let nameFontSize: CGFloat
    let valueFontSize: CGFloat
    let cornerRadius: CGFloat
    let iconTextGap: CGFloat

    static func forCount(_ count: Int) -> EnergyRowMetrics {
        switch count {
        case ...2:
            // 2 rows: 5 + 28 + 2 + 28 + 9 = 72 pt
            return EnergyRowMetrics(
                headerSpacing: 5, rowHeight: 28, rowSpacing: 2, bottomSpacing: 9,
                iconSize: 18, nameFontSize: 13.0, valueFontSize: 12.0,
                cornerRadius: 8, iconTextGap: 8
            )
        case 3:
            // 3 rows: 4 + 20 + 1 + 20 + 1 + 20 + 6 = 72 pt
            return EnergyRowMetrics(
                headerSpacing: 4, rowHeight: 20, rowSpacing: 1, bottomSpacing: 6,
                iconSize: 15, nameFontSize: 12.0, valueFontSize: 11.0,
                cornerRadius: 6, iconTextGap: 7
            )
        default:
            // 4 rows: 3 + 16*4 + 0*3 + 5 = 72 pt
            return EnergyRowMetrics(
                headerSpacing: 3, rowHeight: 16, rowSpacing: 0, bottomSpacing: 5,
                iconSize: 12, nameFontSize: 10.5, valueFontSize: 10.0,
                cornerRadius: 5, iconTextGap: 6
            )
        }
    }
}

final class EnergyAppsReader {
    struct Candidate: Equatable {
        let pid: pid_t
        let name: String
        let bundleIdentifier: String?
        let cpu: Double
        let rss: Int
        let isActive: Bool
    }

    private struct Sample {
        let pid: pid_t
        let cpu: Double
        let rss: Int
        let command: String
    }

    static let minimumCount = 2
    static let maximumCount = 4
    static let significantCPUThreshold = 2.0

    private static var waiting: (([TopEnergyApp]) -> Void)?
    private static var loading = false
    static func load(_ completion: @escaping ([TopEnergyApp]) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        waiting = completion
        guard !loading else { return }
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let raw = BatteryProbe.output("/bin/ps", ["-axo", "pid=,pcpu=,rss=,comm="], timeout: 3)
            let samples = raw.map { parse(String(decoding: $0, as: UTF8.self)) } ?? []
            DispatchQueue.main.async {
                loading = false
                let notify = waiting
                waiting = nil
                notify?(topApps(samples))
            }
        }
    }

    private static func parse(_ text: String) -> [Sample] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard parts.count == 4, let pid = pid_t(parts[0]), pid > 0,
                  let cpu = Double(parts[1].replacingOccurrences(of: ",", with: ".")),
                  cpu.isFinite, cpu >= 0, cpu < 1_000_000,
                  let rss = Int(parts[2]), rss >= 0 else { return nil }
            return Sample(pid: pid, cpu: cpu, rss: rss, command: String(parts[3]).trimmingCharacters(in: .whitespaces))
        }
    }

    static func rankAndSelect(_ candidates: [Candidate],
                              minimum: Int = minimumCount,
                              limit: Int = maximumCount,
                              threshold: Double = significantCPUThreshold) -> [Candidate] {
        let sorted = candidates.sorted { lhs, rhs in
            if abs(lhs.cpu - rhs.cpu) > 0.0001 { return lhs.cpu > rhs.cpu }
            let lhsFinder = lhs.bundleIdentifier == "com.apple.finder"
            let rhsFinder = rhs.bundleIdentifier == "com.apple.finder"
            if lhsFinder != rhsFinder { return !lhsFinder }
            if lhs.rss != rhs.rss { return lhs.rss > rhs.rss }
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            return lhs.pid < rhs.pid
        }
        let significant = sorted.prefix(limit).filter { $0.cpu >= threshold }.count
        let target = min(sorted.count, max(minimum, min(limit, significant)))
        return Array(sorted.prefix(target))
    }

    private static func collectCandidates(for apps: [NSRunningApplication],
                                          samples: [Sample]) -> [(candidate: Candidate, app: NSRunningApplication)] {
        var bundleToApp: [String: NSRunningApplication] = [:]
        var pidToApp: [pid_t: NSRunningApplication] = [:]
        var totals: [pid_t: (cpu: Double, rss: Int, app: NSRunningApplication)] = [:]

        for app in apps {
            guard app.bundleIdentifier != Bundle.main.bundleIdentifier,
                  let name = app.localizedName, !name.isEmpty else { continue }
            pidToApp[app.processIdentifier] = app
            totals[app.processIdentifier] = (0, 0, app)
            if let url = app.bundleURL {
                bundleToApp[url.path] = app
                bundleToApp[url.standardizedFileURL.path] = app
            }
        }

        for sample in samples {
            let (pid, cpu, rss, comm) = (sample.pid, sample.cpu, sample.rss, sample.command)
            var owner: NSRunningApplication? = pidToApp[pid]
            if owner == nil, let range = comm.range(of: ".app/") {
                let candidateBundle = String(comm[..<range.lowerBound]) + ".app"
                owner = bundleToApp[candidateBundle]
                if owner == nil {
                    for (bundlePath, app) in bundleToApp where comm.hasPrefix(bundlePath + "/") {
                        owner = app
                        break
                    }
                }
            }
            guard let app = owner, let existing = totals[app.processIdentifier] else { continue }
            totals[app.processIdentifier] = (existing.cpu + cpu, existing.rss + rss, app)
        }

        return totals.values.map { entry in
            let c = Candidate(
                pid: entry.app.processIdentifier,
                name: entry.app.localizedName ?? "App",
                bundleIdentifier: entry.app.bundleIdentifier,
                cpu: entry.cpu,
                rss: entry.rss,
                isActive: entry.app.isActive
            )
            return (c, entry.app)
        }
    }

    private static func isTopLevelFallbackApp(_ app: NSRunningApplication, userAppsDir: String) -> Bool {
        guard app.activationPolicy == .accessory,
              !app.isTerminated,
              app.bundleIdentifier != Bundle.main.bundleIdentifier,
              let name = app.localizedName, !name.isEmpty,
              let url = app.bundleURL?.standardizedFileURL,
              url.pathExtension == "app" else { return false }
        let path = url.path
        guard path.hasPrefix("/Applications/")
            || path.hasPrefix(userAppsDir)
            || path.hasPrefix("/System/Applications/") else { return false }
        return !String(path.dropLast(4)).contains(".app/")
    }

    private static func topApps(_ samples: [Sample], limit: Int = maximumCount) -> [TopEnergyApp] {
        let allRunning = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        let regularApps = allRunning.filter { $0.activationPolicy == .regular }
        let regularEntries = collectCandidates(for: regularApps, samples: samples)
        var appByPID: [pid_t: NSRunningApplication] = [:]
        for item in regularEntries { appByPID[item.candidate.pid] = item.app }

        var chosen = rankAndSelect(regularEntries.map(\.candidate), minimum: minimumCount, limit: limit)

        if chosen.count < minimumCount {
            let userAppsDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path + "/"
            let fallbackApps = allRunning.filter { isTopLevelFallbackApp($0, userAppsDir: userAppsDir) }
            let fallbackEntries = collectCandidates(for: fallbackApps, samples: samples)
            for item in fallbackEntries { appByPID[item.candidate.pid] = item.app }
            let existingPIDs = Set(chosen.map(\.pid))
            let extraNeeded = minimumCount - chosen.count
            let extras = rankAndSelect(
                fallbackEntries.map(\.candidate).filter { !existingPIDs.contains($0.pid) },
                minimum: extraNeeded,
                limit: extraNeeded,
                threshold: .infinity
            )
            chosen = rankAndSelect(chosen + extras, minimum: minimumCount, limit: limit)
        }

        return chosen.map { entry in
            let runningApp = appByPID[entry.pid]
            var icon: NSImage? = nil
            if let src = runningApp?.icon?.copy() as? NSImage {
                src.size = NSSize(width: 32, height: 32)
                icon = src
            }
            return TopEnergyApp(
                name: entry.name,
                cpuPercent: entry.cpu,
                icon: icon,
                app: runningApp
            )
        }
    }
}

// MARK: - Low Power Mode Controller

final class LowPowerController {
    static func setEnabled(_ enable: Bool, completion: @escaping (Bool) -> Void) {
        apply(scope: "-a", key: "lowpowermode", value: enable ? "1" : "0", completion: completion)
    }

    static func setMode(_ mode: EnergyMode, isPluggedIn: Bool, completion: @escaping (Bool) -> Void) {
        let scope = isPluggedIn ? "-c" : "-b"
        apply(scope: scope, key: "powermode", value: String(mode.rawValue), completion: completion)
    }

    private static func apply(scope: String, key: String, value: String, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            if runPasswordless(scope: scope, key: key, val: value) {
                DispatchQueue.main.async { completion(true) }
                return
            }
            let ok = runWithAdminPrompt(scope: scope, key: key, val: value)
            DispatchQueue.main.async { completion(ok) }
        }
    }

    private static func runPasswordless(scope: String, key: String, val: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/usr/bin/pmset", scope, key, val]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func runWithAdminPrompt(scope: String, key: String, val: String) -> Bool {
        // Request only the current change. Never install a persistent sudo rule.
        let shellCmd = "/usr/bin/pmset \(scope) \(key) \(val)"
        let escaped = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }
}

// MARK: - Menu Bar Icon Renderer (iOS 27 Solid Pill Style)

final class JouleletRenderer {
    static let batteryWidth: CGFloat = 25.5
    static let barHeight: CGFloat = 14.0
    static let menuBarHeight: CGFloat = 22.0
    static let menuBarHorizontalPadding: CGFloat = 4.0
    private static let insideFont2: NSFont = {
        let base = NSFont.systemFont(ofSize: 9.3, weight: .bold)
        return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 9.3) } ?? base
    }()
    private static let insideFont3: NSFont = {
        let base = NSFont.systemFont(ofSize: 8.3, weight: .bold)
        return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 8.3) } ?? base
    }()

    private static func hasAccentFill(for state: BatteryState) -> Bool {
        state.isCharging
            || state.isPluggedIn
            || state.isLowPowerMode
            || state.percent <= 20
    }

    private static func renderBitmapImage(size: NSSize, isTemplate: Bool, appearance: NSAppearance?, menuBarHitFill: Bool = false, draw: (CGContext) -> Void) -> NSImage {
        let padX: CGFloat = menuBarHitFill ? menuBarHorizontalPadding : 0.0
        let padY: CGFloat = menuBarHitFill ? round((menuBarHeight - size.height) / 2.0 * 2.0) / 2.0 : 0.0
        let canvas = menuBarHitFill
            ? NSSize(width: ceil((size.width + padX * 2.0) * 2.0) / 2.0, height: menuBarHeight)
            : size
        let image = NSImage(size: canvas)
        for scale in [1, 2] {
            let pw = max(1, Int(ceil(canvas.width * CGFloat(scale))))
            let ph = max(1, Int(ceil(canvas.height * CGFloat(scale))))
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pw,
                pixelsHigh: ph,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else { continue }
            rep.size = canvas
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                let cg = ctx.cgContext
                cg.setAllowsAntialiasing(true)
                cg.setShouldAntialias(true)
                cg.setShouldSmoothFonts(true)
                cg.saveGState()
                if padX != 0 || padY != 0 {
                    cg.translateBy(x: padX, y: padY)
                }
                if let appearance {
                    appearance.performAsCurrentDrawingAppearance { draw(cg) }
                } else {
                    draw(cg)
                }
                cg.restoreGState()
                if menuBarHitFill {
                    // Imperceptible 1/255 alpha backing keeps every pixel inside the status item
                    // opaque to WindowServer hit-testing during Command-drag.
                    cg.saveGState()
                    cg.setBlendMode(.destinationOver)
                    cg.setFillColor(NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1.0 / 255.0).cgColor)
                    cg.fill(CGRect(origin: .zero, size: canvas))
                    cg.restoreGState()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            image.addRepresentation(rep)
        }
        image.isTemplate = isTemplate
        return image
    }

    static func icon(for state: BatteryState, appearance: NSAppearance? = nil, inside: Bool = false, menuBarHitFill: Bool = false) -> NSImage {
        let usesAccentFill = hasAccentFill(for: state)
        let extra: CGFloat = inside && (state.isCharging || state.isPluggedIn) ? 10 : 0
        let size = NSSize(width: batteryWidth + extra, height: barHeight)
        return renderBitmapImage(size: size, isTemplate: !usesAccentFill, appearance: appearance, menuBarHitFill: menuBarHitFill) { cg in
            drawBattery(in: cg, originX: 0.0, state: state, usesAccentFill: usesAccentFill, inside: inside)
        }
    }

    static func statusBarImage(for state: BatteryState, mode: PercentageMode, appearance: NSAppearance? = nil, menuBarHitFill: Bool = false) -> NSImage {
        if !state.hasBattery, let unknown = NSImage(systemSymbolName: "battery.0percent", accessibilityDescription: L.text("noBattery")) {
            let size = NSSize(width: batteryWidth, height: barHeight)
            if !menuBarHitFill {
                unknown.size = size
                unknown.isTemplate = true
                return unknown
            }
            return renderBitmapImage(size: size, isTemplate: true, appearance: appearance, menuBarHitFill: true) { _ in
                unknown.draw(in: NSRect(origin: .zero, size: size))
            }
        }
        if mode != .beside { return icon(for: state, appearance: appearance, inside: mode == .inside, menuBarHitFill: menuBarHitFill) }

        let usesAccentFill = hasAccentFill(for: state)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .medium)
        let pctStr = state.percentageText
        let measureAttr = NSAttributedString(string: pctStr, attributes: [.font: font])
        let ctLine = CTLineCreateWithAttributedString(measureAttr)
        let inkBounds = CTLineGetBoundsWithOptions(ctLine, [.useGlyphPathBounds])
        let leftBearing = max(0.0, floor(inkBounds.minX * 2.0) / 2.0)
        let inkW = ceil(inkBounds.width * 2.0) / 2.0
        let innerGap: CGFloat = 4.0
        let totalW = ceil((inkW + innerGap + batteryWidth + 0.5) * 2.0) / 2.0
        let size = NSSize(width: totalW, height: barHeight)

        return renderBitmapImage(size: size, isTemplate: !usesAccentFill, appearance: appearance, menuBarHitFill: menuBarHitFill) { cg in
            let textColor: NSColor = usesAccentFill ? NSColor.labelColor : NSColor.black
            let attr = NSAttributedString(string: pctStr, attributes: [
                .font: font,
                .foregroundColor: textColor,
            ])
            // Exact vertical center: baseline = textY - descender, capMid = baseline + capHeight/2 == 7.0
            let textY = round((barHeight / 2.0 + font.descender - font.capHeight / 2.0) * 2.0) / 2.0
            attr.draw(at: NSPoint(x: -leftBearing, y: textY))
            drawBattery(in: cg, originX: inkW + innerGap, state: state, usesAccentFill: usesAccentFill)
        }
    }

    private static func drawBattery(in cg: CGContext, originX: CGFloat, state: BatteryState, usesAccentFill: Bool, inside: Bool = false) {
        let bodyRect = CGRect(x: originX, y: 1.0, width: 23.0, height: 12.0)
        // Smooth Apple continuous squircle (4.2 pt balances organic smoothness with crisp Retina edges)
        let cornerRadius: CGFloat = 4.2

        let baseColor: NSColor = usesAccentFill
            ? NSColor.labelColor.withAlphaComponent(inside ? 0.7 : 0.42)
            : NSColor.black.withAlphaComponent(inside ? 0.67 : 0.44)
        let nubColor: NSColor = usesAccentFill
            ? NSColor.labelColor.withAlphaComponent(0.54)
            : NSColor.black.withAlphaComponent(0.54)

        let bodyCGPath = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .path(in: bodyRect)
            .cgPath

        let fraction = CGFloat(max(0, min(100, state.percent))) / 100.0
        let fillWidth = round(bodyRect.width * fraction * 2.0) / 2.0

        let fillColor: NSColor
        if state.isLowPowerMode {
            fillColor = NSColor(srgbRed: 0.98, green: 0.76, blue: 0.14, alpha: 1.0)
        } else if state.isCharging || state.isPluggedIn {
            fillColor = NSColor.systemGreen
        } else if state.percent <= 20 {
            fillColor = NSColor.systemRed
        } else {
            fillColor = usesAccentFill ? NSColor.labelColor : NSColor.black
        }

        // Single-pass clipped fill: avoids double-antialiasing soft fringe along curved corners
        cg.saveGState()
        cg.addPath(bodyCGPath)
        cg.clip()
        if fillWidth > 0 {
            cg.setFillColor(fillColor.cgColor)
            cg.fill(CGRect(x: bodyRect.minX, y: bodyRect.minY, width: fillWidth, height: bodyRect.height))
        }
        let emptyWidth = bodyRect.width - fillWidth
        if emptyWidth > 0 {
            cg.setFillColor(baseColor.cgColor)
            cg.fill(CGRect(x: bodyRect.minX + fillWidth, y: bodyRect.minY, width: emptyWidth, height: bodyRect.height))
        }
        cg.restoreGState()

        // Crisp, smoothly curved right-side terminal nub (1.5 pt wide x 4.0 pt tall, 1.0 pt gap)
        let nubX = bodyRect.maxX + 1.0
        let nubHalfH: CGFloat = 2.0
        let nubW: CGFloat = 1.5
        let nubPath = CGMutablePath()
        nubPath.move(to: CGPoint(x: nubX, y: bodyRect.midY - nubHalfH))
        nubPath.addCurve(
            to: CGPoint(x: nubX + nubW, y: bodyRect.midY),
            control1: CGPoint(x: nubX + nubW * 0.65, y: bodyRect.midY - nubHalfH),
            control2: CGPoint(x: nubX + nubW, y: bodyRect.midY - nubHalfH * 0.55)
        )
        nubPath.addCurve(
            to: CGPoint(x: nubX, y: bodyRect.midY + nubHalfH),
            control1: CGPoint(x: nubX + nubW, y: bodyRect.midY + nubHalfH * 0.55),
            control2: CGPoint(x: nubX + nubW * 0.65, y: bodyRect.midY + nubHalfH)
        )
        nubPath.closeSubpath()
        cg.setFillColor(nubColor.cgColor)
        cg.addPath(nubPath)
        cg.fillPath()

        if inside {
            let font = state.percent == 100 ? insideFont3 : insideFont2
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(state.percent),
                attributes: [.font: font, .kern: -0.2, .foregroundColor: NSColor.black]))
            let ink = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
            cg.saveGState()
            cg.setBlendMode(.destinationOut)
            cg.textMatrix = .identity
            let tx = round((bodyRect.midX - ink.midX) * 2.0) / 2.0
            let ty = round((bodyRect.midY - ink.midY) * 2.0) / 2.0
            cg.textPosition = CGPoint(x: tx, y: ty)
            CTLineDraw(line, cg)
            cg.restoreGState()
        }

        if state.isCharging || state.isPluggedIn {
            let cx = inside ? bodyRect.maxX + 8 : bodyRect.midX
            let cy = bodyRect.midY

            let bolt = CGMutablePath()
            bolt.move(to: CGPoint(x: cx + 0.8, y: cy + 5.2))
            bolt.addLine(to: CGPoint(x: cx - 3.0, y: cy - 0.3))
            bolt.addLine(to: CGPoint(x: cx + 0.1, y: cy - 0.3))
            bolt.addLine(to: CGPoint(x: cx - 0.8, y: cy - 5.2))
            bolt.addLine(to: CGPoint(x: cx + 3.0, y: cy + 0.3))
            bolt.addLine(to: CGPoint(x: cx - 0.1, y: cy + 0.3))
            bolt.closeSubpath()

            cg.saveGState()
            cg.setBlendMode(.clear)
            cg.setLineWidth(2.0)
            cg.setLineJoin(.round)
            cg.addPath(bolt)
            cg.strokePath()
            cg.restoreGState()

            let boltColor: NSColor = usesAccentFill ? NSColor.labelColor : NSColor.black
            cg.setFillColor(boltColor.cgColor)
            cg.addPath(bolt)
            cg.fillPath()
        }
    }
}

// MARK: - Control Center Liquid Glass Panel UI

final class MenuActionProxy: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke(_ sender: Any?) { handler() }
}

final class InteractiveHoverRow: NSView {
    private var trackingArea: NSTrackingArea?
    private var hovered = false
    private var pressed = false
    private var pendingSingleClick: DispatchWorkItem?
    var onClick: (() -> Void)?
    var onDoubleClick: ((NSEvent) -> Void)?
    var onRightClick: ((NSEvent) -> Void)?
    var cornerRadius: CGFloat = 10 {
        didSet { layer?.cornerRadius = cornerRadius }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        if #available(macOS 10.15, *) {
            layer?.cornerCurve = .continuous
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        pendingSingleClick?.cancel()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .button }

    override func accessibilityLabel() -> String? {
        subviews.compactMap { ($0 as? NSTextField)?.stringValue }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        if let ta = trackingArea { addTrackingArea(ta) }
    }

    private func updateFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let alpha: CGFloat = pressed ? 0.15 : (hovered ? 0.09 : 0.0)
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateFill()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        pressed = false
        updateFill()
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        updateFill()
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = pressed
        pressed = false
        updateFill()
        let p = convert(event.locationInWindow, from: nil)
        guard wasPressed && bounds.contains(p) else { return }

        if let dbl = onDoubleClick {
            if event.clickCount >= 2 {
                pendingSingleClick?.cancel()
                pendingSingleClick = nil
                dbl(event)
            } else {
                pendingSingleClick?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingSingleClick = nil
                    guard self.window?.isVisible == true else { return }
                    self.onClick?()
                }
                pendingSingleClick = work
                DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
            }
        } else {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if let rc = onRightClick {
            pendingSingleClick?.cancel()
            pendingSingleClick = nil
            rc(event)
        } else {
            super.rightMouseDown(with: event)
        }
    }
}

final class EnergyModeBadgeView: NSView {
    let mode: EnergyMode
    var isOn: Bool = false {
        didSet { needsDisplay = true }
    }

    init(mode: EnergyMode, frame frameRect: NSRect = NSRect(x: 0, y: 0, width: 30, height: 30)) {
        self.mode = mode
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 30, height: 30) }

    override func draw(_ dirtyRect: NSRect) {
        let circlePath = NSBezierPath(ovalIn: bounds)
        if isOn {
            let activeColor: NSColor = mode == .lowPower
                ? NSColor(srgbRed: 1.0, green: 0.80, blue: 0.04, alpha: 1.0)
                : NSColor.systemBlue
            activeColor.setFill()
        } else {
            NSColor.labelColor.withAlphaComponent(0.14).setFill()
        }
        circlePath.fill()

        // Crisp mini horizontal battery glyph inside circle (matches macOS Control Center)
        let bw: CGFloat = 15.0
        let bh: CGFloat = 8.5
        let bx = round((bounds.width - (bw + 2.2)) / 2.0)
        let by = round((bounds.height - bh) / 2.0)
        let bodyRect = NSRect(x: bx, y: by, width: bw, height: bh)

        let glyphColor: NSColor = isOn
            ? NSColor.white
            : NSColor.labelColor.withAlphaComponent(0.68)

        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)

        let bodyCGPath = RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .path(in: bodyRect)
            .cgPath
        cg.setStrokeColor(glyphColor.cgColor)
        cg.setLineWidth(1.2)
        cg.addPath(bodyCGPath)
        cg.strokePath()

        cg.setFillColor(glyphColor.cgColor)
        switch mode {
        case .automatic:
            let barRect = NSRect(x: bodyRect.minX + 2.0, y: bodyRect.minY + 2.0, width: bodyRect.width - 4.0, height: bodyRect.height - 4.0)
            let barPath = RoundedRectangle(cornerRadius: 1.0, style: .continuous).path(in: barRect).cgPath
            cg.addPath(barPath)
            cg.fillPath()
        case .lowPower:
            let barRect = NSRect(x: bodyRect.minX + 2.0, y: bodyRect.minY + 2.0, width: 4.5, height: bodyRect.height - 4.0)
            let barPath = RoundedRectangle(cornerRadius: 0.9, style: .continuous).path(in: barRect).cgPath
            cg.addPath(barPath)
            cg.fillPath()
        case .highPower:
            // Three crisp right-pointing triangles matching Apple High Power Mode icon
            let innerW = bodyRect.width - 4.4
            let step = innerW / 3.0
            let triW: CGFloat = 3.1
            let halfH: CGFloat = 2.05
            let midY = bodyRect.midY
            for i in 0..<3 {
                let leftX = bodyRect.minX + 2.4 + CGFloat(i) * step
                let tri = CGMutablePath()
                tri.move(to: CGPoint(x: leftX, y: midY - halfH))
                tri.addLine(to: CGPoint(x: leftX + triW, y: midY))
                tri.addLine(to: CGPoint(x: leftX, y: midY + halfH))
                tri.closeSubpath()
                cg.addPath(tri)
                cg.fillPath()
            }
        }

        // Terminal nub
        let nubRect = NSRect(x: bodyRect.maxX + 1.0, y: bodyRect.midY - 1.5, width: 1.3, height: 3.0)
        let nubPath = NSBezierPath(roundedRect: nubRect, xRadius: 0.6, yRadius: 0.6)
        glyphColor.setFill()
        nubPath.fill()
    }
}

final class SeparatorView: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 1.0) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.16).setFill()
        NSBezierPath.fill(bounds)
    }
}

enum LaunchAtLogin {
    private static let initializedKey = "launchAtLoginInitialized"

    static var isEnabled: Bool {
        #if UI_TESTS
        return false
        #else
        return SMAppService.mainApp.status == .enabled
        #endif
    }

    static func enableByDefaultIfNeeded() {
        #if !UI_TESTS
        guard !UserDefaults.standard.bool(forKey: initializedKey) else { return }
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        let path = bundleURL.path
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path + "/"
        guard bundleURL.pathExtension == "app",
              path.hasPrefix("/Applications/") || path.hasPrefix(userApps) else { return }
        UserDefaults.standard.set(true, forKey: initializedKey)
        if SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
        #endif
    }

    @discardableResult
    static func setEnabled(_ enable: Bool) -> Bool {
        #if UI_TESTS
        return enable
        #else
        UserDefaults.standard.set(true, forKey: initializedKey)
        do {
            if enable {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
        } catch {
            if enable && SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
        return SMAppService.mainApp.status == .enabled
        #endif
    }
}

final class LaunchAtLoginButton: NSView {
    private var trackingArea: NSTrackingArea?
    private var systemColorsObserver: NSObjectProtocol?
    private var hovered = false
    private var pressed = false
    var isOn: Bool = false {
        didSet {
            needsDisplay = true
            setAccessibilityValue(isOn ? 1 : 0)
        }
    }
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect = NSRect(x: 0, y: 0, width: 28, height: 28)) {
        super.init(frame: frameRect)
        wantsLayer = true
        systemColorsObserver = NotificationCenter.default.addObserver(
            forName: NSColor.systemColorsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.needsDisplay = true
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let observer = systemColorsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 28, height: 28) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        if let ta = trackingArea { addTrackingArea(ta) }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        pressed = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = pressed
        pressed = false
        needsDisplay = true
        let p = convert(event.locationInWindow, from: nil)
        guard wasPressed && bounds.contains(p) else { return }
        onClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)

        if isOn {
            let alpha: CGFloat = pressed ? 0.80 : (hovered ? 0.90 : 1.0)
            NSColor.controlAccentColor.withAlphaComponent(alpha).setFill()
        } else {
            let alpha: CGFloat = pressed ? 0.26 : (hovered ? 0.19 : 0.11)
            NSColor.labelColor.withAlphaComponent(alpha).setFill()
        }
        NSBezierPath(ovalIn: bounds).fill()

        let glyphColor: NSColor = isOn
            ? NSColor.white
            : NSColor.labelColor.withAlphaComponent(pressed ? 1.0 : (hovered ? 0.96 : 0.78))

        // Crisp clockwise circular launch arrow stroke-matched to PowerQuitButton
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius: CGFloat = 4.9
        let startAngle: CGFloat = -16.0 * .pi / 180.0
        let endAngle: CGFloat = 46.0 * .pi / 180.0

        cg.setStrokeColor(glyphColor.cgColor)
        cg.setLineWidth(1.9)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        let arc = CGMutablePath()
        arc.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        cg.addPath(arc)
        cg.strokePath()

        let tip = CGPoint(x: center.x + radius * cos(endAngle), y: center.y + radius * sin(endAngle))
        let arrow = CGMutablePath()
        arrow.move(to: CGPoint(x: tip.x - 3.2, y: tip.y - 0.1))
        arrow.addLine(to: tip)
        arrow.addLine(to: CGPoint(x: tip.x - 0.1, y: tip.y + 3.2))
        cg.addPath(arrow)
        cg.strokePath()
    }
}

final class PowerQuitButton: NSView {
    private var trackingArea: NSTrackingArea?
    private var hovered = false
    private var pressed = false
    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect = NSRect(x: 0, y: 0, width: 28, height: 28)) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 28, height: 28) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        if let ta = trackingArea { addTrackingArea(ta) }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        pressed = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = pressed
        pressed = false
        needsDisplay = true
        let p = convert(event.locationInWindow, from: nil)
        guard wasPressed && bounds.contains(p) else { return }
        onClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)

        let bgAlpha: CGFloat = pressed ? 0.26 : (hovered ? 0.19 : 0.11)
        NSColor.labelColor.withAlphaComponent(bgAlpha).setFill()
        NSBezierPath(ovalIn: bounds).fill()

        let glyphAlpha: CGFloat = pressed ? 1.0 : (hovered ? 0.96 : 0.78)
        let glyphColor = NSColor.labelColor.withAlphaComponent(glyphAlpha)

        // Crisp rounded-cap power icon matching macOS Control Center aesthetics
        let center = CGPoint(x: bounds.midX, y: bounds.midY - 0.5)
        let radius: CGFloat = 5.0
        let startAngle: CGFloat = (90.0 + 38.0) * .pi / 180.0
        let endAngle: CGFloat = (90.0 - 38.0) * .pi / 180.0

        cg.setStrokeColor(glyphColor.cgColor)
        cg.setLineWidth(2.0)
        cg.setLineCap(.round)

        let arc = CGMutablePath()
        arc.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        cg.addPath(arc)
        cg.strokePath()

        let stem = CGMutablePath()
        stem.move(to: CGPoint(x: center.x, y: center.y + 1.0))
        stem.addLine(to: CGPoint(x: center.x, y: center.y + radius + 1.3))
        cg.addPath(stem)
        cg.strokePath()
    }
}

final class PanelShadowContainerView: NSView {
    // Keep the entire rounded blur inside the transparent window. Four blur
    // radii plus the vertical offset leave no visible alpha at its edges.
    static let blur: CGFloat = 8
    static let drop: CGFloat = 4
    static let padding = blur * 4 + drop
    private let shadowPad = PanelShadowContainerView.padding

    static func windowFrame(for card: NSRect) -> NSRect {
        card.insetBy(dx: -padding, dy: -padding)
    }

    let cornerRadius: CGFloat
    let cardView: NSView
    private let shadowHostLayer = CALayer()
    private let shadowCastLayer = CALayer()
    private let shadowCutoutMask = CAShapeLayer()
    var onOutsideClick: (() -> Void)?

    init(cardView: NSView, cardSize: NSSize, cornerRadius: CGFloat = 16.0) {
        self.cardView = cardView
        self.cornerRadius = cornerRadius
        let total = NSSize(width: cardSize.width + shadowPad * 2, height: cardSize.height + shadowPad * 2)
        super.init(frame: NSRect(origin: .zero, size: total))

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        // Soft curved elevation shadow strictly OUTSIDE the rounded glass card (zero black corner bleed)
        shadowCutoutMask.fillRule = .evenOdd
        shadowHostLayer.mask = shadowCutoutMask
        shadowCastLayer.shadowColor = NSColor.black.cgColor
        shadowCastLayer.shadowOpacity = 0.22
        shadowCastLayer.shadowRadius = Self.blur
        shadowCastLayer.shadowOffset = CGSize(width: 0, height: -Self.drop)
        shadowHostLayer.addSublayer(shadowCastLayer)
        layer?.addSublayer(shadowHostLayer)

        cardView.frame = NSRect(x: shadowPad, y: shadowPad, width: cardSize.width, height: cardSize.height)
        cardView.autoresizingMask = []
        addSubview(cardView)
        updateShadowPaths()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let cardRect = NSRect(x: shadowPad, y: shadowPad,
                              width: max(0, bounds.width - shadowPad * 2),
                              height: max(0, bounds.height - shadowPad * 2))
        cardView.frame = cardRect
        updateShadowPaths()
    }

    private func updateShadowPaths() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cardRect = cardView.frame
        shadowHostLayer.frame = bounds
        shadowCastLayer.frame = bounds

        let cardPath = CGPath(roundedRect: cardRect,
                              cornerWidth: cornerRadius,
                              cornerHeight: cornerRadius,
                              transform: nil)
        shadowCastLayer.shadowPath = cardPath

        let cutout = CGMutablePath()
        cutout.addRect(bounds)
        cutout.addPath(cardPath)
        shadowCutoutMask.frame = bounds
        shadowCutoutMask.path = cutout
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard cardView.frame.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if !cardView.frame.contains(p) {
            onOutsideClick?()
            return
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if !cardView.frame.contains(p) {
            onOutsideClick?()
            return
        }
        super.rightMouseDown(with: event)
    }
}

final class BatteryPanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

enum MenuMotion {
    static let duration: TimeInterval = 0
    static func remaining(since start: TimeInterval, now: TimeInterval, reduced: Bool) -> TimeInterval {
        reduced ? 0 : max(0, duration - max(0, now - start))
    }
}

final class BatteryPanelController {
    private weak var panelStack: NSStackView?
    private var showingWeek = false
    private let panel: BatteryPanelWindow
    private var globalMonitor: Any?
    private var localKeyMonitor: Any?
    private var isVisible = false
    private var isPanelPresented = false
    private var pendingShowFallback: DispatchWorkItem?
    private var visibilityToken: Int = 0
    private var isShowingContextMenu = false
    private let panelWidth: CGFloat = 336
    private let minWeekHeight: CGFloat = 340
    private var minStackHeight: CGFloat { 39 + minWeekHeight }
    private var minCardHeight: CGFloat { minStackHeight + 26 }
    private var cardScreenFrame: NSRect = .zero

    var onToggleLowPower: (() -> Void)?
    var onSelectEnergyMode: ((EnergyMode) -> Void)?
    var onModeChange: ((PercentageMode) -> Void)?
    var onToggleLaunchAtLogin: ((Bool) -> Bool)?
    var readLaunchAtLogin: (() -> Bool)?
    var onOpenActivityMonitor: (() -> Void)?
    var onOpenBatterySettings: (() -> Void)?
    var onQuit: (() -> Void)?
    var onActivateApp: ((NSRunningApplication) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?
    var usesSystemMenuTracking = false

    private weak var pctLabel: NSTextField?
    private weak var sourceLabel: NSTextField?
    private weak var metaLabel: NSTextField?
    private weak var launchButton: LaunchAtLoginButton?
    private var energyBadges: [EnergyModeBadgeView] = []
    private var lastState: BatteryState?
    private var lastHealth: BatteryHealthInfo?
    private var energyRows: [TopEnergyApp]?
    private var energyUpdated: TimeInterval = -.infinity
    private var energyRequest = 0
    private var lastMode: PercentageMode = .beside
    private weak var lastAnchorButton: NSStatusBarButton?
    private var activeMenuProxies: [MenuActionProxy] = []

    init() {
        panel = BatteryPanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 405),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The system shadow can outline the square bounds of a glass view.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    deinit {
        pendingShowFallback?.cancel()
        removeDismissMonitors()
    }

    var isShown: Bool { isVisible }

    // Build SwiftUI hosts and glass before the first click. Never reuse a card
    // after it has been shown, so tabs and hover state always start clean.
    private var prepared: (mode: PercentageMode, supportsHighPower: Bool, hasBattery: Bool,
                           reduceTransparency: Bool, rowSignature: [String],
                           card: NSView, stack: NSStackView,
                           pctLabel: NSTextField?, sourceLabel: NSTextField?, metaLabel: NSTextField?,
                           launchButton: LaunchAtLoginButton?,
                           energyBadges: [EnergyModeBadgeView])?
    private func prepare(state: BatteryState, mode: PercentageMode, health: BatteryHealthInfo) {
        guard !isVisible, !panel.isVisible, state.hasBattery else { return }
        let rows = energyRows ?? []
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let (card, rawStack) = buildContentView(state: state, health: health, topApps: rows, mode: mode)
        guard let stack = rawStack as? NSStackView else { return }
        prepared = (mode, state.supportsHighPower, state.hasBattery, reduceTransparency, Self.rowSignature(rows),
                    card, stack, pctLabel, sourceLabel, metaLabel, launchButton, energyBadges)
    }

    func preload(state: BatteryState, mode: PercentageMode) {
        guard !isVisible, state.hasBattery else { return }
        let health = BatteryHealthReader.readCached { [weak self] health in
            guard let self else { return }
            self.lastHealth = health
            if self.energyRows != nil {
                self.prepare(state: self.lastState ?? state, mode: self.lastMode, health: health)
            }
        }
        lastState = state
        lastMode = mode
        lastHealth = health
        EnergyAppsReader.load { [weak self] rows in
            guard let self, self.energyRows == nil else { return }
            self.energyRows = rows
            self.energyUpdated = ProcessInfo.processInfo.systemUptime
            self.prepare(state: self.lastState ?? state, mode: self.lastMode, health: self.lastHealth ?? health)
        }
        Task { @MainActor in await WeekView.preload() }
    }

    private func updateLiveLabels(state: BatteryState, health: BatteryHealthInfo?) {
        for badge in energyBadges {
            badge.isOn = state.supportsHighPower ? (badge.mode == state.energyMode) : state.isLowPowerMode
        }
        pctLabel?.stringValue = state.percentageText
        sourceLabel?.stringValue = powerSourceText(for: state)
        if let health {
            applyMetaText(metadataText(for: state, health: health))
        }
    }

    func toggle(relativeTo button: NSStatusBarButton, state: BatteryState, mode: PercentageMode) {
        if isVisible {
            close()
        } else {
            show(relativeTo: button, state: state, mode: mode)
        }
    }

    func refreshIfShown(state: BatteryState, mode: PercentageMode) {
        guard isVisible else { return }
        let capabilitiesChanged = lastState?.supportsHighPower != state.supportsHighPower || lastState?.hasBattery != state.hasBattery
        lastState = state
        lastMode = mode
        guard isPanelPresented else { return }
        if capabilitiesChanged && !showingWeek {
            applyRows(energyRows ?? [])
            return
        }
        updateLiveLabels(state: state, health: lastHealth)
        if !showingWeek { relayout() }
    }

    func show(relativeTo button: NSStatusBarButton, state: BatteryState, mode: PercentageMode) {
        pendingShowFallback?.cancel()
        pendingShowFallback = nil
        visibilityToken += 1
        isVisible = true
        isPanelPresented = false
        lastState = state
        lastMode = mode
        lastAnchorButton = button
        let token = visibilityToken
        let health = BatteryHealthReader.readCached { [weak self] health in
            guard let self, self.isVisible, self.visibilityToken == token, let current = self.lastState else { return }
            self.lastHealth = health
            guard self.isPanelPresented else { return }
            self.applyMetaText(self.metadataText(for: current, health: health))
            if !self.showingWeek { self.relayout() }
        }
        lastHealth = health
        let refresh = state.hasBattery && (ProcessInfo.processInfo.systemUptime - energyUpdated > 2)
        guard refresh else {
            presentPanel(relativeTo: button, state: state, mode: mode, health: health, topApps: energyRows ?? [])
            return
        }

        // Refresh top energy apps before showing (~20 ms) so the compact window opens
        // immediately at its exact final height without empty padding or post-open resizing.
        energyRequest += 1
        let request = energyRequest
        let fallback = DispatchWorkItem { [weak self, weak button] in
            guard let self, let button, self.isVisible, !self.isPanelPresented, self.visibilityToken == token else { return }
            self.pendingShowFallback = nil
            self.presentPanel(relativeTo: button,
                              state: self.lastState ?? state,
                              mode: self.lastMode,
                              health: self.lastHealth ?? health,
                              topApps: self.energyRows ?? [])
        }
        pendingShowFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: fallback)
        EnergyAppsReader.load { [weak self, weak button] rows in
            guard let self, self.isVisible, self.visibilityToken == token, self.energyRequest == request else { return }
            self.pendingShowFallback?.cancel()
            self.pendingShowFallback = nil
            let changed = self.energyRows == nil || Self.rowSignature(self.energyRows ?? []) != Self.rowSignature(rows)
            self.energyRows = rows
            self.energyUpdated = ProcessInfo.processInfo.systemUptime
            if !self.isPanelPresented {
                guard let button else { return }
                self.presentPanel(relativeTo: button,
                                  state: self.lastState ?? state,
                                  mode: self.lastMode,
                                  health: self.lastHealth ?? health,
                                  topApps: rows)
            } else if !self.showingWeek, !self.isShowingContextMenu, changed {
                self.applyRows(rows)
            }
        }
    }

    private func presentPanel(relativeTo button: NSStatusBarButton, state: BatteryState, mode: PercentageMode,
                              health: BatteryHealthInfo, topApps: [TopEnergyApp]) {
        guard isVisible, !isPanelPresented else { return }
        showingWeek = false
        let sig = Self.rowSignature(topApps)
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let cardView: NSView
        if let ready = prepared,
           ready.mode == mode,
           ready.supportsHighPower == state.supportsHighPower,
           ready.hasBattery == state.hasBattery,
           ready.reduceTransparency == reduceTransparency,
           ready.rowSignature == sig {
            cardView = ready.card
            panelStack = ready.stack
            pctLabel = ready.pctLabel
            sourceLabel = ready.sourceLabel
            metaLabel = ready.metaLabel
            launchButton = ready.launchButton
            energyBadges = ready.energyBadges
            launchButton?.isOn = readLaunchAtLogin?() ?? LaunchAtLogin.isEnabled
            updateLiveLabels(state: state, health: health)
            ready.stack.layoutSubtreeIfNeeded()
            let updatedHeight = ceil(max(ready.stack.fittingSize.height + 26.0, minCardHeight))
            if cardView.frame.height != updatedHeight {
                cardView.setFrameSize(NSSize(width: panelWidth, height: updatedHeight))
            }
        } else {
            (cardView, _) = buildContentView(state: state, health: health, topApps: topApps, mode: mode)
        }
        prepared = nil
        let cardFrame = computeCardFrame(anchorButton: button, size: cardView.frame.size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        installCard(cardView, at: cardFrame)
        panel.alphaValue = 1.0
        panel.displayIfNeeded()
        CATransaction.commit()

        panel.orderFrontRegardless()
        panel.makeKey()
        isPanelPresented = true
        onVisibilityChanged?(true)

        installDismissMonitors(anchorButton: button)
        Task { @MainActor in await WeekView.preload() }
    }

    private func installCard(_ card: NSView, at frame: NSRect) {
        cardScreenFrame = frame
        let wrapper = PanelShadowContainerView(cardView: card, cardSize: frame.size)
        wrapper.onOutsideClick = { [weak self] in self?.close() }
        panel.setFrame(PanelShadowContainerView.windowFrame(for: frame), display: false)
        panel.contentView = wrapper
        panel.layoutIfNeeded()
        wrapper.layoutSubtreeIfNeeded()
        card.layoutSubtreeIfNeeded()
    }

    private func reloadPanelContents() {
        guard isVisible else { return }
        energyRequest += 1
        let request = energyRequest
        let token = visibilityToken
        EnergyAppsReader.load { [weak self] rows in
            guard let self, self.isVisible, self.visibilityToken == token,
                  self.energyRequest == request, !self.isShowingContextMenu else { return }
            let changed = self.energyRows == nil || Self.rowSignature(self.energyRows ?? []) != Self.rowSignature(rows)
            self.energyRows = rows
            self.energyUpdated = ProcessInfo.processInfo.systemUptime
            if !self.showingWeek, changed { self.applyRows(rows) }
        }
    }

    private static func rowSignature(_ rows: [TopEnergyApp]) -> [String] {
        rows.map { entry in
            let pct = entry.cpuPercent >= 10 ? "\(Int(round(entry.cpuPercent)))" : String(format: "%.1f", entry.cpuPercent)
            return "\(entry.app?.processIdentifier ?? 0):\(entry.name):\(pct)"
        }
    }

    private func applyRows(_ topApps: [TopEnergyApp]) {
        guard isVisible, let stack = panelStack,
              let state = lastState, let health = lastHealth else { return }
        // Retain the first row (the tab strip) on data refresh and tab switch.
        for row in stack.arrangedSubviews.dropFirst() { row.removeFromSuperview() }
        populate(stack, state: state, health: health, topApps: topApps, mode: lastMode)
        relayout()
    }

    func relayout(animated: Bool = false) {
        guard isVisible, isPanelPresented, let stack = panelStack else { return }
        stack.layoutSubtreeIfNeeded()
        let size = NSSize(width: panelWidth, height: ceil(max(stack.fittingSize.height + 26, minCardHeight)))
        let target = NSRect(x: cardScreenFrame.origin.x, y: cardScreenFrame.maxY - size.height, width: size.width, height: size.height)
        guard target != cardScreenFrame else { return }
        cardScreenFrame = target
        let windowFrame = PanelShadowContainerView.windowFrame(for: target)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(windowFrame, display: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    private func showAppContextMenu(for entry: TopEnergyApp, event: NSEvent, in view: NSView) {
        guard let app = entry.app, !app.isTerminated else { return }
        let menu = NSMenu()
        let token = visibilityToken
        activeMenuProxies.removeAll()

        func addItem(_ title: String, symbol: String? = nil, action: @escaping () -> Void) {
            let proxy = MenuActionProxy(action)
            activeMenuProxies.append(proxy)
            let item = NSMenuItem(title: title, action: #selector(MenuActionProxy.invoke(_:)), keyEquivalent: "")
            item.target = proxy
            if let sym = symbol, let img = NSImage(systemSymbolName: sym, accessibilityDescription: nil) {
                item.image = img
            }
            menu.addItem(item)
        }

        addItem(L.text("quit"), symbol: "xmark.app") { [weak self] in
            guard !app.isTerminated else { return }
            self?.energyUpdated = -.infinity
            app.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                if self?.visibilityToken == token { self?.reloadPanelContents() }
            }
        }
        menu.addItem(.separator())
        addItem(L.text("force"), symbol: "bolt.slash.circle") { [weak self] in
            guard !app.isTerminated else { return }
            self?.energyUpdated = -.infinity
            app.forceTerminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
                if self?.visibilityToken == token { self?.reloadPanelContents() }
            }
        }

        isShowingContextMenu = true
        NSMenu.popUpContextMenu(menu, with: event, for: view)
        isShowingContextMenu = false
    }

    func close(animated: Bool = false) {
        guard isVisible else { return }
        pendingShowFallback?.cancel()
        pendingShowFallback = nil
        isVisible = false
        isPanelPresented = false
        visibilityToken += 1
        let token = visibilityToken
        activeMenuProxies.removeAll()
        removeDismissMonitors()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        onVisibilityChanged?(false)
        panel.orderOut(nil)
        panel.contentView = nil
        showingWeek = false
        panel.alphaValue = 1.0
        CATransaction.commit()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isVisible, self.visibilityToken == token,
                  let state = self.lastState, let health = self.lastHealth else { return }
            self.prepare(state: state, mode: self.lastMode, health: health)
        }
    }

    private func computeCardFrame(anchorButton: NSStatusBarButton, size: NSSize) -> NSRect {
        let btnRectInWin = anchorButton.convert(anchorButton.bounds, to: nil)
        let btnScreen = anchorButton.window?.convertToScreen(btnRectInWin) ?? .zero
        let screen = anchorButton.window?.screen ?? NSScreen.main
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        return MenuPlacement.frame(button: btnScreen, visible: vis, size: size)
    }

    private func installDismissMonitors(anchorButton: NSStatusBarButton) {
        removeDismissMonitors()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self, weak anchorButton] _ in
            guard let self, self.isVisible, !self.isShowingContextMenu else { return }
            let loc = NSEvent.mouseLocation
            if self.cardScreenFrame.contains(loc) { return }
            // With a system session, a second press can arrive only as a global click.
            // Legacy buttons instead send their own toggle action.
            if !self.usesSystemMenuTracking, let bw = anchorButton?.window, bw.frame.contains(loc) { return }
            self.close()
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.close()
                return nil
            }
            return event
        }
    }

    private func removeDismissMonitors() {
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
    }

    private func powerSourceText(for state: BatteryState) -> String {
        guard state.hasBattery else { return L.text("noBattery") }
        if state.isCharging {
            guard let watts = BatteryReader.readChargingWatts() else { return L.text("chargingSource") }
            let value = String(format: watts >= 10 ? "%.0f" : "%.1f", locale: L.locale, watts)
            return L.text("chargingSource") + " · " + L.format("watts", value)
        }
        if state.isPluggedIn { return L.text(state.isCharged ? "full" : "adapter") }
        return L.text("source")
    }

    private func metadataText(for state: BatteryState, health: BatteryHealthInfo) -> String {
        var parts: [String] = []
        if let maxCap = health.maxCapacityPercent {
            parts.append(L.format("health", maxCap))
        } else if let cond = health.condition {
            parts.append(L.format("condition", cond))
        }
        if let cycles = health.cycleCount { parts.append(L.format("cycles", String(cycles))) }
        if let m = state.timeRemainingMinutes, state.isCharging || !state.isPluggedIn {
            parts.append(L.format(state.isCharging ? "until" : "remaining", L.duration(m)))
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private func fittedMetaFont(for text: String) -> NSFont {
        let maxWidth = panelWidth - 34
        var size: CGFloat = 11.5
        while size > 8.0 {
            let font = NSFont.systemFont(ofSize: size, weight: .regular)
            if (text as NSString).size(withAttributes: [.font: font]).width <= maxWidth {
                return font
            }
            size -= 0.25
        }
        return NSFont.systemFont(ofSize: 8.0, weight: .regular)
    }

    private func applyMetaText(_ text: String, to label: NSTextField? = nil) {
        let target = label ?? metaLabel
        let display = text.isEmpty ? "—" : text
        target?.font = fittedMetaFont(for: display)
        target?.stringValue = display
    }

    private func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = NSFont.systemFont(ofSize: size, weight: weight)
        lbl.textColor = color
        lbl.lineBreakMode = .byTruncatingTail
        lbl.maximumNumberOfLines = 1
        return lbl
    }

    private func makeDivider() -> NSView {
        let box = SeparatorView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.heightAnchor.constraint(equalToConstant: 1.0).isActive = true
        return box
    }

    private func buildContentView(state: BatteryState,
                                  health: BatteryHealthInfo,
                                  topApps: [TopEnergyApp],
                                  mode: PercentageMode) -> (NSView, NSView) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: panelWidth - 20).isActive = true
        stack.heightAnchor.constraint(greaterThanOrEqualToConstant: minStackHeight).isActive = true

        panelStack = stack
        populate(stack, state: state, health: health, topApps: topApps, mode: mode)
        stack.layoutSubtreeIfNeeded()
        let h = ceil(max(stack.fittingSize.height + 26.0, minCardHeight))
        let cardRect = NSRect(x: 0, y: 0, width: panelWidth, height: h)

        let contentHost = NSView(frame: cardRect)
        contentHost.translatesAutoresizingMaskIntoConstraints = true
        contentHost.autoresizingMask = [.width, .height]
        contentHost.addSubview(stack)

        // Stack sits at 10 pt margin so interactive hover pills bleed 6 pt beyond the 16 pt content alignment line
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 15),
            stack.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: -11),
        ])

        let container: NSView
        if #available(macOS 26.0, *), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let glass = NSGlassEffectView(frame: cardRect)
            glass.style = .regular
            glass.cornerRadius = 16.0
            glass.contentView = contentHost
            container = glass
        } else {
            let ve = NSVisualEffectView(frame: cardRect)
            ve.material = .popover
            ve.blendingMode = .behindWindow
            ve.state = .active
            ve.wantsLayer = true
            ve.layer?.cornerRadius = 16.0
            ve.layer?.masksToBounds = true
            ve.addSubview(contentHost)
            container = ve
        }

        container.layoutSubtreeIfNeeded()
        return (container, stack)
    }

    private func populate(_ stack: NSStackView, state: BatteryState, health: BatteryHealthInfo,
                          topApps: [TopEnergyApp], mode: PercentageMode) {
        func addRowView(_ v: NSView, afterSpacing: CGFloat = 0) {
            stack.addArrangedSubview(v)
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            if afterSpacing > 0 { stack.setCustomSpacing(afterSpacing, after: v) }
        }

        func addInsetView(_ v: NSView, inset: CGFloat = 6, afterSpacing: CGFloat = 0) {
            let wrap = NSView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            v.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(v)
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: inset),
                v.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -inset),
                v.topAnchor.constraint(equalTo: wrap.topAnchor),
                v.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
            ])
            addRowView(wrap, afterSpacing: afterSpacing)
        }

        if stack.arrangedSubviews.isEmpty {
            let tabs = NSHostingView(rootView: BatteryTabs { [weak self] week in
                guard let self, self.isVisible else { return }
                self.showingWeek = week
                self.applyRows(self.energyRows ?? [])
            })
            tabs.heightAnchor.constraint(equalToConstant: 30).isActive = true
            addInsetView(tabs, afterSpacing: 9)
        }
        if showingWeek {
            let history = NSHostingView(rootView: WeekView())
            let targetH = max(minWeekHeight, cardScreenFrame.height - 65)
            history.heightAnchor.constraint(equalToConstant: targetH).isActive = true
            addInsetView(history)
            return
        }

        // Battery header and percentage
        let titleRow = NSView()
        let titleLbl = makeLabel(L.text("battery"), size: 14.0, weight: .bold, color: .labelColor)
        let pctLbl = NSTextField(labelWithString: state.percentageText)
        pctLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        pctLbl.textColor = .secondaryLabelColor
        self.pctLabel = pctLbl
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        pctLbl.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addSubview(titleLbl)
        titleRow.addSubview(pctLbl)
        NSLayoutConstraint.activate([
            titleLbl.leadingAnchor.constraint(equalTo: titleRow.leadingAnchor),
            titleLbl.topAnchor.constraint(equalTo: titleRow.topAnchor),
            titleLbl.bottomAnchor.constraint(equalTo: titleRow.bottomAnchor),
            pctLbl.trailingAnchor.constraint(equalTo: titleRow.trailingAnchor),
            pctLbl.centerYAnchor.constraint(equalTo: titleLbl.centerYAnchor),
        ])
        addInsetView(titleRow, afterSpacing: 5)

        if !state.hasBattery {
            energyBadges.removeAll()
            let message = makeLabel(L.text("noBattery"), size: 13, weight: .regular, color: .secondaryLabelColor)
            message.maximumNumberOfLines = 0
            message.lineBreakMode = .byWordWrapping
            let spacer = NSView()
            addInsetView(message)
            addRowView(spacer)
            addRowView(makeActionRow(L.text("quitJoulelet")) { NSApp.terminate(nil) })
            return
        }

        // Subtitle: Power source (clean, matching Apple Control Center)
        let sourceLbl = makeLabel(powerSourceText(for: state), size: 12.5, weight: .regular, color: .secondaryLabelColor)
        sourceLbl.allowsDefaultTighteningForTruncation = true
        sourceLbl.maximumNumberOfLines = 2
        sourceLbl.lineBreakMode = .byWordWrapping
        sourceLbl.preferredMaxLayoutWidth = panelWidth - 32
        self.sourceLabel = sourceLbl

        // Keep metadata on one crisp line, scaling font slightly when translations run wide.
        let metaText = metadataText(for: state, health: health)
        addInsetView(sourceLbl, afterSpacing: 3)
        let healthLbl = makeLabel("", size: 11.5, weight: .regular, color: .tertiaryLabelColor)
        healthLbl.maximumNumberOfLines = 1
        healthLbl.usesSingleLineMode = true
        healthLbl.lineBreakMode = .byTruncatingTail
        healthLbl.allowsDefaultTighteningForTruncation = true
        healthLbl.heightAnchor.constraint(greaterThanOrEqualToConstant: 14).isActive = true
        applyMetaText(metaText, to: healthLbl)
        self.metaLabel = healthLbl
        addInsetView(healthLbl, afterSpacing: 11)

        // Divider 1
        addInsetView(makeDivider(), afterSpacing: 10)

        // Energy mode
        let modeHeader = makeLabel(L.text("power"), size: 12.5, weight: .semibold, color: .secondaryLabelColor)
        addInsetView(modeHeader, afterSpacing: 7)

        energyBadges.removeAll()
        let modeEntries: [(EnergyMode, String, Bool, () -> Void)]
        if state.supportsHighPower {
            modeEntries = [
                (.automatic, L.text("auto"), state.energyMode == .automatic, { [weak self] in self?.onSelectEnergyMode?(.automatic) }),
                (.lowPower, L.text("low"), state.energyMode == .lowPower, { [weak self] in self?.onSelectEnergyMode?(.lowPower) }),
                (.highPower, L.text("highPower"), state.energyMode == .highPower, { [weak self] in self?.onSelectEnergyMode?(.highPower) }),
            ]
        } else {
            modeEntries = [
                (.lowPower, L.text("low"), state.isLowPowerMode, { [weak self] in self?.onToggleLowPower?() }),
            ]
        }

        let rowH: CGFloat = modeEntries.count > 1 ? 36 : 40
        for (idx, item) in modeEntries.enumerated() {
            let row = InteractiveHoverRow()
            row.cornerRadius = 11
            row.onClick = item.3
            let badge = EnergyModeBadgeView(mode: item.0)
            badge.isOn = item.2
            badge.translatesAutoresizingMaskIntoConstraints = false
            energyBadges.append(badge)

            let lbl = makeLabel(item.1, size: 13.5, weight: .medium, color: .labelColor)
            lbl.translatesAutoresizingMaskIntoConstraints = false

            row.addSubview(badge)
            row.addSubview(lbl)
            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: rowH),
                badge.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 6),
                badge.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                badge.widthAnchor.constraint(equalToConstant: 30),
                badge.heightAnchor.constraint(equalToConstant: 30),
                lbl.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
                lbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                lbl.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -6),
            ])
            addRowView(row, afterSpacing: idx == modeEntries.count - 1 ? 9 : 2)
        }

        // Divider 2
        addInsetView(makeDivider(), afterSpacing: 10)

        // 3. Significant Energy Apps section
        if topApps.isEmpty {
            let emptyLbl = makeLabel(energyRows == nil ? L.text("loading") : L.text("empty"), size: 12.5, weight: .regular, color: .secondaryLabelColor)
            emptyLbl.preferredMaxLayoutWidth = panelWidth - 32
            emptyLbl.maximumNumberOfLines = 2
            emptyLbl.lineBreakMode = .byWordWrapping
            addInsetView(emptyLbl, afterSpacing: 10)
        } else {
            let metrics = EnergyRowMetrics.forCount(topApps.count)
            let energyHdr = makeLabel(L.text("high"), size: 12.5, weight: .semibold, color: .secondaryLabelColor)
            addInsetView(energyHdr, afterSpacing: metrics.headerSpacing)

            for (idx, entry) in topApps.enumerated() {
                let row = InteractiveHoverRow()
                row.cornerRadius = metrics.cornerRadius
                row.onClick = { [weak self] in
                    if let app = entry.app, !app.isTerminated {
                        self?.onActivateApp?(app)
                    }
                    self?.close()
                }
                row.onDoubleClick = { [weak self, weak row] event in
                    guard let row else { return }
                    self?.showAppContextMenu(for: entry, event: event, in: row)
                }
                row.onRightClick = { [weak self, weak row] event in
                    guard let row else { return }
                    self?.showAppContextMenu(for: entry, event: event, in: row)
                }
                let iv = NSImageView()
                iv.image = entry.icon
                iv.imageScaling = .scaleProportionallyUpOrDown
                iv.translatesAutoresizingMaskIntoConstraints = false

                let nameLbl = makeLabel(entry.name, size: metrics.nameFontSize, weight: .regular, color: .labelColor)
                nameLbl.translatesAutoresizingMaskIntoConstraints = false
                nameLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                let pctStr = entry.cpuPercent >= 10
                    ? "\(Int(round(entry.cpuPercent)))%"
                    : String(format: "%.1f%%", locale: L.locale, entry.cpuPercent)
                let valLbl = NSTextField(labelWithString: pctStr)
                valLbl.font = NSFont.monospacedDigitSystemFont(ofSize: metrics.valueFontSize, weight: .medium)
                valLbl.textColor = .secondaryLabelColor
                valLbl.translatesAutoresizingMaskIntoConstraints = false
                valLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
                valLbl.setContentHuggingPriority(.required, for: .horizontal)

                row.addSubview(iv)
                row.addSubview(nameLbl)
                row.addSubview(valLbl)
                NSLayoutConstraint.activate([
                    row.heightAnchor.constraint(equalToConstant: metrics.rowHeight),
                    iv.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 6),
                    iv.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: metrics.iconSize),
                    iv.heightAnchor.constraint(equalToConstant: metrics.iconSize),
                    nameLbl.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: metrics.iconTextGap),
                    nameLbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                    valLbl.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -6),
                    valLbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                    nameLbl.trailingAnchor.constraint(lessThanOrEqualTo: valLbl.leadingAnchor, constant: -8),
                ])
                addRowView(row, afterSpacing: idx == topApps.count - 1 ? metrics.bottomSpacing : metrics.rowSpacing)
            }
        }

        // Flexible spacer keeps both tabs identical height when few energy apps are active.
        let flex = NSView()
        flex.translatesAutoresizingMaskIntoConstraints = false
        flex.setContentHuggingPriority(.defaultLow, for: .vertical)
        flex.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        flex.heightAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true
        addRowView(flex, afterSpacing: 0)

        // Divider 3
        addInsetView(makeDivider(), afterSpacing: 7)

        let picker = NSHostingView(rootView: PercentagePicker(selection: mode) { [weak self] next in
            self?.lastMode = next
            self?.onModeChange?(next)
        })
        picker.heightAnchor.constraint(equalToConstant: 34).isActive = true
        addInsetView(picker, afterSpacing: 3)

        addRowView(makeActionRow(L.text("monitor")) { [weak self] in
            self?.close()
            self?.onOpenActivityMonitor?()
        }, afterSpacing: 2)

        let bottomRow = NSView()
        bottomRow.translatesAutoresizingMaskIntoConstraints = false
        let settingsRow = makeActionRow(L.text("settings")) { [weak self] in
            self?.close()
            self?.onOpenBatterySettings?()
        }
        settingsRow.translatesAutoresizingMaskIntoConstraints = false

        let loginBtn = LaunchAtLoginButton()
        loginBtn.translatesAutoresizingMaskIntoConstraints = false
        loginBtn.isOn = readLaunchAtLogin?() ?? LaunchAtLogin.isEnabled
        loginBtn.toolTip = L.text("launchAtLogin")
        loginBtn.setAccessibilityRole(.button)
        loginBtn.setAccessibilityLabel(L.text("launchAtLogin"))
        launchButton = loginBtn
        loginBtn.onClick = { [weak self, weak loginBtn] in
            guard let loginBtn else { return }
            let next = !loginBtn.isOn
            let finalState = self?.onToggleLaunchAtLogin?(next) ?? next
            loginBtn.isOn = finalState
        }

        let quitBtn = PowerQuitButton()
        quitBtn.translatesAutoresizingMaskIntoConstraints = false
        quitBtn.toolTip = L.text("quitJoulelet")
        quitBtn.setAccessibilityRole(.button)
        quitBtn.setAccessibilityLabel(L.text("quitJoulelet"))
        quitBtn.onClick = { [weak self] in
            self?.close()
            self?.onQuit?()
        }

        bottomRow.addSubview(settingsRow)
        bottomRow.addSubview(loginBtn)
        bottomRow.addSubview(quitBtn)
        NSLayoutConstraint.activate([
            bottomRow.heightAnchor.constraint(equalToConstant: 28),
            settingsRow.leadingAnchor.constraint(equalTo: bottomRow.leadingAnchor),
            settingsRow.topAnchor.constraint(equalTo: bottomRow.topAnchor),
            settingsRow.bottomAnchor.constraint(equalTo: bottomRow.bottomAnchor),
            settingsRow.trailingAnchor.constraint(equalTo: loginBtn.leadingAnchor, constant: -6),
            loginBtn.trailingAnchor.constraint(equalTo: quitBtn.leadingAnchor, constant: -6),
            loginBtn.centerYAnchor.constraint(equalTo: bottomRow.centerYAnchor),
            loginBtn.widthAnchor.constraint(equalToConstant: 28),
            loginBtn.heightAnchor.constraint(equalToConstant: 28),
            quitBtn.trailingAnchor.constraint(equalTo: bottomRow.trailingAnchor, constant: -2),
            quitBtn.centerYAnchor.constraint(equalTo: bottomRow.centerYAnchor),
            quitBtn.widthAnchor.constraint(equalToConstant: 28),
            quitBtn.heightAnchor.constraint(equalToConstant: 28),
        ])
        addRowView(bottomRow, afterSpacing: 0)

    }

    private func makeActionRow(_ title: String, action: @escaping () -> Void) -> NSView {
        let row = InteractiveHoverRow()
        row.cornerRadius = 8
        row.onClick = action
        let lbl = makeLabel(title, size: 13.5, weight: .regular, color: .labelColor)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(lbl)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 28),
            lbl.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 6),
            lbl.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -6),
            lbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }
}

// MARK: - AppDelegate

final class MenuBarHighlightPill: NSVisualEffectView {
    private let tintLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.masksToBounds = true
        if #available(macOS 10.15, *) {
            layer?.cornerCurve = .continuous
        }
        layer?.addSublayer(tintLayer)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if #available(macOS 26.0, *) {
            layer?.cornerRadius = bounds.height / 2.0
        } else {
            layer?.cornerRadius = 5.0
        }
        tintLayer.frame = bounds
        let match = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        let isDark = (match == .darkAqua || match == .vibrantDark)
        tintLayer.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.13)
            : NSColor.black.withAlphaComponent(0.09)).cgColor
        CATransaction.commit()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var highlightPill: MenuBarHighlightPill?
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var appearanceObservation: NSKeyValueObservation?
    private var lastAppearanceDark: Bool?
    private var lastState: BatteryState?
    private let panelController = BatteryPanelController()

    private var mode = PercentageMode.saved() {
        didSet {
            guard mode != oldValue else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: "percentageMode")
            updateDisplay(force: true)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        migrateLegacyPreferencesIfNeeded()
        LaunchAtLogin.enableByDefaultIfNeeded()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "Joulelet"
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.setAccessibilityLabel("Joulelet")
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.wantsLayer = true
            button.layer?.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1.0 / 255.0).cgColor
            let isDarkAppearance: (NSAppearance) -> Bool = { appearance in
                let match = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
                return match == .darkAqua || match == .vibrantDark
            }
            lastAppearanceDark = isDarkAppearance(button.effectiveAppearance)
            appearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] btn, _ in
                let dark = isDarkAppearance(btn.effectiveAppearance)
                DispatchQueue.main.async {
                    guard let self, self.lastAppearanceDark != dark else { return }
                    self.lastAppearanceDark = dark
                    self.updateDisplay(force: true)
                }
            }
            configureMenuTracking(button)
        }

        panelController.onToggleLowPower = { [weak self] in self?.toggleLowPowerMode() }
        panelController.onSelectEnergyMode = { [weak self] target in self?.selectEnergyMode(target) }
        panelController.onModeChange = { [weak self] on in self?.mode = on }
        panelController.readLaunchAtLogin = { LaunchAtLogin.isEnabled }
        panelController.onToggleLaunchAtLogin = { enable in LaunchAtLogin.setEnabled(enable) }
        panelController.onOpenActivityMonitor = { [weak self] in self?.openActivityMonitorEnergy() }
        panelController.onOpenBatterySettings = { [weak self] in self?.openBatterySettings() }
        panelController.onQuit = { NSApp.terminate(nil) }
        panelController.onActivateApp = { app in
            if let url = app.bundleURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: nil)
            } else {
                app.activate(options: [.activateAllWindows])
            }
        }
        // Event-driven power source notifications
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async {
                me.updateDisplay(force: false)
            }
        }, context)?.takeRetainedValue() {
            powerSourceRunLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(powerStateDidChange),
            name: .NSProcessInfoPowerStateDidChange,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(powerStateDidChange),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(themeDidChange),
            name: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil
        )

        updateDisplay(force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, let state = self.lastState else { return }
            self.panelController.preload(state: state, mode: self.mode)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        if let source = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            powerSourceRunLoopSource = nil
        }
    }

    private func configureMenuTracking(_ button: NSStatusBarButton) {
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            // AppKit keeps the original press highlight until the session ends.
            panelController.usesSystemMenuTracking = true
            statusItem.expandedInterfaceDelegate = self
            panelController.onVisibilityChanged = { [weak self] visible in
                guard let self else { return }
                self.statusItem.button?.toolTip = visible ? nil : self.lastState.map(self.tooltipText)
                if !visible { self.statusItem.expandedInterfaceSession?.cancel() }
            }
            return
        }
        #endif

        // Older systems need a persistent background after mouse-up.
        (button.cell as? NSButtonCell)?.highlightsBy = []
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        panelController.onVisibilityChanged = { [weak self] visible in
            guard let self else { return }
            self.statusItem.button?.toolTip = visible ? nil : self.lastState.map(self.tooltipText)
            self.syncHighlightPill(visible: visible)
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        panelController.toggle(relativeTo: sender, state: lastState ?? BatteryReader.read(), mode: mode)
        guard panelController.isShown else { return }
        DispatchQueue.main.async { [weak self] in
            self?.updateDisplay(force: false)
        }
    }

    @objc private func themeDidChange() {
        DispatchQueue.main.async { [weak self] in
            self?.updateDisplay(force: true)
        }
    }

    @objc private func powerStateDidChange() {
        DispatchQueue.main.async { [weak self] in
            self?.updateDisplay(force: true)
        }
    }

    private func updateDisplay(force: Bool) {
        let state = BatteryReader.read()
        if !force, state == lastState { return }
        lastState = state

        guard let button = statusItem.button else { return }
        let icon = JouleletRenderer.statusBarImage(for: state, mode: mode, appearance: button.effectiveAppearance, menuBarHitFill: true)
        button.image = icon
        if statusItem.length != icon.size.width {
            statusItem.length = icon.size.width
        }

        button.toolTip = panelController.isShown ? nil : tooltipText(for: state)
        panelController.refreshIfShown(state: state, mode: mode)
        if panelController.isShown, !panelController.usesSystemMenuTracking {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panelController.isShown else { return }
                self.syncHighlightPill(visible: true)
            }
        }
    }

    private func syncHighlightPill(visible: Bool) {
        guard let button = statusItem.button,
              let host = button.window?.contentView else { return }
        if !visible {
            highlightPill?.alphaValue = 0
            highlightPill?.isHidden = true
            return
        }
        let pill: MenuBarHighlightPill
        if let existing = highlightPill, existing.superview === host {
            pill = existing
        } else {
            highlightPill?.removeFromSuperview()
            let created = MenuBarHighlightPill(frame: .zero)
            if let anchor = button.superview, anchor.superview === host {
                host.addSubview(created, positioned: .below, relativeTo: anchor)
            } else {
                host.addSubview(created, positioned: .below, relativeTo: button)
            }
            created.alphaValue = 1
            highlightPill = created
            pill = created
        }
        let pillH: CGFloat = min(24.0, host.bounds.height)
        let pillY = round((host.bounds.height - pillH) / 2.0)
        pill.frame = NSRect(x: 0.0, y: pillY, width: host.bounds.width, height: pillH)
        pill.isHidden = false
        pill.alphaValue = 1
        pill.needsLayout = true
        pill.layoutSubtreeIfNeeded()
    }

    private func tooltipText(for state: BatteryState) -> String {
        guard state.hasBattery else { return L.text("noBattery") }
        let key = state.isCharging ? "charging" : state.isPluggedIn ? "ac" : "battery"
        let title = "\(L.text(key)): \(state.percent)%"
        guard let time = state.timeRemainingMinutes, state.isCharging || !state.isPluggedIn else { return title }
        return title + " · " + L.format(state.isCharging ? "until" : "remaining", L.duration(time))
    }

    private var changingPowerMode = false
    private func toggleLowPowerMode() {
        guard !changingPowerMode else { return }
        changingPowerMode = true
        let target = !ProcessInfo.processInfo.isLowPowerModeEnabled
        LowPowerController.setEnabled(target) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self?.changingPowerMode = false
                self?.updateDisplay(force: true)
            }
        }
    }

    private func selectEnergyMode(_ target: EnergyMode) {
        guard !changingPowerMode else { return }
        let current = lastState ?? BatteryReader.read()
        guard current.energyMode != target else { return }
        changingPowerMode = true
        LowPowerController.setMode(target, isPluggedIn: current.isPluggedIn) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                self?.changingPowerMode = false
                self?.updateDisplay(force: true)
            }
        }
    }

    private func openActivityMonitorEnergy() {
        DispatchQueue.global(qos: .userInitiated).async {
            let defaultsProc = Process()
            defaultsProc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            defaultsProc.arguments = ["write", "com.apple.ActivityMonitor", "SelectedTab", "-int", "2"]
            defaultsProc.standardOutput = FileHandle.nullDevice
            defaultsProc.standardError = FileHandle.nullDevice
            if (try? defaultsProc.run()) != nil { defaultsProc.waitUntilExit() }

            let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) {
                    let script = """
                    try
                        tell application "System Events"
                            tell process "Activity Monitor"
                                click radio button 3 of radio group 1 of toolbar 1 of window 1
                            end tell
                        end tell
                    end try
                    """
                    let osa = Process()
                    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    osa.arguments = ["-e", script]
                    osa.standardOutput = FileHandle.nullDevice
                    osa.standardError = FileHandle.nullDevice
                    try? osa.run()
                }
            }
        }
    }

    private func openBatterySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func migrateLegacyPreferencesIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "percentageMode") == nil,
              let legacy = UserDefaults(suiteName: "com.local.classicbattery") else { return }
        if let saved = legacy.string(forKey: "percentageMode"), let migrated = PercentageMode(rawValue: saved) {
            mode = migrated
        } else if legacy.object(forKey: "showPercent") != nil {
            mode = legacy.bool(forKey: "showPercent") ? .beside : .hidden
        }
    }
}

#if compiler(>=6.4)
@available(macOS 27.0, *)
extension AppDelegate: NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ item: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        guard let button = item.button else {
            session.cancel()
            return
        }
        guard !panelController.isShown else { return }
        statusItemClicked(button)
    }

    func statusItemDidEndExpandedInterfaceSession(_ item: NSStatusItem, animated: Bool) {
        panelController.close(animated: animated)
    }
}
#endif

do {
    let support = try FileManager.default.url(for: .applicationSupportDirectory,
        in: .userDomainMask, appropriateFor: nil, create: true)
    guard try claimInstance(in: support.appendingPathComponent("Joulelet")) else {
        exit(EXIT_SUCCESS)
    }
} catch {
    NSLog("Joulelet startup lock failed: %@", error.localizedDescription)
    exit(EXIT_FAILURE)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
