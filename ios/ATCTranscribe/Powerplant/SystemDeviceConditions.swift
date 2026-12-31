import UIKit

/// The device the app is running on: its clock, battery, heat and Low Power Mode.
///
/// CODING STANDARD: Power of Ten. Nothing is stored; each call reads or sets the system once.
@MainActor
final class SystemDeviceConditions: DeviceConditions {
    /// Time since the device started, sleep included. Not the time of day: iOS corrects that when the
    /// device finds a network, and a clock set back an hour would stop the microphone's retries for an hour.
    var now: Date {
        let seconds = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
        assert(seconds > 0)
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    func powerInputs() -> ListenerPowerPolicy.Inputs {
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        var i = ListenerPowerPolicy.Inputs()
        i.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        i.thermal = ProcessInfo.processInfo.thermalState
        i.batteryLevel = device.batteryLevel
        i.charging = device.batteryState == .charging || device.batteryState == .full
        assert(i.batteryLevel <= 1)
        assert(!i.runUpOpen && !i.soundOpen && !i.airborne, "the listener fills these in")
        return i
    }

    func keepScreenOn(_ on: Bool) {
        let app = UIApplication.shared
        if app.isIdleTimerDisabled != on { app.isIdleTimerDisabled = on }
        assert(app.isIdleTimerDisabled == on)
    }
}
