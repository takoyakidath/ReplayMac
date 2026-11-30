import XCTest
@testable import UI

final class PowerModePolicyTests: XCTestCase {
    private let defaults = PowerModeSettings()

    private func battery(_ percent: Int, charging: Bool = false, lowPower: Bool = false,
                         thermal: ProcessInfo.ThermalState = .nominal) -> PowerSnapshot {
        PowerSnapshot(isOnBattery: !charging, batteryPercent: percent, isCharging: charging,
                      isLowPowerModeEnabled: lowPower, thermalState: thermal)
    }

    func testDefaultThresholdsMatchSpec() {
        XCTAssertEqual(defaults.saverThresholdPercent, 30)
        XCTAssertEqual(defaults.ultraSaverThresholdPercent, 15)
        XCTAssertTrue(defaults.isAutomaticEnabled)
    }

    func testBatteryLevelsPickModes() {
        XCTAssertEqual(PowerModePolicy.mode(for: battery(80), settings: defaults), .normal)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(31), settings: defaults), .normal)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(30), settings: defaults), .saver)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(16), settings: defaults), .saver)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(15), settings: defaults), .ultraSaver)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(3), settings: defaults), .ultraSaver)
    }

    func testChargingOrAdapterIsAlwaysNormal() {
        XCTAssertEqual(PowerModePolicy.mode(for: battery(5, charging: true), settings: defaults), .normal)
        let adapterNotCharging = PowerSnapshot(isOnBattery: false, batteryPercent: 10, isCharging: false)
        XCTAssertEqual(PowerModePolicy.mode(for: adapterNotCharging, settings: defaults), .normal)
        XCTAssertEqual(PowerModePolicy.mode(for: .externalPower, settings: defaults), .normal)
    }

    func testDisablingAutomaticModeKeepsNormal() {
        var settings = defaults
        settings.isAutomaticEnabled = false
        XCTAssertEqual(PowerModePolicy.mode(for: battery(5), settings: settings), .normal)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(50, thermal: .critical), settings: settings), .normal)
    }

    func testCustomThresholds() {
        let settings = PowerModeSettings(saverThresholdPercent: 50, ultraSaverThresholdPercent: 20)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(45), settings: settings), .saver)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(20), settings: settings), .ultraSaver)
        // An ultra threshold above the saver one is clamped to it.
        let inverted = PowerModeSettings(saverThresholdPercent: 20, ultraSaverThresholdPercent: 40)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(30), settings: inverted), .normal)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(20), settings: inverted), .ultraSaver)
    }

    func testLowPowerModeAndThermalPressureRaiseToSaver() {
        XCTAssertEqual(PowerModePolicy.mode(for: battery(90, lowPower: true), settings: defaults), .saver)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(90, thermal: .serious), settings: defaults), .saver)
        let hotOnAdapter = PowerSnapshot(isOnBattery: false, batteryPercent: 100, isCharging: true, thermalState: .critical)
        XCTAssertEqual(PowerModePolicy.mode(for: hotOnAdapter, settings: defaults), .saver)
        XCTAssertEqual(PowerModePolicy.mode(for: battery(10, thermal: .serious), settings: defaults), .ultraSaver,
                       "Thermal pressure never lifts a lower battery mode")
        XCTAssertEqual(PowerModePolicy.mode(for: battery(90, thermal: .fair), settings: defaults), .normal)
    }

    func testAdjustmentsOnlyEverLowerTheUsersSettings() {
        let saver = PowerModePolicy.adjustment(for: .saver)
        XCTAssertEqual(saver.effectiveFPS(60), 30)
        XCTAssertEqual(saver.effectiveFPS(24), 24, "Never raises")
        XCTAssertEqual(saver.effectiveBitrateMbps(20), 14, accuracy: 0.001)
        XCTAssertTrue(saver.prefersPowerEfficiency)

        let ultra = PowerModePolicy.adjustment(for: .ultraSaver)
        XCTAssertEqual(ultra.effectiveFPS(60), 24)
        XCTAssertEqual(ultra.effectiveBitrateMbps(20), 10, accuracy: 0.001)

        XCTAssertEqual(PowerModePolicy.adjustment(for: .normal), .none)
        XCTAssertEqual(PowerAdjustment.none.effectiveFPS(120), 120)
    }

    func testResolutionCapKeepsAspectAndEvenSizes() {
        let ultra = PowerModePolicy.adjustment(for: .ultraSaver)
        // MacBook Air M2 13" native panel.
        let air = ultra.effectiveDimensions(width: 2560, height: 1664)
        XCTAssertEqual(air.height, 1080)
        XCTAssertEqual(air.width, 1662)
        XCTAssertEqual(air.width % 2, 0)
        XCTAssertEqual(ultra.effectiveDimensions(width: 1280, height: 720).width, 1280, "Never scales up")
        let saver = PowerModePolicy.adjustment(for: .saver)
        XCTAssertEqual(saver.effectiveDimensions(width: 1920, height: 1080).height, 1080)
    }

    func testSharedStateReportsChanges() {
        let state = PowerModeState()
        XCTAssertEqual(state.mode, .normal)
        XCTAssertTrue(state.setMode(.saver))
        XCTAssertFalse(state.setMode(.saver))
        XCTAssertEqual(state.adjustment.maxFPS, 30)
    }

    @MainActor
    func testLiveSnapshotIsReadable() {
        // Whatever this Mac is doing, reading the power source must not
        // crash or report an impossible level.
        let snapshot = PowerMonitor.readSnapshot()
        if let percent = snapshot.batteryPercent {
            XCTAssertTrue((0...100).contains(percent))
        }
    }
}
