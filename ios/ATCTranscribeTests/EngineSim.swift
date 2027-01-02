import Accelerate
import Foundation
@testable import ATCTranscribe

/// Test-only: a piston engine as an iPad in the cabin hears it, for the tests that run the whole
/// `EngineListener` (`EngineListenerFlightTests`).
///
/// `EngineSynth` must match the Python bit for bit, and it is far cleaner than a cabin: a mag check that
/// got BOTH wrong in 460 of 480 tries here passed every test there. This one has what makes RPM hard to
/// read: a cabin that rings differently at every frequency, a prop nearly as loud as the exhaust, wind,
/// uneven cylinders, RPM that wanders, and a throttle and mag switch that move. It is still a model, not
/// a recording. The same seed always gives the same sound.
final class SimEngine {
    struct Kind {
        let name: String
        let spec: PowerplantSpec
        /// The exhaust stack of each firing event, in firing order.
        let stack: [Int]
    }

    static let o360 = Kind(name: "O-360, 2 blades", spec: PowerplantSpec(cylinders: 4, propBlades: 2), stack: [0, 0, 1, 1])
    static let fleet: [Kind] = [
        o360,
        Kind(name: "O-360, 3 blades", spec: PowerplantSpec(cylinders: 4, propBlades: 3), stack: [0, 0, 1, 1]),
        Kind(name: "IO-550, 3 blades", spec: PowerplantSpec(cylinders: 6, propBlades: 3), stack: [0, 1, 0, 1, 0, 1]),
        Kind(name: "IO-540, 2 blades", spec: PowerplantSpec(cylinders: 6, propBlades: 2), stack: [0, 1, 0, 1, 0, 1]),
        Kind(name: "GTSIO-520, geared", spec: PowerplantSpec(cylinders: 6, propBlades: 3, gearRatio: 0.667, rpmMax: 3_400),
             stack: [0, 1, 0, 1, 0, 1]),
        Kind(name: "Rotax 912, geared", spec: PowerplantSpec(cylinders: 4, propBlades: 3, gearRatio: 0.412, rpmMin: 1_400, rpmMax: 5_800),
             stack: [0, 0, 1, 1]),
        Kind(name: "IO-720, 8 cylinders", spec: PowerplantSpec(cylinders: 8, propBlades: 3, rpmMax: 2_650), stack: [0, 1, 0, 1, 0, 1, 0, 1]),
    ]

    static let step = 0.1
    private static let rate = PowerplantDSP.sampleRate
    private static let phases = 8          // sub-sample positions of a pulse: it rarely starts on a sample
    static let stepSamples = Int(step * rate)

    let kind: Kind
    /// Where RPM is heading and how fast it gets there (seconds).
    var rpmTarget: Double
    var settling = 0.7
    /// Share of full power: loudness. About 0.12 at idle, 0.35 at run-up, 0.7 in cruise.
    var power = 0.35
    /// Loudness of the wind against cruise at 110 knots.
    var wind = 0.2
    /// A cylinder that does not fire, by firing order.
    var deadCylinder: Int?
    private(set) var rpm: Double

    private var random: SimRandom
    private let strength: [Double], blade: [Double]
    private let exhaust: [SimPulse], prop: SimPulse
    private var ahead = [Float](repeating: 0, count: 8_192)      // sound already on its way, from `at`
    private var at = 0
    private var revs = 0.0, nextFire = 0, nextBlade = 0
    private var wander = 0.0, gustAt = 0

    /// `tailpipes` 1 = every cylinder reaches the cabin the same way; 2 = left and right stacks do not,
    /// which looks like a rough engine even when it is healthy.
    init(_ kind: Kind, seed: UInt64, tailpipes: Int = 1, rpm: Double) {
        var r = SimRandom(seed)
        self.kind = kind
        self.rpm = rpm
        rpmTarget = rpm
        strength = (0..<kind.spec.cylinders).map { _ in 1 + 0.04 * r.gauss() }
        blade = (0..<kind.spec.propBlades).map { _ in 1 + 0.03 * r.gauss() }
        let shared = SimPulse.cabin(&r), left = SimPulse.cabin(&r), right = SimPulse.cabin(&r)
        exhaust = [left, right].map { own in
            SimPulse(SimPulse.exhaust, through: tailpipes == 1 ? shared : zip(shared, own).map { 0.75 * $0 + 0.66 * $1 })
        }
        prop = SimPulse(SimPulse.blade, through: SimPulse.cabin(&r))
        gustAt = Int(r.uniform() * Double(SimEngine.gale.count))
        random = r
    }

    /// Time passes with nobody listening.
    func skip() { settle() }

    private func settle() {
        rpm += (rpmTarget - rpm) * (1 - exp(-SimEngine.step / settling))
        let keep = exp(-SimEngine.step / 4)
        wander = keep * wander + 4 * (1 - keep * keep).squareRoot() * random.gauss()
    }

    /// The next `step` of sound.
    func render(into out: inout [Float]) {
        if at + 2 * SimEngine.stepSamples + SimPulse.taps > ahead.count { moveToFront() }
        settle()
        let turned = (rpm + wander) / 60 * SimEngine.step
        let perRev = Double(kind.spec.cylinders) / 2, blades = kind.spec.bladePassOrder
        while Double(nextFire) / perRev < revs + turned {
            let c = nextFire % kind.spec.cylinders
            let level = strength[c] * (1 + 0.03 * random.gauss()) * power / 0.75 * (c == deadCylinder ? 0.15 : 1)
            add(exhaust[kind.stack[c]], after: (Double(nextFire) / perRev - revs) / turned, level)
            nextFire += 1
        }
        while Double(nextBlade) / blades < revs + turned {
            let level = 0.55 * blade[nextBlade % kind.spec.propBlades] * (0.4 + 0.6 * power / 0.75)
            add(prop, after: (Double(nextBlade) / blades - revs) / turned, level)
            nextBlade += 1
        }
        revs += turned
        let loud = Float(0.1 * wind)
        for i in 0..<SimEngine.stepSamples {
            out[i] = ahead[at] + loud * SimEngine.gale[gustAt]
            ahead[at] = 0
            at += 1
            gustAt = gustAt + 1 == SimEngine.gale.count ? 0 : gustAt + 1
        }
    }

    /// 15 seconds of wind, strongest below 180 Hz. Played in a loop, to keep the tests quick.
    private static let gale: [Float] = {
        var r = SimRandom(5), rumble = 0.0
        return (0..<60_001).map { _ in
            let w = r.gauss()
            rumble += 0.246 * (w - rumble)
            return Float(3 * rumble + 0.35 * w)
        }
    }()

    private func moveToFront() {
        let left = ahead.count - at
        for i in 0..<left { ahead[i] = ahead[at + i] }
        for i in left..<ahead.count { ahead[i] = 0 }
        at = 0
    }

    /// `after` = how far into this step the pulse starts, 0...1.
    private func add(_ p: SimPulse, after share: Double, _ level: Double) {
        let t = max(0, share) * Double(SimEngine.stepSamples)
        var first = Int(t.rounded(.up)), phase = Int(((Double(first) - t) * Double(SimEngine.phases)).rounded())
        if phase == SimEngine.phases { phase = 0; first -= 1 }
        var g = Float(level)
        p.samples.withUnsafeBufferPointer { src in
            ahead.withUnsafeMutableBufferPointer { dst in
                let d = dst.baseAddress! + at + max(0, first)
                vDSP_vsma(src.baseAddress! + phase * SimPulse.taps, 1, &g, d, 1, d, 1, vDSP_Length(SimPulse.taps))
            }
        }
    }

    /// One pulse as it arrives at the iPad, stored at every sub-sample phase.
    private struct SimPulse {
        static let fine = SimEngine.rate * Double(SimEngine.phases)
        static let ring = 0.07              // seconds for a small cabin to go quiet
        static let taps = 400
        let samples: [Float]                // [phase * taps + n]

        static let exhaust: [Double] = (0..<Int(0.02 * fine)).map { let t = Double($0) / fine; return exp(-t / 0.001) - 0.25 * exp(-t / 0.004) }
        static let blade: [Double] = (0..<Int(0.012 * fine)).map {
            let x = (Double($0) / fine - 0.006) / 0.0011
            return -x * exp(-x * x / 2)
        }
        /// Decaying noise: some frequencies ring, others vanish.
        static func cabin(_ r: inout SimRandom) -> [Double] {
            let n = Int(ring * fine)
            var h = (0..<n).map { exp(-6.91 * Double($0) / Double(n)) * r.gauss() }
            let size = h.reduce(0) { $0 + $1 * $1 }.squareRoot()
            for i in 0..<n { h[i] /= size }
            return h
        }
        /// Below 1.7 kHz only: the 4 kHz microphone hears nothing above 2.
        private static let lowPass: [Double] = {
            let half = 80, cut = 1_700 / fine
            let h = (-half...half).map { m -> Double in
                let x = 2 * Double.pi * cut * Double(m)
                return (m == 0 ? 2 * cut : 2 * cut * sin(x) / x) * (0.5 + 0.5 * cos(.pi * Double(m) / Double(half + 1)))
            }
            let sum = h.reduce(0, +)
            return h.map { $0 / sum }
        }()
        private static func convolve(_ a: [Double], _ b: [Double]) -> [Double] {
            var y = [Double](repeating: 0, count: a.count + b.count - 1)
            y.withUnsafeMutableBufferPointer { y in
                for i in 0..<a.count {
                    var g = a[i]
                    vDSP_vsmaD(b, 1, &g, y.baseAddress! + i, 1, y.baseAddress! + i, 1, vDSP_Length(b.count))
                }
            }
            return y
        }

        init(_ source: [Double], through cabin: [Double]) {
            var path = cabin
            path[0] += 0.7                  // the direct sound
            let y = SimPulse.convolve(SimPulse.convolve(source, SimPulse.lowPass), path)
            var s = [Float](repeating: 0, count: SimPulse.taps * SimEngine.phases)
            for p in 0..<SimEngine.phases {
                for n in 0..<SimPulse.taps where n * SimEngine.phases + p < y.count {
                    s[p * SimPulse.taps + n] = Float(y[n * SimEngine.phases + p])
                }
            }
            samples = s
        }
    }
}

/// Test-only: somebody talks. A voice has tones as an engine has them, but they never stay.
struct SimVoice {
    private var r: SimRandom, turn = 0.0, pitch = 80.0

    init(seed: UInt64) { r = SimRandom(seed) }

    mutating func say(_ samples: Int) -> [Float] {
        (0..<samples).map { n -> Float in
            if n % 400 == 0 { pitch = min(max(pitch + 5 * r.gauss(), 60), 110) }
            turn += pitch / PowerplantDSP.sampleRate
            return Float((1...6).reduce(0) { $0 + sin(2 * .pi * Double($1) * turn) / Double($1) } * 0.1 + 0.005 * r.gauss())
        }
    }
}

/// SplitMix64: small, and the same on every device.
struct SimRandom {
    private var state: UInt64
    /// Scrambled, because the state moves on by a fixed step: seeds 1 and 2 as they are would give the same
    /// numbers, one place apart.
    init(_ seed: UInt64) { state = SimRandom.scramble(seed &+ 0x9E37_79B9_7F4A_7C15) }
    private static func scramble(_ v: UInt64) -> UInt64 {
        var z = v
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// 0..<1
    mutating func uniform() -> Double {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        return Double(SimRandom.scramble(state) >> 11) / 9_007_199_254_740_992
    }
    mutating func gauss() -> Double {
        (-2 * log(max(uniform(), 1e-300))).squareRoot() * cos(2 * .pi * uniform())
    }
}

/// The microphone, played by a `SimEngine`. It can refuse to start, or stop by itself.
final class SimMicrophone: EngineMicrophone {
    let buffer = EngineCaptureBuffer()
    var raw: EngineRawBuffer?
    /// What brings the sound at a device's own rate (`EngineRecorderTests`); nil = it comes at the listener's.
    var hardware: SimHardware?
    var rawRate: Int { hardware == nil ? Int(PowerplantDSP.sampleRate) : 48_000 }
    let details = ["port": "simulated"]
    private(set) var isRunning = false
    private(set) var starts = 0
    /// How long it was open.
    private(set) var openSeconds = 0.0
    /// Times the pilot would have been asked, had they never answered.
    private(set) var asked = 0
    var refusal: String?
    /// Stops by itself after this many seconds.
    var diesAfter = Double.infinity
    /// Runs, but brings nothing.
    var isDead = false
    /// The loudest sample it can take. Louder ones are cut off.
    var fullScale = Float.infinity
    /// 0 = it brings zeros.
    var gain: Float = 1
    /// The app has one audio session, which live transcription uses too.
    var sessionIsActive = false
    /// How often it was given back. A headset can click each time.
    private(set) var releases = 0
    private var holdsSession = false
    private var openFor = 0.0

    func askPermission(for listener: EngineListener) { asked += 1 }
    func start() -> String? {
        starts += 1
        guard refusal == nil else { return refusal }
        isRunning = true
        holdsSession = true
        sessionIsActive = true
        openFor = 0
        hardware?.open()
        return nil
    }
    func stop(releasingSession: Bool) {
        isRunning = false
        if releasingSession && holdsSession { sessionIsActive = false; holdsSession = false; releases += 1 }
    }
    /// A phone call, or a headset plugged in: it stops by itself and still holds the session.
    func die() { isRunning = false }

    /// One step of sound, once the hardware has had a moment to open.
    func hear(_ sound: [Float]) {
        openFor += SimEngine.step
        openSeconds += SimEngine.step
        let samples = gain == 1 ? sound : sound.map { gain * $0 }
        if openFor > 0.2 && !isDead, let hardware { hardware.hear(samples)
        } else if openFor > 0.2 && !isDead {
            let cut = samples.contains { abs($0) >= fullScale }
            let heard = cut ? samples.map { min(max($0, -fullScale), fullScale) } : samples
            heard.withUnsafeBufferPointer { buffer.write($0, clipped: cut); raw?.write($0) }
        }
        if openFor >= diesAfter { die() }
    }
}

final class SimDevice: DeviceConditions {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var inputs = ListenerPowerPolicy.Inputs()
    private(set) var screenStaysOn = false
    /// Which way is down, in g. nil: a device that cannot say.
    var gravity: SIMD3<Double>?
    private(set) var isSensing = false
    var isVoiceOverOn = false
    var date: Date { now }
    func powerInputs() -> ListenerPowerPolicy.Inputs { inputs }
    func keepScreenOn(_ on: Bool) { screenStaysOn = on }
    func acceleration() -> SIMD3<Double>? { isSensing = true; return gravity }
    func stopSensing() { isSensing = false }
}

/// Settings in memory. Those of a suite would leave a file for each test.
final class SettingsInMemory: UserDefaults {
    private var all: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { all[key] = value }
    override func object(forKey key: String) -> Any? { all[key] }
    override func string(forKey key: String) -> String? { all[key] as? String }
    override func stringArray(forKey key: String) -> [String]? { all[key] as? [String] }
}

extension EngineFlightMonitor {
    /// With its own folder and its own settings: nothing of it stays on the simulator. `settings`: those of the app before its last end.
    static func forTests(_ folder: URL? = nil, mode: EngineFlightMode = .off, log: EngineFlightLog? = nil, settings: UserDefaults? = nil) -> EngineFlightMonitor {
        let place = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("EngineFlight-" + UUID().uuidString, isDirectory: true)
        let m = EngineFlightMonitor(store: EngineFlightStore(directory: place), log: log, settings: settings ?? SettingsInMemory(suiteName: nil) ?? .standard)
        m.mode = mode
        return m
    }
}

/// An airplane with an iPad in it. `run` moves the clock, plays the engine into the microphone and
/// ticks the listener when its timer would, up to 20% late as iOS allows.
@MainActor
final class SimCockpit: EngineListenerContext {
    let engine: SimEngine
    /// The other engine of a twin.
    let other: SimEngine?
    let mic = SimMicrophone()
    let device = SimDevice()
    let listener: EngineListener
    let aircraft: AircraftProfile
    /// What the app knows of the flight: at first it stands on the ground.
    var engineListenerConditions = SimCockpit.parked
    static let parked = FlightConditions(groundKt: 0, altitudeFt: 1_000, heightFt: 0)
    nonisolated static let cruise = FlightConditions(groundKt: 110, altitudeFt: 5_500, heightFt: 4_500)
    var engineListenerMicBusy = false
    /// The flight plan of the app: a pilot can clear it in flight, or file an airplane that nobody can listen to.
    var isFiled = true, filesAnother = false
    /// The only airplane in the hangar that can be listened to.
    var engineListenerOnly: AircraftProfile?
    /// The app does not get to run: the microphone goes on, and nobody takes the sound.
    var isStuck = false
    var engineListenerFiled: AircraftProfile? { !isFiled ? nil : filesAnother ? Self.stranger : aircraft }
    static let stranger = AircraftProfile(callsign: "N999", type: "C182")
    private var block = [Float](repeating: 0, count: SimEngine.stepSamples), otherBlock: [Float]
    private var untilTick = 0.0
    private var random = SimRandom(3)

    init(_ engine: SimEngine, other: SimEngine? = nil, flight: EngineFlightMonitor? = nil, recorder: EngineRecorder? = nil) {
        self.engine = engine
        self.other = other
        otherBlock = block
        var a = AircraftProfile(), spec = engine.kind.spec
        spec.engineCount = other == nil ? 1 : 2
        a.powerplant = spec
        aircraft = a
        mic.raw = recorder?.raw
        listener = EngineListener(mic: mic, device: device, recorder: recorder, flight: flight ?? .forTests(), isBuiltIn: true, inFlightAllowed: flight != nil)
        listener.signal = { _, _ in }       // no sound on the computer that tests
        listener.context = self
    }

    /// Runs for `seconds`, or until `done`. Returns the seconds it ran.
    @discardableResult
    func run(_ seconds: Double, until done: () -> Bool = { false }) -> Double {
        var t = 0.0
        while t < seconds - 1e-6 && !done() {
            t += SimEngine.step
            device.now += SimEngine.step
            if mic.isRunning {
                engine.render(into: &block)
                if let other {
                    other.render(into: &otherBlock)
                    for i in 0..<block.count { block[i] += otherBlock[i] }
                }
                mic.hear(block)
            } else { engine.skip(); other?.skip() }
            untilTick -= SimEngine.step
            let interval = listener.tickInterval
            guard interval > 0 && !isStuck else { continue }
            untilTick = min(untilTick, interval * 1.2)
            if untilTick <= 0 { listener.tick(); untilTick = listener.tickInterval * (1 + 0.2 * random.uniform()) }
        }
        return t
    }
}
