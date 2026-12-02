import Foundation
import VibeChargeCore

/// Power Flow diagram model (PID F21): charger → battery → Mac with stream widths proportional to watts.
public struct PowerFlowGeometry: Equatable, Sendable {
    public enum Node: String, Sendable, CaseIterable { case charger, battery, mac }

    /// The four states of PID F21.
    public enum State: String, Sendable, CaseIterable {
        /// Plugged in at the limit: the Mac runs from the adapter, the battery is bypassed.
        case atLimit
        /// Adapter power is split between the Mac and the battery.
        case charging
        /// Unplugged (or adapter disabled during discharge): the battery powers the Mac.
        case onBattery
        /// Plugged in, but the adapter can't cover the load: the battery assists.
        case chargerTooWeak

        public var title: String {
            switch self {
            case .atLimit: "Running from adapter (battery bypassed)"
            case .charging: "Charging (power split)"
            case .onBattery: "Running on battery"
            case .chargerTooWeak: "Charger too weak (battery assists)"
            }
        }
    }

    public struct Stream: Equatable, Sendable, Identifiable {
        public var from: Node
        public var to: Node
        public var watts: Double
        /// Stroke width in points, proportional to `watts`.
        public var width: Double
        public var id: String { "\(from.rawValue)->\(to.rawValue)" }
    }

    public var state: State
    /// Visible streams only (streams under `minimumWatts` are hidden).
    public var streams: [Stream]
    public var adapterW: Double
    public var batteryW: Double
    public var systemW: Double

    public static let minimumWatts = 1.0

    /// - Parameters:
    ///   - maxWidth: width of the strongest stream.
    public static func make(flow: PowerFlow, adapterConnected: Bool, maxWidth: Double = 14) -> PowerFlowGeometry {
        let adapterIn = max(0, flow.adapterInW)
        let battery = flow.batteryW
        let load = max(0, flow.systemLoadW)
        let threshold = minimumWatts

        let state: State
        var raw: [(Node, Node, Double)] = []
        if !adapterConnected || adapterIn < threshold {
            state = .onBattery
            raw = [(.battery, .mac, max(-battery, load))]
        } else if battery >= threshold {
            state = .charging
            raw = [(.charger, .battery, battery), (.charger, .mac, max(0, adapterIn - battery))]
        } else if battery <= -threshold {
            state = .chargerTooWeak
            raw = [(.charger, .mac, adapterIn), (.battery, .mac, -battery)]
        } else {
            state = .atLimit
            raw = [(.charger, .mac, max(adapterIn, load))]
        }
        let visible = raw.filter { $0.2 >= threshold }
        let reference = visible.map(\.2).max() ?? 1
        let streams = visible.map { Stream(from: $0.0, to: $0.1, watts: $0.2, width: maxWidth * $0.2 / reference) }
        return PowerFlowGeometry(state: state, streams: streams, adapterW: adapterIn, batteryW: battery, systemW: load)
    }

    public static func make(status: StatusSnapshot, maxWidth: Double = 14) -> PowerFlowGeometry? {
        guard let flow = status.power else { return nil }
        return make(flow: flow, adapterConnected: status.adapter.connected && status.adapter.enabled, maxWidth: maxWidth)
    }

    public func stream(_ from: Node, _ to: Node) -> Stream? { streams.first { $0.from == from && $0.to == to } }
}
