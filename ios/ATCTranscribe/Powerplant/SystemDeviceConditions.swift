import CoreMotion
import UIKit

/// The device the app is running on: its clock, battery, heat, Low Power Mode, and which way is down.
///
/// CODING STANDARD: Power of Ten. Only the motion sensor is kept; each call reads or sets the system once.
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
        assert(!i.runUpOpen && !i.soundOpen && !i.isFlying, "the listener fills these in")
        return i
    }

    /// Made when a flight is watched for the first time. The listener takes one reading on each tick.
    private var motion: CMMotionManager?
    private static let motionInterval = 0.2

    /// The sensor needs no permission. It starts with the first call, so that one has nothing yet.
    func acceleration() -> SIMD3<Double>? {
        let m = motion ?? CMMotionManager()
        motion = m
        guard m.isAccelerometerAvailable else { return nil }
        if !m.isAccelerometerActive {
            m.accelerometerUpdateInterval = SystemDeviceConditions.motionInterval
            m.startAccelerometerUpdates()
        }
        guard let a = m.accelerometerData?.acceleration else { return nil }
        assert(a.x.isFinite && a.y.isFinite && a.z.isFinite)
        return SIMD3(a.x, a.y, a.z)
    }

    func stopSensing() {
        guard let motion, motion.isAccelerometerActive else { return }
        motion.stopAccelerometerUpdates()
        assert(!motion.isAccelerometerActive)
    }

    var isVoiceOverOn: Bool { UIAccessibility.isVoiceOverRunning }

    func keepScreenOn(_ on: Bool) {
        let app = UIApplication.shared
        if app.isIdleTimerDisabled != on { app.isIdleTimerDisabled = on }
        assert(app.isIdleTimerDisabled == on)
    }
}
