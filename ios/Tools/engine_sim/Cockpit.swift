import Accelerate
import Foundation

/// Everything that the device hears. The flight sets what the airplane does, and `render` makes the sound of it, a tenth of a second at a time.
/// How loud things are is an estimate, unless a source is given.
final class Cockpit {
    static let step = 0.1, stepSamples = Int(step * PowerplantDSP.sampleRate)

    /// A steady tone: an instrument, a gyro, the motor of a pump.
    struct Hum {
        let hertz: Double, level: Double
        var phase: Double, isOn = true, next = Double.infinity

        mutating func play(into out: inout [Float]) {
            let w = hertz / PowerplantDSP.sampleRate
            if isOn { for i in out.indices { out[i] += Float(level * sin(2 * .pi * (phase + w * Double(i)))) } }
            phase = (phase + w * Double(out.count)).truncatingRemainder(dividingBy: 1)
        }
    }

    let airplane: Airplane, cabin: Cabin, engine: EngineSound
    /// How far the first firing tone stands above the noise in one hertz beside it, in cruise, dB.
    let toneToNoise: Double
    private(set) var time = 0.0

    // What the flight sets: airspeed, loudness of the air (1 = in cruise), whether a window is open and whether it rains (0 or 1).
    var airspeed = 0.0, air = 0.0, window = 0.0, rain = 0.0
    /// The device is in somebody's hand.
    var isHeld = false
    var voicesPerHour = 40.0
    /// The fuel pump: one of the scenes switches it on.
    var motor: [Hum] = [], isMotorOn = false
    /// One of the odd sounds opens a door: its rumble, and how much louder the air is.
    var doorRumble = 0.0, doorAir = 1.0

    private(set) var isSpeaking = false
    private var random: SimRandom
    private var gain = 1.0, sinceTuned = 0.0, thump = 0.0
    private var hums: [Hum] = []
    /// A seal that leaks; 0: none does.
    private let whistle: Double
    private var whistled = (last: 0.0, before: 0.0)
    /// Above this level the microphone is overdriven, hard or soft. Most are not.
    private let ceiling: Double, isSoft: Bool
    private var skinAt: Int, rumbleAt: Int, hissAt: Int
    private let voiceLevel: Double
    private var voice: [Float] = [], voiceAt = 0, voiceGain: Float = 0, nextVoice = 0.0
    private(set) var oddSounds: [OddSound] = []

    init(_ airplane: Airplane, seed: UInt64, oddSounds names: [String]) {
        var r = SimRandom(seed)
        self.airplane = airplane
        let volume = r.range(0.7, 1.6)
        cabin = Cabin(volume: volume, &r)
        engine = EngineSound(airplane, cabin: cabin, &r)
        toneToNoise = r.range(14, 30)
        voiceLevel = r.range(-14, 3)
        let beat = EngineSound.beat
        for _ in 0..<r.below(4) { hums.append(Hum(hertz: r.range(60, 900), level: beat * amplitude(r.range(-42, -14)), phase: r.uniform())) }
        // Gyros: 8,000 to 15,000 RPM, up to 15 dB above the noise in one hertz.
        for _ in 0..<r.below(3) {
            hums.append(Hum(hertz: r.range(133, 250), level: beat * amplitude(-toneToNoise + r.range(-3, 15)), phase: r.uniform()))
        }
        for h in hums.indices { hums[h].isOn = r.chance(0.8) }
        for h in hums.indices { hums[h].next = r.wait(perHour: 1.5) }
        whistle = r.chance(0.3) ? amplitude(-toneToNoise + r.range(14, 26)) * beat : 0
        ceiling = r.chance(0.15) ? r.range(0.12, 0.35) : .infinity
        isSoft = r.chance(0.5)
        skinAt = r.below(Noise.count)
        rumbleAt = r.below(Noise.count)
        hissAt = r.below(Noise.count)
        random = r.fork()
        nextVoice = random.wait(perHour: voicesPerHour)
        oddSounds = OddSound.make(names, self, seed: seed)
    }

    /// Somebody moves the device. `same` 1: it stays where it was, 0: somewhere else.
    func move(same: Double) {
        cabin.move(same: same, &random)
        gain = min(max(gain * amplitude(5 * (1 - same) * random.gauss()), 0.3), 3)
        thump = 1
        engine.tune(cabin)
        for o in oddSounds { o.tune(cabin) }
        sinceTuned = 0
    }

    /// Somebody leans over, a bag is put down: the sound changes a little, and the device does not feel it.
    func nudge(same: Double) { cabin.move(same: same, &random) }

    /// Time passes, and the microphone is off.
    func skip() {
        time += Cockpit.step
        engine.skip(Cockpit.step)
        for o in oddSounds { o.skip(self) }
        thump *= 0.86
        cabin.breathe(Cockpit.step, &random)
        sinceTuned += Cockpit.step
        if nextVoice < time { nextVoice = time + random.wait(perHour: voicesPerHour) }
    }

    func render(into out: inout [Float]) {
        if let holes = oddSounds.lazy.compactMap({ $0 as? Holes }).first { holes.fill(&out, self) } else { renderStep(into: &out) }
    }

    func renderStep(into out: inout [Float]) {
        for i in out.indices { out[i] = 0 }
        for o in oddSounds { o.step(self) }
        tuneNowAndThen()
        engine.render(into: &out)
        for o in oddSounds { o.addEngine(into: &out, self) }
        addAir(into: &out)
        for h in hums.indices {
            if time >= hums[h].next { hums[h].isOn.toggle(); hums[h].next = time + random.wait(perHour: 1.5) }
            hums[h].play(into: &out)
        }
        if isMotorOn { for m in motor.indices { motor[m].play(into: &out) } }
        if whistle > 0 && air > 0.3 { addWhistle(into: &out) }
        speak(into: &out)
        if thump > 0.01 {
            for i in out.indices { out[i] += Float(0.06 * thump * random.gauss() * (random.chance(0.02) ? 6 : 1)) }
            thump *= 0.86
        }
        for o in oddSounds { o.add(into: &out, self) }
        for i in out.indices { out[i] *= Float(gain) }
        if ceiling.isFinite {
            let c = Float(ceiling)
            for i in out.indices { out[i] = isSoft ? c * tanhf(out[i] / c) : min(max(out[i], -c), c) }
        }
        for o in oddSounds { o.record(&out, self) }
        time += Cockpit.step
    }

    /// The cabin changes all the time: new pulses every second, and more often in a hand, which never holds still.
    private func tuneNowAndThen() {
        sinceTuned += Cockpit.step
        guard sinceTuned >= (isHeld ? 0.4 : 1) else { return }
        cabin.breathe(sinceTuned, &random)
        if isHeld { cabin.move(same: 0.97, &random); gain *= amplitude(0.4 * random.gauss()) }
        engine.tune(cabin)
        for o in oddSounds where o.isOn { o.tune(cabin) }
        sinceTuned = 0
    }

    private func addAir(into out: inout [Float]) {
        let density = EngineSound.beat * amplitude(-toneToNoise)
        let skin = Float(density * air * doorAir), rumble = Float(density * 8 * max(window, doorRumble))
        let hiss = Float(density * (0.12 * air + 2.2 * rain) + 2e-5)
        for i in out.indices {
            out[i] += skin * Noise.skin[skinAt] + rumble * Noise.rumble[rumbleAt] + hiss * Noise.hiss[hissAt]
            skinAt = (skinAt + 1) % Noise.count
            rumbleAt = (rumbleAt + 1) % Noise.count
            hissAt = (hissAt + 1) % Noise.count
        }
    }

    /// Noise in a narrow band that follows the airspeed.
    private func addWhistle(into out: inout [Float]) {
        let rate = PowerplantDSP.sampleRate, w = 2 * .pi * (636 + 2.1 * airspeed) / rate
        let q = exp(-.pi * 8 / rate), c = 2 * q * cos(w), q2 = q * q
        let size = whistle / ((1 + q2) / ((1 - q2) * (1 + q2 * q2 - 2 * q2 * cos(2 * w)))).squareRoot()
        for i in out.indices {
            let y = random.gauss() + c * whistled.last - q2 * whistled.before
            whistled = (y, whistled.last)
            out[i] += Float(size * y)
        }
    }

    private func speak(into out: inout [Float]) {
        if voice.isEmpty {
            isSpeaking = false
            guard time >= nextVoice else { return }
            voice = random.pick(Noise.voices)
            voiceAt = 0
            voiceGain = Float(0.08 * amplitude(voiceLevel + 3 * random.gauss()))
        }
        isSpeaking = true
        for i in out.indices where voiceAt < voice.count { out[i] += voiceGain * voice[voiceAt]; voiceAt += 1 }
        if voiceAt >= voice.count { voice = []; nextVoice = time + random.wait(perHour: voicesPerHour) }
    }
}
