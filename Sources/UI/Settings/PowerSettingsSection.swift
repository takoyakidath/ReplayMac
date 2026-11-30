import SwiftUI
import Defaults

/// Settings for the battery-linked power modes (see `PowerModePolicy`).
struct PowerSettingsSection: View {
    @Default(.powerModeAutomaticEnabled) private var automaticEnabled
    @Default(.powerSaverThresholdPercent) private var saverThreshold
    @Default(.powerUltraSaverThresholdPercent) private var ultraThreshold
    @ObservedObject private var monitor = PowerMonitor.shared

    var body: some View {
        Section {
            Toggle("Save power on battery automatically", isOn: $automaticEnabled)

            if automaticEnabled {
                Stepper(value: $saverThreshold, in: 10...80, step: 5) {
                    Text("Power Saver at \(saverThreshold)% battery or lower")
                }
                .onChange(of: saverThreshold) { _, newValue in
                    if ultraThreshold >= newValue { ultraThreshold = max(5, newValue - 5) }
                }
                Stepper(value: $ultraThreshold, in: 5...max(5, saverThreshold - 5), step: 5) {
                    Text("Ultra Power Saver at \(ultraThreshold)% battery or lower")
                }
            }

            LabeledContent("Current mode") {
                Text(statusText)
                    .foregroundStyle(monitor.mode == .normal ? AppTheme.textSecondary : AppTheme.accent)
            }
        } header: {
            Text("Power")
        } footer: {
            Text("""
            Power Saver limits capture to 30 fps, 70% bitrate and 1440p. Ultra Power Saver limits it to 24 fps, 50% bitrate and 1080p. \
            Both ask the hardware encoder to favour efficiency. While charging or on an adapter, capture uses your settings unchanged. \
            Macs without a fan also drop to Power Saver when macOS reports heavy thermal pressure. \
            Frame rate and bitrate change immediately; a lower resolution applies the next time recording starts, so the current replay buffer is kept.
            """)
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
        }
        .onAppear { monitor.refresh() }
    }

    private var statusText: String {
        let snapshot = monitor.snapshot
        var source: String
        if let percent = snapshot.batteryPercent {
            if snapshot.isCharging {
                source = "charging, \(percent)%"
            } else if snapshot.isOnBattery {
                source = "on battery, \(percent)%"
            } else {
                source = "on power adapter, \(percent)%"
            }
        } else {
            source = "on power adapter"
        }
        return "\(monitor.mode.title) (\(source))"
    }
}
