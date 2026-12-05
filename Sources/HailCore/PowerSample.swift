public import Foundation

/// The app supplies the reading on the main actor, where it can access the device battery APIs.
@MainActor
public protocol PowerBatteryReading: Sendable {
    func readBattery() -> PowerBatteryStatus
}

public struct PowerBatteryStatus: Equatable, Sendable {
    public let level: Double?
    public let charging: PowerSample.ChargingState
    public let lowPowerMode: Bool
    public let thermal: PowerSample.ThermalState

    public init(level: Double?, charging: PowerSample.ChargingState, lowPowerMode: Bool,
                thermal: PowerSample.ThermalState) {
        self.level = level.flatMap { (0...1).contains($0) ? $0 : nil }
        self.charging = charging
        self.lowPowerMode = lowPowerMode
        self.thermal = thermal
    }
}

public struct PowerSample: Codable, Equatable, Sendable {
    public enum ChargingState: String, Codable, Sendable {
        case unplugged, charging, full, unknown
    }

    public enum ThermalState: String, Codable, Sendable {
        case nominal, fair, serious, critical, unknown
    }

    public enum LowPowerMode: String, Codable, Sendable {
        case off, on
    }

    public enum Trigger: String, Codable, Sendable {
        case modeChange, periodic, background, foreground, launch
    }

    public let timestamp: Date
    public let mode: PowerMode
    public private(set) var batteryLevel: Double?
    public let charging: ChargingState
    /// Marks a process start. This is the only event information Privacy retains.
    public let appLaunched: Bool
    public let lowPowerMode: LowPowerMode?
    public let thermal: ThermalState?
    public let trigger: Trigger?

    public init(timestamp: Date, mode: PowerMode, battery: PowerBatteryStatus, trigger: Trigger) {
        self.timestamp = timestamp
        self.mode = mode
        batteryLevel = battery.level
        charging = battery.charging
        appLaunched = trigger == .launch
        lowPowerMode = mode == .privacy ? nil : (battery.lowPowerMode ? .on : .off)
        thermal = mode == .privacy ? nil : battery.thermal
        self.trigger = mode == .privacy ? nil : trigger
    }

    func discardingBatteryLevel() -> Self {
        var sample = self
        sample.batteryLevel = nil
        return sample
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try values.decode(Date.self, forKey: .timestamp)
        mode = try values.decode(PowerMode.self, forKey: .mode)
        let level = try values.decodeIfPresent(Double.self, forKey: .batteryLevel)
        batteryLevel = level.flatMap { (0...1).contains($0) ? $0 : nil }
        charging = try values.decode(ChargingState.self, forKey: .charging)
        if mode == .privacy {
            (lowPowerMode, thermal, trigger) = (nil, nil, nil)
            let launch = try values.decodeIfPresent(Bool.self, forKey: .appLaunched)
            appLaunched = launch ?? false
            // Legacy Privacy rows cannot identify launches. Keep their place but exclude both adjacent intervals.
            if launch == nil { batteryLevel = nil }
        } else {
            lowPowerMode = try values.decode(LowPowerMode.self, forKey: .lowPowerMode)
            thermal = try values.decode(ThermalState.self, forKey: .thermal)
            trigger = try values.decode(Trigger.self, forKey: .trigger)
            appLaunched = trigger == .launch
        }
    }
}
