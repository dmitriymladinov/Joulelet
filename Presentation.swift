import SwiftUI

enum PercentageMode: String, CaseIterable {
    case beside, hidden, inside

    static func saved(in defaults: UserDefaults = .standard) -> Self {
        if let value = defaults.string(forKey: "percentageMode"), let mode = Self(rawValue: value) {
            return mode
        }
        return (defaults.object(forKey: "showPercent") as? Bool) == false ? .hidden : .beside
    }
}

struct PercentagePicker: View {
    @State var selection: PercentageMode
    var change: (PercentageMode) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var hover: PercentageMode?

    private static let samples = PercentageMode.allCases.map {
        JouleletRenderer.statusBarImage(for: BatteryState(percent: 80, isCharging: false,
            isPluggedIn: false, isCharged: false, isLowPowerMode: false, timeRemainingMinutes: nil), mode: $0)
    }

    private static let iconHeight: CGFloat = 12
    private static let segmentPadding: CGFloat = 22
    private static let segmentWidths: [CGFloat] = samples.map { img in
        let scaledW = img.size.height > 0 ? img.size.width * (iconHeight / img.size.height) : 22
        return ceil(scaledW) + segmentPadding
    }
    private static let segmentOffsets: [CGFloat] = {
        var x: CGFloat = 0
        return segmentWidths.map { w in
            defer { x += w }
            return x
        }
    }()

    var body: some View {
        let selectedIndex = PercentageMode.allCases.firstIndex(of: selection) ?? 0
        HStack(spacing: 6) {
            Text(L.text("percent")).font(.system(size: 13.5)).lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 0)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(scheme == .dark ? 0.20 : 0.12))
                    .frame(width: Self.segmentWidths[selectedIndex], height: 24)
                    .offset(x: Self.segmentOffsets[selectedIndex])
                    .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.94), value: selection)
                HStack(spacing: 0) {
                    ForEach(PercentageMode.allCases.indices, id: \.self) { i in
                        let mode = PercentageMode.allCases[i]
                        Button {
                            guard mode != selection else { return }
                            selection = mode
                            change(mode)
                        } label: {
                            Image(nsImage: Self.samples[i]).renderingMode(.template)
                                .resizable().scaledToFit().frame(height: Self.iconHeight)
                                .offset(x: mode == .beside ? 0 : 0.5)
                                .foregroundStyle(.primary.opacity(selection == mode || hover == mode ? 1 : 0.62))
                                .frame(width: Self.segmentWidths[i], height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(L.text(mode.rawValue))
                        .accessibilityLabel(L.text(mode.rawValue))
                        .accessibilityAddTraits(selection == mode ? .isSelected : [])
                        .onHover { inside in
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                                if inside { hover = mode } else if hover == mode { hover = nil }
                            }
                        }
                    }
                }
            }
            .padding(3).background(Color.primary.opacity(0.08), in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.10), lineWidth: 0.5))
        }
    }
}

enum MenuPlacement {
    static func frame(button: CGRect, visible: CGRect, size: CGSize) -> CGRect {
        let preferred = button.midX - size.width / 2
        let x = max(visible.minX + 8, min(round(preferred), visible.maxX - size.width - 8))
        let top = min(button.minY - 5, visible.maxY - 4)
        return CGRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }
}
