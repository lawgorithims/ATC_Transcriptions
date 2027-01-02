import Accelerate
import Foundation

/// A sound that ordinary flights do not have, or something that happens to the microphone. It draws its own random numbers, so the flight itself is
/// the same one as without it. Levels are RMS against the first firing tone in cruise (`EngineSound.beat`), so -20 dB is about 75 dB SPL. All of them
/// are estimates.
class OddSound {
    var random: SimRandom
    var isOn = false
    /// What it is in this flight, for `--looks`.
    var about = ""

    required init(_ random: SimRandom) { self.random = random }

    /// Before the flight.
    func begin(_ cockpit: Cockpit) {}
    /// At the start of each step that is heard.
    func step(_ cockpit: Cockpit) {}
    func tune(_ cabin: Cabin) {}
    /// A second engine, any other sound, and what the microphone makes of all of it.
    func addEngine(into out: inout [Float], _ cockpit: Cockpit) {}
    func add(into out: inout [Float], _ cockpit: Cockpit) {}
    func record(_ out: inout [Float], _ cockpit: Cockpit) {}
    /// A step that nobody hears.
    func skip(_ cockpit: Cockpit) {}

    /// Each with the number that its random numbers begin with.
    static let all: [(name: String, type: OddSound.Type, seed: UInt64)] = [
        ("fans-and-pumps", FansAndPumps.self, 1), ("accessory", Accessory.self, 2), ("rattle", Rattle.self, 3), ("music", Music.self, 4),
        ("radio", Radio.self, 5), ("shower-or-vent", ShowerOrVent.self, 6), ("wind", Wind.self, 7), ("taps", Taps.self, 8), ("phone", Phone.self, 9),
        ("wingman", Wingman.self, 21), ("open-door", OpenDoor.self, 22), ("microphone", Microphone.self, 23), ("holes", Holes.self, 24),
    ]

    static func make(_ names: [String], _ cockpit: Cockpit, seed: UInt64) -> [OddSound] {
        all.filter { names.contains($0.name) }.map {
            let sound = $0.type.init(SimRandom(seed &* 1_299_709 &+ $0.seed &* 15_485_863))
            sound.begin(cockpit)
            return sound
        }
    }
}

/// Something that goes on and off by itself: from `first` seconds on, and off and on for so many minutes on average.
private struct OnOff {
    private(set) var isOn = false
    private var next: Double
    private let off: Double, on: Double

    init(first: Double = 200, off: Double, on: Double, _ random: inout SimRandom) {
        self.off = off
        self.on = on
        next = first + random.wait(perHour: 60 / off)
    }

    mutating func step(_ time: Double, _ random: inout SimRandom) -> Bool {
        while time >= next { isOn.toggle(); next += max(5, random.wait(perHour: 60 / (isOn ? on : off))) }
        return isOn
    }
}

/// Tones whose phases go on from step to step.
private struct Tones {
    private var phases: [Double]

    init(_ count: Int = 0, _ random: inout SimRandom) { phases = (0..<count).map { _ in random.uniform() } }

    /// Tone `i`, from the first frequency and peak level to the second.
    mutating func add(_ i: Int, hertz: (Double, Double), level: (Double, Double), into out: inout [Float]) {
        let n = Double(out.count)
        var phase = phases[i], angles = [Float](repeating: 0, count: out.count)
        for k in out.indices {
            angles[k] = Float(2 * Double.pi * phase)
            phase += (hertz.0 + (hertz.1 - hertz.0) * Double(k) / n) / PowerplantDSP.sampleRate
        }
        phases[i] = phase - phase.rounded(.down)
        let sines = vForce.sin(angles)
        for k in out.indices { out[k] += sines[k] * Float(level.0 + (level.1 - level.0) * Double(k) / n) }
    }

    mutating func skip(_ i: Int, _ turns: Double) { phases[i] = phases[i] + turns - (phases[i] + turns).rounded(.down) }
}

/// Takes away what is below a frequency, or what is above it: 12 dB an octave.
private struct TwoPoles {
    private let gain: Double, middle: Double, b1: Double, b2: Double
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    init(_ hertz: Double, keepsHigh: Bool) {
        let k = tan(.pi * hertz / PowerplantDSP.sampleRate), d = 1 + 2.squareRoot() * k + k * k
        gain = keepsHigh ? 1 / d : k * k / d
        middle = keepsHigh ? -2 : 2
        b1 = 2 * (k * k - 1) / d
        b2 = (1 - 2.squareRoot() * k + k * k) / d
    }

    mutating func pass(_ x: Double) -> Double {
        let y = gain * (x + middle * x1 + x2) - b1 * y1 - b2 * y2
        (x1, x2, y1, y2) = (x, x1, y, y1)
        return y
    }

    static func cut(below hertz: Double, _ x: [Double]) -> [Double] {
        var filter = TwoPoles(hertz, keepsHigh: true)
        return x.map { filter.pass($0) }
    }
}

/// The peak of a tone at this level.
private func peak(_ dB: Double) -> Double { 2.squareRoot() * EngineSound.beat * amplitude(dB) }
/// The levels of some lines against each other, so that the loudest of them gets this level.
private func peaks(_ lines: [(order: Double, dB: Double)], loudest: Double) -> [(order: Double, peak: Double)] {
    let most = lines.map { $0.dB }.max() ?? 0
    return lines.map { ($0.order, peak(loudest + $0.dB - most)) }
}

// MARK: - machines

/// One to three fans (avionics, a mount that cools the device), electric pumps or inverters. They are switched on and off, wander by a few
/// thousandths within seconds, and drift by up to 5% within minutes, as motors do. The loudest tone of each: -32 to -8 dB.
final class FansAndPumps: OddSound {
    private struct Machine {
        let hertz: Double, lines: [(order: Double, peak: Double)], first: Int, wander: Double, drift: Double, period: Double, phase: Double
        var onOff: OnOff, unrest = Wander(), gain = 0.0, lastHertz = 0.0

        /// It takes some seconds to come up to speed.
        func speed(_ time: Double) -> Double {
            hertz * (1 + wander * unrest.value + drift * sin(phase + 2 * .pi * time / period)) * (0.3 + 0.7 * min(1, gain * 1.02))
        }
    }
    private var machines: [Machine] = [], tones: Tones?

    override func begin(_ cockpit: Cockpit) {
        var count = 0
        for _ in 0..<1 + random.below(3) {
            machines.append(machine(first: count))
            count += machines.last!.lines.count
        }
        tones = Tones(count, &random)
    }

    private func machine(first: Int) -> Machine {
        let dice = random.uniform(), level = random.range(-32, -8)
        var drift = random.range(0, 0.05), hertz = 0.0, lines: [(order: Double, dB: Double)] = [], wander = 0.0
        if dice < 0.5 {             // a fan at 3,000 to 12,000 RPM: once a turn, twice, and with its blades
            hertz = 50 * pow(4, random.uniform())
            let blades = random.pick([5.0, 7, 9])
            lines = [(1, random.range(-12, 0)), (2, random.range(-16, -3)), (3, random.range(-20, -6)), (blades, random.range(-8, 0)),
                     (2 * blades, random.range(-16, -4))]
            wander = random.range(0.001, 0.004)
        } else if dice < 0.8 {      // a pump or a blower
            hertz = 80 * pow(6, random.uniform())
            lines = (1...5).map { (Double($0), -random.range(2, 8) * Double($0 - 1) - random.range(0, 4)) }
            wander = random.range(0.001, 0.004)
        } else {                    // an inverter or a three-phase gyro, which holds its speed
            hertz = 400 * random.range(0.97, 1.03)
            lines = [(1, 0), (2, random.range(-14, -3)), (0.5, random.range(-20, -8))]
            wander = random.range(0.0001, 0.0006)
            drift *= 0.15
        }
        about += String(format: "tone of %.0f Hz, %.0f dB ", hertz, level)
        return Machine(hertz: hertz, lines: peaks(lines, loudest: level), first: first, wander: wander, drift: drift,
                       period: random.range(500, 2_400), phase: random.range(0, 6.28), onOff: OnOff(off: 8, on: 14, &random))
    }

    override func add(into out: inout [Float], _ cockpit: Cockpit) {
        for i in machines.indices {
            let goal = machines[i].onOff.step(cockpit.time, &random) ? 1.0 : 0, gain = machines[i].gain
            machines[i].unrest.step(Cockpit.step, memory: 3, &random)
            machines[i].gain += (goal - gain) * 0.08
            let m = machines[i], hertz = m.speed(cockpit.time), last = m.lastHertz > 0 ? m.lastHertz : hertz
            machines[i].lastHertz = hertz
            guard m.gain > 0.01 else { continue }
            for (k, l) in m.lines.enumerated() where l.order * hertz < 1_900 {
                tones?.add(m.first + k, hertz: (last * l.order, hertz * l.order), level: (l.peak * gain, l.peak * m.gain), into: &out)
            }
        }
        isOn = machines.contains { $0.gain > 0.1 }
    }

    override func skip(_ cockpit: Cockpit) {
        for i in machines.indices {
            let goal = machines[i].onOff.step(cockpit.time, &random) ? 1.0 : 0
            machines[i].unrest.step(Cockpit.step, memory: 3, &random)
            machines[i].gain += (goal - machines[i].gain) * (1 - exp(-Cockpit.step / 1.2))
            machines[i].lastHertz = machines[i].speed(cockpit.time)
            for (k, l) in machines[i].lines.enumerated() { tones?.skip(machines[i].first + k, l.order * machines[i].lastHertz * Cockpit.step) }
        }
    }
}

/// Something that the crank drives: a vacuum or hydraulic pump on a gear with six vanes, an alternator on a belt that slips with its load, the
/// compressor of an air conditioner behind a clutch, or a fuel pump, a mag drive or the like at a half or whole order. The load comes and goes, and
/// the sound with it: -28 to -8 dB loaded, and 6 to 20 dB less without load.
final class Accessory: OddSound {
    private var ratio = 1.0, lines: [(order: Double, peak: Double)] = [], phases: [Double] = [], isBelt = false
    private var load: OnOff?, idle = 1.0, gain = 1.0
    /// Turns of the belt's slip, and its share of the turns without and with load.
    private var slipped = 0.0, slip = 0.0, slipIdle = 0.0, slipLoaded = 0.0, lastTurn = 0.0

    override func begin(_ cockpit: Cockpit) {
        let dice = random.uniform(), level = random.range(-28, -8)
        var levels: [(order: Double, dB: Double)] = []
        if dice < 0.25 {
            ratio = random.chance(0.6) ? 1.3 : 1.545
            levels = (1...6).map { (Double($0), $0 == 6 ? 0 : $0 == 1 ? random.range(-14, -3) : random.range(-24, -8)) }
        } else if dice < 0.5 {
            ratio = random.range(1.7, 3.4)
            levels = [(1, random.range(-14, -2)), (2, random.range(-18, -5)), (3, random.range(-22, -8)), (6, 0), (12, random.range(-16, -4))]
        } else if dice < 0.75 {
            ratio = random.range(1.0, 1.7)
            let pistons = random.chance(0.5) ? 5.0 : 7
            levels = [(1, random.range(-12, -2)), (2, random.range(-16, -4)), (pistons, 0), (2 * pistons, random.range(-14, -2))]
        } else {
            ratio = random.pick([0.5, 1, 1, 1.5])
            levels = (1...8).map { (Double($0), $0 == 1 ? random.range(-6, 0) : -random.range(1, 5) * Double($0 - 1).squareRoot() * 2) }
        }
        isBelt = dice >= 0.25 && dice < 0.75
        lines = peaks(levels, loudest: level)
        phases = lines.map { _ in random.uniform() }
        idle = amplitude(-random.range(6, 20))
        gain = idle
        slipIdle = isBelt ? random.range(0, 0.004) : 0
        slipLoaded = isBelt ? random.range(0.004, 0.02) : 0
        load = OnOff(first: 300, off: 9, on: 9, &random)
        about = String(format: "accessory at %.2f times the crank, %.0f dB", ratio, level)
    }

    override func add(into out: inout [Float], _ cockpit: Cockpit) {
        let engine = cockpit.engine, turns = engine.turns, n = Double(out.count), before = (gain, slipped)
        isOn = load?.step(cockpit.time, &random) == true
        gain += ((isOn ? 1 : idle) - gain) * 0.2
        slip += ((isOn ? slipLoaded : slipIdle) - slip) * 0.2
        if lastTurn == 0 { lastTurn = turns[0] }
        slipped += (turns[turns.count - 1] - lastTurn) * slip * (isBelt ? 1 + 0.1 * random.gauss() : 0)
        lastTurn = turns[turns.count - 1]
        for (i, l) in lines.enumerated() where l.order * ratio * engine.actual / 60 < 1_900 {
            let order = l.order * ratio
            let sines = vForce.sin(turns.indices.map { k -> Float in
                let t = turns[k] * order - (before.1 + (slipped - before.1) * Double(k) / n) * order + phases[i]
                return Float(2 * Double.pi * (t - t.rounded(.down)))
            })
            for k in out.indices { out[k] += sines[k] * Float(l.peak * (before.0 + (gain - before.0) * Double(k) / n)) }
        }
    }

    override func skip(_ cockpit: Cockpit) {
        isOn = load?.step(cockpit.time, &random) == true
        gain = isOn ? 1 : idle
        slip = isOn ? slipLoaded : slipIdle
        slipped += cockpit.engine.actual / 60 * Cockpit.step * slip * (isBelt ? 1 + 0.1 * random.gauss() : 0)
        lastTurn = 0
    }
}

/// A loose part: a visor, a door seal, the cowling, a headset or the device's own mount. It is hit once a turn of the crank (45%), every second turn
/// (20%), once a turn of the prop (15%) or by each blade (20%), and rings at two or three frequencies of its own. The hits differ by 1 to 4 dB, come
/// up to 1.5 ms early or late, and some are left out. It comes and goes by itself, or rattles in one range of RPM only, or gets loose and stays so.
/// -26 to -8 dB: from a buzz that a pilot just hears to one that annoys.
final class Rattle: OddSound {
    private struct Ring { let gain: Double, c: Double, q2: Double; var y1 = 0.0, y2 = 0.0 }
    private enum When { case byItself(OnOff), inRange(ClosedRange<Double>), from(Double) }

    private var rings: [Ring] = [], perTurn = 1.0, isByBlades = false, spread = 0.0, late = 0.0, leftOut = 0.0, size = 0.0
    private var when = When.from(.infinity)
    /// How hard it is shaken, 1 = in cruise. At idle it is quiet.
    private var force = 1.0, isShaken = true, gain = 0.0, nextHit = -1.0
    private var hits = [Double](repeating: 0, count: Cockpit.stepSamples + 2)

    override func begin(_ cockpit: Cockpit) {
        let a = cockpit.airplane, rate = PowerplantDSP.sampleRate, dice = random.uniform(), level = random.range(-26, -8)
        perTurn = dice < 0.45 ? 1 : dice < 0.65 ? 0.5 : dice < 0.8 ? a.gear : a.gear * Double(a.blades)
        isByBlades = dice >= 0.8
        spread = random.range(0.1, 0.5)
        late = random.range(0.0001, 0.0015) * random.uniform()
        leftOut = random.chance(0.5) ? 0 : random.range(0, 0.2)
        for i in 0..<2 + random.below(2) {
            let hertz = i == 0 ? 80 * pow(6, random.uniform()) : 200 * pow(7, random.uniform()), w = 2 * .pi * hertz / rate
            let q = exp(-.pi * hertz / random.range(2, 14) / rate)
            rings.append(Ring(gain: (i == 0 ? 1 : amplitude(-random.range(0, 12))) * sin(w), c: 2 * q * cos(w), q2: q * q))
        }
        let other = random.uniform()
        if other >= 0.45 && other < 0.8 {
            let middle = random.range(0.9, 1.04), half = random.range(0.015, 0.04)
            when = .inRange((middle - half) * a.cruise...(middle + half) * a.cruise)
        } else if other >= 0.8 { when = .from(random.range(400, 2_400)) }
        let onOff = OnOff(off: 11, on: 7, &random)
        if other < 0.45 { when = .byItself(onOff) }
        size = EngineSound.beat * amplitude(level) / loudness(every: rate / (perTurn * a.cruise / 60))
        about = String(format: "rattle %.2f times a turn, %.0f dB", perTurn, level)
    }

    /// RMS of the ringing when it is hit every so many samples.
    private func loudness(every: Double) -> Double {
        var rings = rings, sum = 0.0, next = 0.0
        for k in 0..<12_000 {
            var hit = 0.0, y = 0.0
            if Double(k) >= next { hit = 1; next += every }
            for i in rings.indices { y += Rattle.ring(&rings[i], hit) }
            if k >= 4_000 { sum += y * y }
        }
        return (sum / 8_000).squareRoot()
    }

    private static func ring(_ r: inout Ring, _ hit: Double) -> Double {
        let y = r.gain * hit + r.c * r.y1 - r.q2 * r.y2
        (r.y1, r.y2) = (y, r.y1)
        return y
    }

    private func decide(_ cockpit: Cockpit) {
        let engine = cockpit.engine, turn = engine.actual / cockpit.airplane.cruise
        switch when {
        case .byItself(var onOff):
            isOn = onOff.step(cockpit.time, &random)
            when = .byItself(onOff)
        case .inRange(let range):
            let slack = isOn ? 0.004 * range.upperBound : 0
            isOn = engine.actual > range.lowerBound - slack && engine.actual < range.upperBound + slack
        case .from(let time): isOn = cockpit.time > time
        }
        force = turn * turn * (isByBlades ? 0.3 + 0.7 * min(1.3, engine.demand.power / 0.7) : 1)
        isShaken = force > (isShaken ? 0.45 : 0.55)
        if !isShaken { isOn = false }
    }

    override func add(into out: inout [Float], _ cockpit: Cockpit) {
        decide(cockpit)
        gain += ((isOn ? force : 0) - gain) * 0.25
        guard gain > 0.01 || abs(rings[0].y1) > 1e-6 else { nextHit = -1; return }
        hit(cockpit.engine.turns)
        for i in rings.indices { for k in out.indices { out[k] += Float(size * Rattle.ring(&rings[i], hits[k])) } }
    }

    /// The hits of this step, each shared between the two samples beside it.
    private func hit(_ turns: [Double]) {
        let n = turns.count, last = turns[n - 1], perSample = max(last - turns[0], 1e-6) / Double(n - 1)
        for i in hits.indices { hits[i] = i < 2 && nextHit >= 0 ? hits[n + i] : 0 }
        if nextHit < 0 { nextHit = (turns[0] * perTurn).rounded(.up) }
        while nextHit / perTurn <= last + perSample {
            let at = (nextHit / perTurn - turns[0]) / perSample + min(max(late * random.gauss(), -2.5 * late), 2.5 * late) * PowerplantDSP.sampleRate
            nextHit += 1
            if leftOut > 0 && random.chance(leftOut) { continue }
            let i = min(max(Int(at.rounded(.down)), 0), n), share = min(max(at - Double(i), 0), 1), size = gain * exp(spread * random.gauss())
            hits[i] += size * (1 - share)
            hits[i + 1] += size * share
        }
    }

    override func skip(_ cockpit: Cockpit) {
        decide(cockpit)
        gain = isOn ? force : 0
        nextHit = -1
        for i in rings.indices { rings[i].y1 = 0; rings[i].y2 = 0 }
    }
}

// MARK: - loudspeakers

/// What comes out of them, made once for the process. RMS 1.
private enum Recordings {
    /// Eight songs of a minute, each from a good loudspeaker, a small one, and an iPad or an open headset.
    static let songs = (0..<8).map { song(seed: UInt64(7_000 + $0)) }
    /// The voices of the simulation from a small loudspeaker or an open headset.
    static let podcast = Noise.voices.map { Noise.normal(TwoPoles.cut(below: 160, $0.map(Double.init))) }
    /// And through a radio: nothing below 300 Hz, held at one level, a little hiss, and the squelch at the end.
    static let radio = Noise.voices.enumerated().map { i, voice in
        var random = SimRandom(UInt64(8_000 + i)), level = 0.3
        var x = TwoPoles.cut(below: 300, voice.map(Double.init)).map { s in
            level += (abs(s) - level) * (abs(s) > level ? 0.02 : 0.0004)
            return s / max(level, 0.12) * 0.5 + 0.04 * random.gauss()
        }
        for _ in 0..<Int(random.range(0.08, 0.3) * PowerplantDSP.sampleRate) { x.append(0.5 * random.gauss()) }
        return Noise.normal(TwoPoles.cut(below: 300, x))
    }

    /// Chords, a bass, often kick and snare, and a voice or a lead.
    private static func song(seed: UInt64) -> [[Float]] {
        let rate = PowerplantDSP.sampleRate, seconds = 60.0
        var random = SimRandom(seed), x = [Double](repeating: 0, count: Int(seconds * rate)), bar = 0, time = 0.0
        let beat = 60 / random.range(68, 150), key = 110 * pow(2, Double(random.below(12)) / 12), isMinor = random.chance(0.5)
        let roots = random.pick([[0, 5, 7, 0], [0, 9, 5, 7], [9, 5, 0, 7]]), hasDrums = random.chance(0.75)
        let scale = isMinor ? [0, 3, 5, 7, 10, 12] : [0, 2, 4, 7, 9, 12]
        while time < seconds {
            let root = key * pow(2, Double(roots[bar % 4]) / 12)
            for step in [0.0, isMinor ? 3 : 4, 7] { play(&x, time, 2 * root * pow(2, step / 12), 4 * beat, 0.25, [1, 0.5, 0.3, 0.15, 0.1], 1.5) }
            for b in 0..<4 {
                let at = time + Double(b) * beat
                play(&x, at, root / 2, beat * 0.95, 0.6, [1, 0.6, 0.25, 0.1], 0.6)
                if hasDrums { drum(&x, at, isKick: b % 2 == 0, &random) }
                guard random.chance(0.7) else { continue }
                let late = random.chance(0.3) ? beat / 2 : 0, hertz = 2 * key * pow(2, Double(random.pick(scale)) / 12)
                play(&x, at + late, hertz, beat * random.range(0.5, 1.6), 0.5, [1, 0.8, 0.5, 0.35, 0.2, 0.1], 2, vibrato: 0.6)
            }
            time += 4 * beat
            bar += 1
        }
        return [45.0, 120, 250].map { Noise.normal(TwoPoles.cut(below: $0, x)) }
    }

    private static func play(_ x: inout [Double], _ at: Double, _ hertz: Double, _ seconds: Double, _ level: Double, _ partials: [Double],
                             _ decay: Double, vibrato: Double = 0) {
        let rate = PowerplantDSP.sampleRate, from = Int(at * rate)
        for (j, partial) in partials.enumerated() where hertz * Double(j + 1) < 1_900 {
            let w = 2 * .pi * hertz * Double(j + 1) / rate
            for k in 0..<max(0, min(x.count - from, Int(seconds * rate))) {
                let t = Double(k) / rate, rise = min(1, t / 0.01) * min(1, (seconds - t) / 0.03)
                x[from + k] += level * partial * rise * exp(-t / decay) * sin(w * Double(k) + vibrato * Double(j + 1) * sin(2 * .pi * 5.5 * t))
            }
        }
    }

    private static func drum(_ x: inout [Double], _ at: Double, isKick: Bool, _ random: inout SimRandom) {
        let from = Int(at * PowerplantDSP.sampleRate)
        for k in 0..<800 where from + k < x.count {
            let t = Double(k) / PowerplantDSP.sampleRate
            x[from + k] += isKick ? 1.6 * exp(-t / 0.07) * sin(2 * .pi * (55 * t + 4 * (1 - exp(-t / 0.03))))
                : exp(-t / 0.06) * (0.5 * random.gauss() + 0.6 * sin(2 * .pi * 185 * t))
        }
    }
}

/// Music (60%) or a podcast, for 10 to 60 minutes: -24 dB (an open headset beside the device) to 0 dB (a loudspeaker that is meant to be heard over
/// the engine).
final class Music: OddSound {
    private var gain: Float = 0, loudspeaker = 0, isMusic = false, from = 0.0, until = 0.0, item = 0, at = 0

    override func begin(_ cockpit: Cockpit) {
        let level = random.range(-24, 0)
        gain = Float(EngineSound.beat * amplitude(level))
        isMusic = random.chance(0.6)
        loudspeaker = random.below(3)
        from = random.range(150, 1_500)
        until = from + random.range(600, 3_600)
        item = random.below(1_000)
        about = String(format: "%@, %.0f dB", isMusic ? "music" : "podcast", level)
    }

    private var piece: [Float] { isMusic ? Recordings.songs[item % 8][loudspeaker] : Recordings.podcast[item % 24] }

    private func nextPiece() { item = isMusic ? item + (random.chance(0.3) ? 1 : 0) : random.below(1_000) }

    override func add(into out: inout [Float], _ cockpit: Cockpit) {
        isOn = cockpit.time >= from && cockpit.time < until
        guard isOn else { return }
        var x = piece
        for i in out.indices {
            if at >= 0 { out[i] += gain * x[at] }
            at += 1
            guard at >= x.count else { continue }
            nextPiece()
            x = piece
            at = isMusic ? 0 : -random.below(1_600)
        }
    }

    override func skip(_ cockpit: Cockpit) {
        guard cockpit.time >= from && cockpit.time < until else { return }
        at += Cockpit.stepSamples
        if at >= piece.count { nextPiece(); at = 0 }
    }
}

/// A radio on the cockpit's loudspeaker, or a handheld: six calls in ten minutes, and for 8 to 40 minutes it talks 35 to 80% of the time. While it
/// talks, -6 to +8 dB, because it has to be understood over the engine.
final class Radio: OddSound {
    private var level = 0.0, from = 0.0, until = 0.0, busy = 0.0, call: [Float] = [], at = 0, next = 0.0, gain: Float = 0

    override func begin(_ cockpit: Cockpit) {
        level = random.range(-6, 8)
        from = random.range(150, 1_500)
        until = from + random.range(500, 2_400)
        busy = random.range(0.35, 0.8)
        next = random.wait(perHour: 36)
        about = String(format: "radio, %.0f dB", level)
    }

    private func pause(_ time: Double) { next = time + random.wait(perHour: time >= from && time < until ? 3_600 / (3.8 * (1 / busy - 1)) : 36) }

    override func add(into out: inout [Float], _ cockpit: Cockpit) {
        if call.isEmpty && cockpit.time >= next {
            call = random.pick(Recordings.radio)
            at = 0
            gain = Float(EngineSound.beat * amplitude(level + 1.5 * random.gauss()))
        }
        isOn = !call.isEmpty
        guard isOn else { return }
        for i in out.indices where at < call.count { out[i] += gain * call[at]; at += 1 }
        if at >= call.count { call = []; pause(cockpit.time) }
    }

    override func skip(_ cockpit: Cockpit) {
        at += Cockpit.stepSamples
        if call.isEmpty ? cockpit.time > next : at >= call.count { call = []; pause(cockpit.time) }
    }
}

// MARK: - noise

/// A shower on the windshield, 6 to 22 dB over the noise of the air, that swells and fades. Or the cabin heat or a vent: a stream of air with a
/// hollow note of its duct (150 to 900 Hz), 6 to 20 dB over the noise beside it.
final class ShowerOrVent: OddSound {
    private var isShower = false, level = 0.0, hertz = 0.0, sharpness = 1.0
    private var onOff: OnOff?, gain = 0.0, swell = Wander(), at = 0, y1 = 0.0, y2 = 0.0

    override func begin(_ cockpit: Cockpit) {
        isShower = random.chance(0.5)
        level = random.range(6, isShower ? 22 : 20)
        hertz = 150 * pow(6, random.uniform())
        sharpness = random.range(4, 30)
        onOff = OnOff(off: 9, on: isShower ? 9 : 20, &random)
        at = random.below(Noise.count)
        about = isShower ? String(format: "shower, +%.0f dB", level) : String(format: "vent, %.0f Hz, +%.0f dB", hertz, level)
    }

    override func add(into out: inout [Float], _ cockpit: Cockpit) {
        gain += ((onOff?.step(cockpit.time, &random) == true ? 1 : 0) - gain) * 0.04
        swell.step(Cockpit.step, memory: 12, &random)
        isOn = gain > 0.1
        guard gain > 0.01 else { return }
        let density = EngineSound.beat * amplitude(-cockpit.toneToNoise)
        if isShower { addShower(into: &out, density * 0.5) } else { addVent(into: &out, density) }        // 0.5: what the air makes at 200 Hz
    }

    private func addShower(into out: inout [Float], _ density: Double) {
        let g = Float(density * amplitude(level + 3 * swell.value) * gain), hiss = Noise.hiss
        for i in out.indices { out[i] += g * hiss[at]; at = (at + 1) % hiss.count }
    }

    private func addVent(into out: inout [Float], _ density: Double) {
        let rate = PowerplantDSP.sampleRate, hiss = Noise.hiss, skin = Noise.skin
        let q = exp(-.pi * hertz / sharpness / rate), w = 2 * .pi * hertz / rate, c = 2 * q * cos(w), q2 = q * q
        let peak = 1 / ((1 - q) * (1 - 2 * q * cos(2 * w) + q2).squareRoot()), here = density / (1 + pow(hertz / 100, 2)).squareRoot() * 1.41
        let g = here * amplitude(level + 1.5 * swell.value) / peak * gain, low = Float(here * amplitude(level - 8) * gain)
        for i in out.indices {
            let y = Double(hiss[at]) + c * y1 - q2 * y2
            (y1, y2) = (y, y1)
            out[i] += Float(g * y) + low * skin[at]
            at = (at + 1) % hiss.count
        }
    }

    override func skip(_ cockpit: Cockpit) {
        gain += ((onOff?.step(cockpit.time, &random) == true ? 1 : 0) - gain) * (1 - exp(-Cockpit.step / 2.5))
        swell.step(Cockpit.step, memory: 12, &random)
    }
}

/// Wind straight on the microphone, from a vent or an open window: low, unsteady noise, -14 to +12 dB in all, in gusts of 3 to 8 dB.
final class Wind: OddSound {
    private var level = 0.0, size = 0.0, lasts = 1.0, highShare = 0.0, onOff: OnOff?, gain = 0.0, gust = Wander(), at = 0

    override func begin(_ cockpit: Cockpit) {
        level = random.range(-14, 12)
        size = random.range(0.35, 0.9)
        lasts = random.range(0.2, 1.2)
        highShare = random.range(0.05, 0.4)
        onOff = OnOff(off: 8, on: 16, &random)
        at = random.below(Noise.count)
        about = String(format: "wind, %.0f dB", level)
    }

    override func add(into out: inout [Float], _ cockpit: Cockpit) {
        gain += ((onOff?.step(cockpit.time, &random) == true ? 1 : 0) - gain) * 0.1
        let from = gain * exp(size * gust.value)
        gust.step(Cockpit.step, memory: lasts, &random)
        let to = gain * exp(size * gust.value), rumble = Noise.rumble, skin = Noise.skin
        let low = EngineSound.beat * amplitude(level) / 10          // the rumble has an RMS of about 10
        isOn = gain > 0.1
        guard gain > 0.01 else { return }
        for i in out.indices {
            let g = from + (to - from) * Double(i) / Double(out.count)
            out[i] += Float(g * low) * rumble[at] + Float(g * (low * highShare)) * skin[at]
            at = (at + 1) % rumble.count
        }
    }

    override func skip(_ cockpit: Cockpit) {
        gain = onOff?.step(cockpit.time, &random) == true ? 1 : 0
        gust.step(Cockpit.step, memory: lasts, &random)
    }
}

// MARK: - hands and phones

/// Somebody uses the device every five minutes, for 8 to 90 seconds: 1 to 4 taps a second with a finger, or a pencil that ticks and scratches. A tap
/// is a thud of the housing and its mount with a click. Its peak is -18 to +8 dB against that of the firing tone.
final class Taps: OddSound {
    private var level = 0.0, thud = 0.0, dies = 1.0, click = 0.0, isPencil = false, perSecond = 1.0
    private var until = -1.0, next = 0.0, wait = 0.0, sinceTap = Double.infinity, size = 0.0, scratches = 0.0, at = 0

    override func begin(_ cockpit: Cockpit) {
        level = random.range(-18, 8)
        thud = random.range(80, 260)
        dies = random.range(0.008, 0.03)
        click = random.range(500, 1_300)
        isPencil = random.chance(0.3)
        perSecond = isPencil ? random.range(3, 6) : random.range(1, 4)
        next = 150 + random.wait(perHour: 12)
        at = random.below(Noise.count)
        about = String(format: "%@, %.0f dB", isPencil ? "pencil" : "taps", level)
    }

    /// True when somebody begins just now.
    private func begins(_ time: Double) -> Bool {
        guard time >= next && time > until else { return false }
        until = time + random.range(8, 90)
        next = until + random.wait(perHour: 12)
        return true
    }

    override func add(into out: inout [Float], _ cockpit: Cockpit) {
        if begins(cockpit.time) { wait = 0 }
        isOn = cockpit.time < until
        let dt = 1 / PowerplantDSP.sampleRate, hiss = Noise.hiss
        for i in out.indices {
            wait -= dt
            if isOn && wait <= 0 {
                sinceTap = 0
                size = peak(level) * exp(0.35 * random.gauss())
                wait = 0.12 + random.wait(perHour: 3_600 * perSecond)
                scratches = isPencil ? random.range(0.05, 0.3) : 0
            }
            sinceTap += dt
            if sinceTap < 0.2 {
                let low = exp(-sinceTap / dies) * sin(2 * .pi * thud * sinceTap)
                let high = 0.6 * exp(-sinceTap / 0.004) * sin(2 * .pi * click * sinceTap)
                out[i] += Float(size * (low + high))
            }
            if sinceTap < scratches { out[i] += Float(0.02 * size) * hiss[at] * 6; at = (at + 1) % hiss.count }
        }
    }

    override func skip(_ cockpit: Cockpit) {
        _ = begins(cockpit.time)
        sinceTap = .infinity
    }
}

/// A phone on silent beside the device, about five times an hour: messages (two short buzzes, several in a row when the network comes back) and calls
/// (buzzes for 12 to 28 seconds, often tried again). 130 to 230 Hz with overtones where it lies on something hard, -16 to +8 dB.
final class Phone: OddSound {
    private var level = 0.0, hertz = 0.0, overtones = 0.0, on = 0.0, off = 0.0
    private var tones: Tones?, buzzes: [(from: Double, until: Double)] = [], next = 0.0, gain = 0.0, wander = Wander()

    override func begin(_ cockpit: Cockpit) {
        level = random.range(-16, 8)
        hertz = random.range(130, 230)
        overtones = random.range(-20, -2)
        on = random.range(0.4, 1)
        off = random.range(0.4, 2)
        next = 200 + random.wait(perHour: 5)
        tones = Tones(4, &random)
        about = String(format: "phone, %.0f dB", level)
    }

    private func plan(_ time: Double) {
        while let b = buzzes.first, b.until <= time { buzzes.removeFirst() }
        guard time >= next, buzzes.isEmpty else { return }
        var t = time
        if random.chance(0.5) {
            for _ in 0..<1 + random.below(6) { buzzes += [(t, t + 0.35), (t + 0.5, t + 0.85)]; t += random.range(2, 15) }
        } else {
            for _ in 0..<1 + random.below(3) {
                let end = t + random.range(12, 28)
                while t < end { buzzes.append((t, t + on)); t += on + off }
                t += random.range(4, 20)
            }
        }
        next = t + random.wait(perHour: 5)
    }

    override func add(into out: inout [Float], _ cockpit: Cockpit) {
        plan(cockpit.time)
        let goal = buzzes.first.map { cockpit.time >= $0.from - 0.05 } == true ? 1.0 : 0, before = gain
        gain += (goal - gain) * 0.8
        wander.step(Cockpit.step, memory: 0.5, &random)
        isOn = gain > 0.1
        guard gain > 0.01 || before > 0.01 else { return }
        let now = hertz * (1 + 0.006 * wander.value)
        for k in 1...4 where now * Double(k) < 1_900 {
            let level = peak(level) * amplitude(overtones * Double(k - 1))
            tones?.add(k - 1, hertz: (now * Double(k), now * Double(k)), level: (level * before, level * gain), into: &out)
        }
    }

    override func skip(_ cockpit: Cockpit) {
        plan(cockpit.time)
        gain = 0
    }
}

// MARK: - a door, another airplane, the microphone

/// A door pops open, or somebody opens a window, and two in three stay open until the landing. It rumbles, the air is 3 to 12 dB louder, the sound
/// takes another way to the device, and the exhaust on that side is 1 to 6 dB louder than before, and the other up to 2 dB quieter.
final class OpenDoor: OddSound {
    private var from = 0.0, until = 0.0, same = 1.0, levels = [1.0, 1.0], rumble = 0.0, louder = 1.0, change: [Double] = []

    override func begin(_ cockpit: Cockpit) {
        from = 200 + random.wait(perHour: 5)
        until = random.chance(0.65) ? .infinity : from + random.range(300, 1_500)
        same = random.range(0.6, 0.97)
        levels = [amplitude(random.range(1, 6)), amplitude(-random.range(0, 2))]
        if !random.chance(0.5) { levels.reverse() }
        rumble = random.range(0.5, 2)
        louder = amplitude(random.range(3, 12))
        about = "open door"
    }

    override func step(_ cockpit: Cockpit) {
        let isOpen = cockpit.time >= from && cockpit.time < until, cabin = cockpit.cabin
        guard isOpen != isOn else { return }
        isOn = isOpen
        if isOpen { change = cabin.place.map { same * $0 + (1 - same * same).squareRoot() * random.gauss() - $0 } }
        for k in cabin.place.indices { cabin.place[k] += isOpen ? change[k] : -change[k] }
        cockpit.engine.stackLevels = isOpen ? levels : [1, 1]
        cockpit.doorRumble = isOpen ? rumble : 0
        cockpit.doorAir = isOpen ? louder : 1
    }

    override func skip(_ cockpit: Cockpit) { step(cockpit) }
}

/// The wingman in a formation, 10 to 80 m away, for 5 to 50 minutes: mostly the same airplane at nearly the same RPM, and a throttle that never
/// rests. Its engine is 8 to 30 dB quieter than the one in front.
final class Wingman: OddSound {
    private var airplane: Airplane?, engine: EngineSound?, level = 0.0, from = 0.0, until = 0.0, offset = 0.0, work = 0.0
    private var hand = Wander(), away = Wander(), drift = Wander()

    override func begin(_ cockpit: Cockpit) {
        let own = cockpit.airplane, like = Airplane.known.filter { abs($0.cruiseKt - own.cruiseKt) < 25 && !$0.isRadial }
        let other = random.chance(0.7) || like.isEmpty ? own : random.pick(like)
        airplane = other
        engine = EngineSound(other, cabin: cockpit.cabin, &random)
        level = random.range(-30, -8)
        from = random.range(150, 1_500)
        until = from + random.range(300, 3_000)
        offset = 0.025 * random.gauss()
        work = random.range(10, 60)
        about = String(format: "wingman in %@, %.0f dB", other.name, level)
    }

    override func tune(_ cabin: Cabin) { engine?.tune(cabin) }

    private func fly(_ cockpit: Cockpit) {
        guard let airplane, let engine else { return }
        isOn = cockpit.time >= from && cockpit.time < until
        let lead = cockpit.engine.demand
        let rpm = airplane.name == cockpit.airplane.name ? lead.rpm : airplane.cruise * lead.rpm / cockpit.airplane.cruise
        engine.demand.rpm = rpm * (1 + offset + 0.008 * drift.step(Cockpit.step, memory: 60, &random))
            + work * airplane.cruise / 2_400 * hand.step(Cockpit.step, memory: 4, &random)
        engine.demand.power = lead.power
        engine.demand.flutter = 0.5
        away.step(Cockpit.step, memory: 8, &random)
    }

    override func addEngine(into out: inout [Float], _ cockpit: Cockpit) {
        fly(cockpit)
        guard isOn else { engine?.skip(Cockpit.step); return }
        var sound = [Float](repeating: 0, count: out.count)
        engine?.render(into: &sound)
        let gain = Float(amplitude(level + 2.5 * away.value))
        for i in out.indices { out[i] += gain * sound[i] }
    }

    override func skip(_ cockpit: Cockpit) {
        fly(cockpit)
        engine?.skip(Cockpit.step)
    }
}

/// One of these in each flight: a slow automatic gain, a fast limiter, a low cut that comes and goes, a finger or a case over the microphone, or a
/// gain that jumps by 3 to 10 dB.
final class Microphone: OddSound {
    private enum Kind: String {
        case automaticGain = "automatic gain", limiter, lowCut = "low cut", finger = "finger on the microphone", jumps = "gain that jumps"
    }

    private var kind = Kind.automaticGain, gain = 1.0
    /// Of the two that follow the loudness: the level that they hold, how firmly (1 = all of it), and how fast they go down and up, seconds.
    private var held = 1.0, firmness = 0.0, down = 1.0, up = 1.0, meanSquare = 0.0
    /// Of the two that filter.
    private var filter: TwoPoles?, damped = 1.0, onOff: OnOff?, filtered = 0.0
    private var nextJump = 0.0, goal = 1.0

    override func begin(_ cockpit: Cockpit) {
        let dice = random.uniform()
        switch dice {
        case ..<0.2:
            held = 0.07 * amplitude(random.range(-3, 3))
            firmness = random.range(0.3, 0.9)
            (down, up) = (random.range(0.05, 0.5), random.range(0.8, 8))
        case ..<0.4:
            kind = .limiter
            held = 0.07 * amplitude(random.range(-6, 3))
            firmness = random.range(0.4, 0.9)
            (down, up) = (random.range(0.001, 0.005), random.range(0.03, 0.25))
        case ..<0.6:
            kind = .lowCut
            filter = TwoPoles(random.range(60, 250), keepsHigh: true)
        case ..<0.8:
            kind = .finger
            filter = TwoPoles(random.range(150, 800), keepsHigh: false)
            damped = amplitude(-random.range(2, 14))
        default: kind = .jumps
        }
        onOff = kind == .finger ? OnOff(off: 7, on: 2.5, &random) : OnOff(off: 9, on: 9, &random)
        nextJump = 200 + random.wait(perHour: 10)
        about = kind.rawValue
    }

    override func record(_ out: inout [Float], _ cockpit: Cockpit) {
        switch kind {
        case .automaticGain, .limiter: holdLevel(&out)
        case .lowCut, .finger:
            isOn = onOff?.step(cockpit.time, &random) == true
            for i in out.indices {
                filtered += ((isOn ? 1 : 0) - filtered) * 0.002
                let x = Double(out[i]), y = filter?.pass(x) ?? x
                out[i] = Float(x * (1 - filtered) + y * filtered * damped)
            }
        case .jumps:
            if cockpit.time >= nextJump {
                nextJump = cockpit.time + max(5, random.wait(perHour: 10))
                goal = min(max(goal * amplitude((random.chance(0.5) ? 1 : -1) * random.range(3, 10)), 0.2), 3)
                isOn = true
            }
            for i in out.indices { gain += (goal - gain) * 0.005; out[i] *= Float(gain) }
        }
    }

    private func holdLevel(_ out: inout [Float]) {
        func share(_ seconds: Double) -> Double { 1 - exp(-1 / PowerplantDSP.sampleRate / seconds) }
        let follow = share(kind == .automaticGain ? 0.1 : down), fall = share(down), rise = share(up)
        isOn = true
        for i in out.indices {
            let x = Double(out[i])
            meanSquare += (x * x - meanSquare) * follow
            let wanted = min(kind == .limiter ? 1 : 4, pow(held / max(meanSquare.squareRoot(), 1e-4), firmness))
            gain += (wanted - gain) * (wanted < gain ? fall : rise)
            out[i] = Float(x * gain)
        }
    }
}

/// Holes in the sound that are too short for the app to notice (`EngineIntake.isHole`: half a second): 20 to 150 ms are missing, and the rest is put
/// together. 1 to 20 of them a minute, for some minutes, as when the device is hot or busy.
final class Holes: OddSound {
    private var perMinute = 0.0, seconds = 0.0, onOff: OnOff?, next = 0.0, kept: [Float] = []

    override func begin(_ cockpit: Cockpit) {
        perMinute = pow(20, random.uniform())
        seconds = random.range(0.02, 0.15)
        onOff = OnOff(off: 10, on: 7, &random)
        about = String(format: "holes of %.0f ms, %.0f a minute", seconds * 1_000, perMinute)
    }

    /// Takes as many steps of the cockpit as it needs to fill one.
    func fill(_ out: inout [Float], _ cockpit: Cockpit) {
        isOn = onOff?.step(cockpit.time, &random) == true
        while kept.count < out.count {
            cockpit.renderStep(into: &out)
            kept += out
            guard isOn && cockpit.time >= next else { continue }
            next = cockpit.time + random.wait(perHour: 60 * perMinute)
            kept.removeLast(min(Int(seconds * PowerplantDSP.sampleRate), kept.count))
        }
        for i in out.indices { out[i] = kept[i] }
        kept.removeFirst(out.count)
    }
}
