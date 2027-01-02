import Foundation

// The listener makes itself a microphone and a device when it is given none. A computer has neither, and the replay
// gives it its own (`ReplayMicrophone`, `ReplayDevice`), so these two only have to be there.

final class EngineMicCapture: EngineMicrophone {
    let buffer: EngineCaptureBuffer
    let raw: EngineRawBuffer?
    let rawRate = 0
    let details: [String: String] = [:]
    let isRunning = false
    init(buffer: EngineCaptureBuffer, raw: EngineRawBuffer? = nil) { self.buffer = buffer; self.raw = raw }
    func askPermission(for listener: EngineListener) {}
    func start() -> String? { "There is no microphone here." }
    func stop(releasingSession: Bool) {}
}

final class SystemDeviceConditions: DeviceConditions {
    let now = Date(timeIntervalSinceReferenceDate: 0)
    func powerInputs() -> ListenerPowerPolicy.Inputs { ListenerPowerPolicy.Inputs() }
    func keepScreenOn(_ on: Bool) {}
}

/// A replay makes no sound.
enum EngineSignal {
    static func play(_ moment: EngineMoment, _ engine: PowerplantSpec) {}
}

/// `Features` names what the app sells. Nothing here asks.
enum Capability { case transcription }
