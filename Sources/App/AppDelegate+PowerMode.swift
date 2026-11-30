import Foundation
import Defaults
import UI
import os

private let powerModeLogger = Logger(subsystem: "com.replaycap", category: "Power")

@MainActor
extension AppDelegate {
    /// Starts following the battery. Must run before capture first starts so
    /// a launch on low battery begins in the right mode.
    func configurePowerMonitoring() {
        PowerMonitor.shared.onModeChanged = { [weak self] _ in
            self?.schedulePowerModeApply()
        }
        PowerMonitor.shared.start()
    }

    private func schedulePowerModeApply() {
        powerModeApplyTask?.cancel()
        powerModeApplyTask = Task { @MainActor [weak self] in
            // Battery level notifications can arrive in bursts.
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.powerModeApplyTask = nil
            await self.applyPowerModeLive()
        }
    }

    /// Applies the power mode to running capture without clearing the replay
    /// buffer: frame rate through SCStream's live configuration update, and
    /// bitrate / power preference on the running encoder sessions. Resolution
    /// limits need new encoder sessions, which would empty the buffer, so they
    /// take effect the next time capture starts.
    func applyPowerModeLive() async {
        guard isCaptureRunning else { return }
        let fps = AppSettings.effectiveFrameRate
        let bitrate = Int(AppSettings.effectiveBitrateMbps * 1_000_000)
        let efficient = AppSettings.prefersPowerEfficientEncoding

        do {
            if isDualMode {
                try await captureManager.updateDualStreamConfigurations(
                    fps: fps,
                    queueDepth: AppSettings.queueDepth,
                    excludeOwnAppAudio: AppSettings.excludeOwnAppAudio
                )
            } else {
                try await captureManager.updateStreamConfiguration(
                    fps: fps,
                    queueDepth: AppSettings.queueDepth,
                    excludeOwnAppAudio: AppSettings.excludeOwnAppAudio
                )
            }
        } catch {
            powerModeLogger.error("Could not apply power mode frame rate: \(String(describing: error), privacy: .public)")
        }

        frameCompositor.setTargetFPS(fps)
        for encoder in [videoEncoder, dualDisplay1VideoEncoder, dualDisplay2VideoEncoder] where encoder.currentConfiguration != nil {
            encoder.updateRateControl(bitrate: bitrate, fps: fps, prefersPowerEfficiency: efficient)
        }
        currentFPS = fps
        syncMemoryCapsToSettings()
        powerModeLogger.info("Applied power mode \(PowerMonitor.shared.mode.rawValue, privacy: .public): \(fps) fps, \(bitrate) bps, powerEfficient=\(efficient, privacy: .public)")
    }
}
