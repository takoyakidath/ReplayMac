import Foundation
import IOKit.ps
import Defaults
import os

private let powerLogger = Logger(subsystem: "com.replaycap", category: "Power")

/// Watches the power source, Low Power Mode and thermal state, and keeps
/// `PowerModeState.shared` on the mode `PowerModePolicy` picks.
///
/// Entirely notification driven: IOKit posts a run-loop event when the
/// adapter is connected or the battery level changes, and ProcessInfo posts
/// Low Power Mode and thermal changes. Nothing polls.
@MainActor
public final class PowerMonitor: ObservableObject {
    public static let shared = PowerMonitor()

    @Published public private(set) var snapshot: PowerSnapshot = .externalPower
    @Published public private(set) var mode: PowerMode = .normal
    /// Called after `mode` changes, so capture can apply it.
    public var onModeChanged: ((PowerMode) -> Void)?

    private var runLoopSource: CFRunLoopSource?
    private var observers: [NSObjectProtocol] = []
    private var settingsObservations: [Defaults.Observation] = []

    private init() {}

    public func start() {
        guard runLoopSource == nil else { return }

        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.refresh() }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            runLoopSource = source
        } else {
            powerLogger.error("Could not subscribe to power source notifications; power modes follow Low Power Mode and thermal state only")
        }

        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }

        settingsObservations.append(Defaults.observe(.powerModeAutomaticEnabled, options: []) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        settingsObservations.append(Defaults.observe(.powerSaverThresholdPercent, options: []) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        settingsObservations.append(Defaults.observe(.powerUltraSaverThresholdPercent, options: []) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })

        refresh()
        powerLogger.info("Power monitor started: mode=\(self.mode.rawValue, privacy: .public) battery=\(self.snapshot.batteryPercent ?? -1, privacy: .public)% onBattery=\(self.snapshot.isOnBattery, privacy: .public) charging=\(self.snapshot.isCharging, privacy: .public) notifications=\(self.runLoopSource != nil, privacy: .public)")
    }

    public func refresh() {
        let snapshot = Self.readSnapshot()
        let newMode = PowerModePolicy.mode(for: snapshot, settings: AppSettings.powerModeSettings)
        self.snapshot = snapshot
        guard newMode != mode else { return }
        let previous = mode
        mode = newMode
        PowerModeState.shared.setMode(newMode)
        powerLogger.info("Power mode \(previous.rawValue, privacy: .public) -> \(newMode.rawValue, privacy: .public) (battery=\(snapshot.batteryPercent ?? -1, privacy: .public)% onBattery=\(snapshot.isOnBattery, privacy: .public) charging=\(snapshot.isCharging, privacy: .public) lowPower=\(snapshot.isLowPowerModeEnabled, privacy: .public) thermal=\(snapshot.thermalState.rawValue, privacy: .public))")
        onModeChanged?(newMode)
    }

    nonisolated static func readSnapshot() -> PowerSnapshot {
        let processInfo = ProcessInfo.processInfo
        var snapshot = PowerSnapshot.externalPower
        snapshot.isLowPowerModeEnabled = processInfo.isLowPowerModeEnabled
        snapshot.thermalState = processInfo.thermalState

        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return snapshot }
        if let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
            snapshot.isOnBattery = providing == kIOPSBatteryPowerValue
        }
        guard let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return snapshot }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else {
                continue
            }
            if let current = description[kIOPSCurrentCapacityKey] as? Int,
               let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 {
                snapshot.batteryPercent = Int((Double(current) / Double(maximum) * 100).rounded())
            }
            snapshot.isCharging = (description[kIOPSIsChargingKey] as? Bool) ?? false
            break
        }
        return snapshot
    }
}
