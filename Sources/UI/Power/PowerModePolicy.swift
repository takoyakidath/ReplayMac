import Foundation

/// How hard capture may work, chosen from the power source (MacBook Air M2:
/// a fanless machine, so sustained load also matters, not just battery).
///
/// The instant replay buffer needs capture running the whole time it is on,
/// so the modes never stop capture: they lower frame rate, bitrate and (from
/// the next capture start) resolution, and ask VideoToolbox to favour power
/// efficiency over encode speed.
public enum PowerMode: String, Sendable, CaseIterable {
    case normal
    case saver
    case ultraSaver

    public var title: String {
        switch self {
        case .normal: return "Normal"
        case .saver: return "Power Saver"
        case .ultraSaver: return "Ultra Power Saver"
        }
    }
}

/// What the power source looks like right now.
public struct PowerSnapshot: Equatable, Sendable {
    /// Running from the internal battery (not on an adapter).
    public var isOnBattery: Bool
    /// 0...100, nil on Macs without a battery or when unknown.
    public var batteryPercent: Int?
    public var isCharging: Bool
    /// macOS Low Power Mode.
    public var isLowPowerModeEnabled: Bool
    public var thermalState: ProcessInfo.ThermalState

    public init(
        isOnBattery: Bool,
        batteryPercent: Int?,
        isCharging: Bool,
        isLowPowerModeEnabled: Bool = false,
        thermalState: ProcessInfo.ThermalState = .nominal
    ) {
        self.isOnBattery = isOnBattery
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.thermalState = thermalState
    }

    /// A desktop Mac, or nothing known yet.
    public static let externalPower = PowerSnapshot(isOnBattery: false, batteryPercent: nil, isCharging: false)
}

/// The user's choices. Defaults follow the spec: 30% and 15%.
public struct PowerModeSettings: Equatable, Sendable {
    public var isAutomaticEnabled: Bool
    public var saverThresholdPercent: Int
    public var ultraSaverThresholdPercent: Int
    /// Treat macOS Low Power Mode on battery as at least Power Saver.
    public var followsLowPowerMode: Bool
    /// Drop to Power Saver when macOS reports serious/critical thermal
    /// pressure, on battery or not (no fan to fall back on).
    public var followsThermalPressure: Bool

    public static let defaultSaverThreshold = 30
    public static let defaultUltraSaverThreshold = 15

    public init(
        isAutomaticEnabled: Bool = true,
        saverThresholdPercent: Int = PowerModeSettings.defaultSaverThreshold,
        ultraSaverThresholdPercent: Int = PowerModeSettings.defaultUltraSaverThreshold,
        followsLowPowerMode: Bool = true,
        followsThermalPressure: Bool = true
    ) {
        self.isAutomaticEnabled = isAutomaticEnabled
        self.saverThresholdPercent = saverThresholdPercent
        self.ultraSaverThresholdPercent = ultraSaverThresholdPercent
        self.followsLowPowerMode = followsLowPowerMode
        self.followsThermalPressure = followsThermalPressure
    }
}

/// The limits one mode puts on capture. `nil` means "leave the user's value".
public struct PowerAdjustment: Equatable, Sendable {
    public var maxFPS: Int?
    public var bitrateScale: Double
    public var maxCaptureHeight: Int?
    public var prefersPowerEfficiency: Bool

    public static let none = PowerAdjustment(maxFPS: nil, bitrateScale: 1.0, maxCaptureHeight: nil, prefersPowerEfficiency: false)

    public func effectiveFPS(_ requested: Int) -> Int {
        guard let maxFPS else { return requested }
        return max(1, min(requested, maxFPS))
    }

    public func effectiveBitrateMbps(_ requested: Double) -> Double {
        requested * bitrateScale
    }

    /// Scales `size` down, keeping its aspect ratio and even dimensions, so
    /// its height is at most `maxCaptureHeight`. Never scales up.
    public func effectiveDimensions(width: Int, height: Int) -> (width: Int, height: Int) {
        guard let maxCaptureHeight, height > maxCaptureHeight, height > 0 else {
            return (width, height)
        }
        let scale = Double(maxCaptureHeight) / Double(height)
        let scaledWidth = Int((Double(width) * scale).rounded()) & ~1
        let scaledHeight = maxCaptureHeight & ~1
        return (max(2, scaledWidth), max(2, scaledHeight))
    }
}

public enum PowerModePolicy {
    public static func mode(for snapshot: PowerSnapshot, settings: PowerModeSettings) -> PowerMode {
        guard settings.isAutomaticEnabled else { return .normal }

        var mode = PowerMode.normal
        // Charging or on an adapter: normal (spec). Only a discharging battery
        // lowers the mode by level.
        if snapshot.isOnBattery && !snapshot.isCharging {
            if let percent = snapshot.batteryPercent {
                let ultra = min(settings.ultraSaverThresholdPercent, settings.saverThresholdPercent)
                if percent <= ultra {
                    mode = .ultraSaver
                } else if percent <= settings.saverThresholdPercent {
                    mode = .saver
                }
            }
            if settings.followsLowPowerMode && snapshot.isLowPowerModeEnabled && mode == .normal {
                mode = .saver
            }
        }
        if settings.followsThermalPressure && mode == .normal {
            switch snapshot.thermalState {
            case .serious, .critical:
                mode = .saver
            default:
                break
            }
        }
        return mode
    }

    public static func adjustment(for mode: PowerMode) -> PowerAdjustment {
        switch mode {
        case .normal:
            return .none
        case .saver:
            return PowerAdjustment(maxFPS: 30, bitrateScale: 0.7, maxCaptureHeight: 1440, prefersPowerEfficiency: true)
        case .ultraSaver:
            return PowerAdjustment(maxFPS: 24, bitrateScale: 0.5, maxCaptureHeight: 1080, prefersPowerEfficiency: true)
        }
    }
}

/// The adjustment capture uses right now. Written on the main actor by
/// `PowerMonitor`, read from wherever capture settings are computed.
public final class PowerModeState: @unchecked Sendable {
    public static let shared = PowerModeState()

    private let lock = NSLock()
    private var _mode: PowerMode = .normal

    public var mode: PowerMode {
        lock.lock()
        defer { lock.unlock() }
        return _mode
    }

    public var adjustment: PowerAdjustment {
        PowerModePolicy.adjustment(for: mode)
    }

    /// Returns true when the mode actually changed.
    @discardableResult
    public func setMode(_ mode: PowerMode) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _mode != mode else { return false }
        _mode = mode
        return true
    }
}
