import SwiftUI
import VibeChargeCore

// Shared building blocks. Popover widgets use pure SwiftUI drawing (no AppKit-backed controls) so they render
// identically in the menu bar window and in offscreen snapshots.

public extension ChargeState {
    var color: Color {
        switch self {
        case .charging, .topup: .green
        case .pause: .blue
        case .sailing: .teal
        case .discharging: .orange
        case .heatProtect: .red
        case .calibration, .macosCalibration: .purple
        case .unplugged: .gray
        case .exit: .secondary
        }
    }
}

/// Rounded card with a header, used for every popover widget.
struct WidgetCard<Content: View, Accessory: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    init(_ title: String, symbol: String, @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() },
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.symbol = symbol; self.accessory = accessory; self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 16)
                Text(title).font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                accessory()
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// Small capsule button that renders the same everywhere (no NSButton).
struct PillButtonStyle: ButtonStyle {
    var tint: Color = .accentColor
    var prominent = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .foregroundStyle(prominent ? Color.white : tint)
            .background(Capsule().fill(prominent ? tint : tint.opacity(0.14)))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .contentShape(Capsule())
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { PillButtonStyle() }
    static func pill(_ tint: Color, prominent: Bool = false) -> PillButtonStyle { PillButtonStyle(tint: tint, prominent: prominent) }
}

/// Plain icon button for toolbars.
struct IconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? 1 : 0.3)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .frame(width: 26, height: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.0)))
            .contentShape(Rectangle())
    }
}

struct KeyValueRow: View {
    let key: String
    let value: String
    var body: some View {
        HStack {
            Text(key).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).monospacedDigit()
        }
        .font(.caption)
    }
}

/// Banner for errors, "Not available on this Mac", and info messages.
struct BannerView: View {
    let symbol: String
    let tint: Color
    let title: String
    let message: String
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint).font(.body)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption.weight(.semibold))
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let onDismiss {
                Button(action: onDismiss) { Image(systemName: "xmark") }.buttonStyle(IconButtonStyle())
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(tint.opacity(0.12)))
    }
}

extension BannerView {
    init(_ banner: Banner, onDismiss: (() -> Void)? = nil) {
        let (symbol, tint): (String, Color) = switch banner.kind {
        case .notAvailable: ("nosign", .orange)
        case .permission: ("lock.fill", .orange)
        case .precondition: ("info.circle.fill", .orange)
        case .locked: ("lock.fill", .purple)
        case .error: ("exclamationmark.triangle.fill", .red)
        case .info: ("checkmark.circle.fill", .green)
        }
        self.init(symbol: symbol, tint: tint, title: banner.title, message: banner.message, onDismiss: onDismiss)
    }
}

/// Connection, read-only and action banners, shared by the popover, dashboard and settings.
struct ModelBanners: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 6) {
            if case .unreachable(let message) = model.connection {
                BannerView(symbol: "bolt.horizontal.circle", tint: .red, title: AppModel.unreachableTitle, message: message)
            }
            if model.isReadOnly {
                BannerView(symbol: "eye", tint: .orange, title: "Read-only: VibeCharge is not controlling charging",
                           message: "The \(model.status?.daemon.backend ?? "current") backend can't control charging on this Mac. Values are shown, but your limit and other settings are not in effect.")
            }
            if let s = model.status, s.macosCalibration.active {
                BannerView(symbol: "exclamationmark.circle.fill", tint: .purple, title: "macOS is forcing a battery calibration",
                           message: "Your limit is locked until the battery reaches 100% and stops charging.")
            }
            if let banner = model.banner {
                BannerView(banner) { model.dismissBanner() }
            }
        }
    }
}

/// Unavailable-feature placeholder shown inside a widget.
struct UnavailableView: View {
    let message: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(AppModel.notAvailableTitle, systemImage: "nosign").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            Text(message).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Custom charge-limit slider (PID F01/F04): track filled to the current level, a thumb at the limit,
/// and a dashed line plus band for the sailing range's lower bound.
struct LimitSlider: View {
    @Binding var limit: Int
    var range: ClosedRange<Int> = 20...100
    var batteryPercent: Int?
    var sailingLower: Int?
    var step = 1
    var enabled = true
    var onCommit: (Int) -> Void

    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x = { (v: Int) -> CGFloat in
                CGFloat(min(max(v, range.lowerBound), range.upperBound) - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound) * w
            }
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12)).frame(height: 6)
                if let p = batteryPercent {
                    Capsule().fill(Color.green.opacity(0.35)).frame(width: max(6, x(p)), height: 6)
                }
                Capsule().fill(Color.accentColor).frame(width: max(6, x(limit)), height: 2)
                if let lower = sailingLower, lower < limit {
                    Rectangle().fill(Color.teal.opacity(0.25)).frame(width: x(limit) - x(lower), height: 12).offset(x: x(lower))
                    Path { p in
                        p.move(to: CGPoint(x: x(lower), y: 0))
                        p.addLine(to: CGPoint(x: x(lower), y: 22))
                    }
                    .stroke(Color.teal, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                }
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                    .frame(width: 16, height: 16)
                    .offset(x: x(limit) - 8)
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    guard enabled else { return }
                    dragging = true
                    limit = value(at: g.location.x, width: w)
                }
                .onEnded { g in
                    guard enabled else { return }
                    dragging = false
                    onCommit(value(at: g.location.x, width: w))
                })
        }
        .frame(height: 22)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityElement()
        .accessibilityLabel("Charge limit")
        .accessibilityValue("\(limit)%")
        .accessibilityAdjustableAction { dir in
            guard enabled else { return }
            let next = dir == .increment ? limit + step : limit - step
            limit = min(max(next, range.lowerBound), range.upperBound)
            onCommit(limit)
        }
    }

    private func value(at x: CGFloat, width: CGFloat) -> Int {
        let f = min(max(x / max(width, 1), 0), 1)
        let raw = Double(range.lowerBound) + f * Double(range.upperBound - range.lowerBound)
        let stepped = (raw / Double(step)).rounded() * Double(step)
        return min(max(Int(stepped), range.lowerBound), range.upperBound)
    }
}

/// Horizontal battery bar with limit marker and sailing band (dashboard "power bar").
struct PowerBar: View {
    let percent: Int
    let limit: Int
    let sailingLower: Int?
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.1))
                RoundedRectangle(cornerRadius: 6).fill(tint.gradient).frame(width: w * CGFloat(percent) / 100)
                if let lower = sailingLower, lower < limit {
                    Rectangle().fill(Color.teal.opacity(0.25))
                        .frame(width: w * CGFloat(limit - lower) / 100).offset(x: w * CGFloat(lower) / 100)
                }
                Rectangle().fill(Color.primary).frame(width: 2).offset(x: w * CGFloat(limit) / 100 - 1)
                Text("\(percent)%").font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.white)
                    .shadow(radius: 1).padding(.leading, 8)
            }
        }
        .frame(height: 24)
    }
}

/// Slider geometry from the limits the daemon's backend accepts (`StatusSnapshot.limitSteps`; nil = 20…100 by 1).
enum LimitSteps {
    static func step(for status: StatusSnapshot?) -> Int {
        guard let steps = status?.limitSteps, steps.count > 1 else { return 1 }
        return zip(steps, steps.dropFirst()).map { $1 - $0 }.min() ?? 1
    }
    static func range(for status: StatusSnapshot?) -> ClosedRange<Int> {
        guard let steps = status?.limitSteps, let lo = steps.min(), let hi = steps.max() else { return 20...100 }
        return lo...hi
    }
}
