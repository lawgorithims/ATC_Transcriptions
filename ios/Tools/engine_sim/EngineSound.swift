import Accelerate
import Foundation

/// An engine and its prop as sound: one pulse for each firing and one for each blade that passes, on their way through the cabin.
final class EngineSound {
    /// RMS of the first firing tone at the device in cruise. Every level in the simulation is measured against it. In a light single that tone is at
    /// about 80 Hz and 95 dB SPL.
    static let beat = 0.05

    /// What the flight asks for now.
    struct Demand {
        var rpm = 700.0
        /// Share of full power: how loud the exhaust and the prop are.
        var power = 0.1
        /// 0 rich, 1 the leanest cylinder begins to miss.
        var lean = 0.2
        /// Carburetor heat, 0 to 1: every cylinder gets a little more or less fuel.
        var carbHeat = 0.0
        /// Every cylinder burns later and less evenly.
        var isOnOneMag = false
        /// Gusts: how far RPM wanders with them and for how long, and by how many dB the loudness does.
        var gust = 0.0, gustLasts = 4.0, flutter = 0.0
        /// Loudness of the prop at another blade angle, dB.
        var propShift = 0.0
    }

    /// What is wrong with the engine now.
    struct Trouble {
        /// Share of its work that each cylinder still does. Empty: all of it.
        var work: [Double] = []
        /// Chance that a firing fails, in any cylinder.
        var misses = 0.0
        var isFiring = true

        /// Each cylinder does only this share of what it does now.
        mutating func weaken(_ shares: [Double]) { work = work.isEmpty ? shares : zip(work, shares).map { $0 * $1 } }
    }

    /// What makes one cylinder different from the others. All of these are estimates.
    private struct Cylinder {
        /// Loudness of its pulses, how early it loses power when the mixture is leaned, and its exhaust's way to the tailpipe, seconds.
        let strength: Double, leanness: Double, delay: Double
        /// How its work changes with power and with carburetor heat, and slowly by itself.
        var slope = 0.0, warmth = 0.0, ageing = Wander()
        var coupling: [Double] = [], source = Spectrum(), pulse: [Float] = []
    }

    let airplane: Airplane
    var demand = Demand(), trouble = Trouble()
    /// RPM on average, and with its wander.
    private var steady: Double
    private(set) var actual: Double
    /// RPM at the end of the last step, with the push of the last firings.
    private(set) var heardRPM = 0.0
    /// Loudness of each blade, 1 on average. Blades that do not track make a tone once a turn.
    var blades: [Double]
    /// How much one firing differs from the next.
    var unevenness: Double
    /// Loudness of the two stacks: an open door changes it.
    var stackLevels = [1.0, 1.0]
    /// Turns of the crank at every sample of the last step.
    private(set) var turns = [Double](repeating: 0, count: Cockpit.stepSamples)

    private var random: SimRandom
    private var cylinders: [Cylinder]
    private let inertia: Double, restlessness: Double
    private let exhaustDirect: Double, propDirect: Double, propCoupling: [Double], propSource: Spectrum
    private var propPulse: [Float] = []
    private var turned = 0.0, nextFiring = 0, nextBlade = 0
    /// RPM that the last firings gave or took, and the work of a firing on average.
    private var swing = 0.0, usualWork = 1.0
    /// How fast RPM settles after a cylinder stops, per second. A governor needs 0.5 to 1.5 seconds to reach a new setting (MT-Propeller E-2565).
    private let catchUp: Double
    private var wander = Wander(), gust = Wander(), exhaustFlutter = Wander(), propFlutter = Wander()
    /// Sound that is already made for the next steps.
    private var ahead = [Float](repeating: 0, count: 16_384), at = 0

    init(_ airplane: Airplane, cabin: Cabin, _ random: inout SimRandom) {
        self.airplane = airplane
        steady = airplane.idle
        actual = airplane.idle
        cylinders = (0..<airplane.cylinders).map { _ in
            Cylinder(strength: 1 + 0.055 * random.gauss(), leanness: max(0, random.range(-0.05, 0.24)),
                     delay: random.range(0, airplane.pipeSpread) / 1_000)
        }
        for c in cylinders.indices { cylinders[c].slope = 0.30 * random.gauss(); cylinders[c].warmth = 0.03 * random.gauss() }
        for c in cylinders.indices { cylinders[c].ageing.value = random.gauss() }
        inertia = airplane.inertia * min(2.2, max(0.7, exp(0.35 * random.gauss() + 0.1)))
        let untracked = 0.02 + 0.2 * random.uniform() * random.uniform()
        blades = (0..<airplane.blades).map { _ in 1 + untracked * random.gauss() }
        for (c, coupling) in EngineSound.couplings(airplane, cabin, &random).enumerated() { cylinders[c].coupling = coupling }
        propCoupling = cabin.coupling(&random).map { 0.55 * $0 }
        exhaustDirect = random.range(0.3, 0.9)
        propDirect = random.range(0.3, 0.9)
        let exhaustLevel = (airplane.isTurbo ? -6.0 : 0) + (airplane.fuel == .diesel ? -3 : 0) + 2.5 * random.gauss()
        let propLevel = 1 + 4 * random.gauss()
        catchUp = airplane.isFixedPitch ? 0.5 : 1.4
        restlessness = (airplane.isFixedPitch ? random.range(1.5, 4.5) : random.range(1, 3.5)) / airplane.gear
        unevenness = random.range(0.02, 0.06)
        let push = random.range(0.0009, 0.0022), pull = push * random.range(3, 5), width = random.range(0.0009, 0.0014)
        let exhaust = Spectrum(seconds: 0.03) { exp(-$0 / push) - push / pull * exp(-$0 / pull) }
        let blade = Spectrum(seconds: 0.014) { let x = ($0 - 0.007) / width; return -x * exp(-x * x / 2) }
        self.random = random.fork()
        let exhaustGain = EngineSound.gain(exhaust, perSecond: airplane.firingsPerTurn * airplane.cruise / 60, exhaustLevel)
        for c in cylinders.indices { cylinders[c].source = exhaust.changed(after: 0.002 + cylinders[c].delay, times: exhaustGain) }
        let bladesPerSecond = Double(airplane.blades) * airplane.gear * airplane.cruise / 60
        propSource = blade.changed(after: 0, times: EngineSound.gain(blade, perSecond: bladesPerSecond, propLevel))
        tune(cabin)
    }

    /// Every cylinder comes the same way in, except for a part that belongs to its stack and a part of its own. The latter is small on the fours
    /// that were measured (half orders 25 to 31 dB below the firing tone) and large on the sixes (8 to 20 dB).
    private static func couplings(_ airplane: Airplane, _ cabin: Cabin, _ random: inout SimRandom) -> [[Double]] {
        let shared = cabin.coupling(&random), stacks = [cabin.coupling(&random), cabin.coupling(&random)]
        let apart = random.chance(0.5) ? random.range(0.05, 0.35) : random.range(0.35, 0.9)
        let single = airplane.cylinders <= 4 ? random.range(0.05, 0.4) : random.range(0.25, 0.75)
        let own = (0..<airplane.cylinders).map { _ in cabin.coupling(&random) }, size = (1 + apart * apart + single * single).squareRoot()
        return own.indices.map { c in
            shared.indices.map { (shared[$0] + apart * stacks[airplane.stacks[c]][$0] + single * own[c][$0]) / size * 0.55 }
        }
    }

    /// So many of these pulses a second make a tone of the level of `beat`, and so many dB more.
    /// (RMS of the tone at f: sqrt(2) x pulses a second x |X(f)| / sample rate.)
    private static func gain(_ pulse: Spectrum, perSecond hertz: Double, _ dB: Double) -> Double {
        beat * amplitude(dB) * (PowerplantDSP.sampleRate / 2.squareRoot()) / (hertz * pulse.level(at: hertz))
    }

    /// New pulses: the device was moved, or the cabin changed a little.
    func tune(_ cabin: Cabin) {
        for c in cylinders.indices { cylinders[c].pulse = cabin.pulse(cylinders[c].source, direct: exhaustDirect, coupling: cylinders[c].coupling) }
        propPulse = cabin.pulse(propSource, direct: propDirect, coupling: propCoupling)
    }

    /// Time passes, and nobody listens.
    func skip(_ seconds: Double) {
        settle(seconds)
        turned += actual / 60 * seconds
        nextFiring = Int((turned * airplane.firingsPerTurn).rounded(.up))
        nextBlade = Int((turned * airplane.gear * Double(airplane.blades)).rounded(.up))
    }

    private func settle(_ seconds: Double) {
        steady += (demand.rpm - steady) * (1 - exp(-seconds / 0.6))
        let unrest = restlessness * wander.step(seconds, memory: 4, &random) + demand.gust * gust.step(seconds, memory: demand.gustLasts, &random)
        actual = max(60, steady + unrest)
    }

    /// Adds the next step to `out`. The crank speeds up and slows down with each firing.
    func render(into out: inout [Float]) {
        let perTurn = airplane.firingsPerTurn, bladesPerTurn = airplane.gear * Double(airplane.blades)
        if at + 2 * Cockpit.stepSamples + Cabin.pulseLength > ahead.count { moveToFront() }
        settle(Cockpit.step)
        let exhaustLevel = amplitude(demand.flutter * exhaustFlutter.step(Cockpit.step, memory: 2.5, &random)), propLevel = bladeLevel()
        let spread = firingSpread
        for c in cylinders.indices { cylinders[c].ageing.step(Cockpit.step, memory: 600, &random) }
        var time = 0.0, filled = 0
        while true {
            let speed = max(actual + swing, 60) / 60, wait = max(0, Double(nextFiring) / perTurn - turned) / speed
            let seconds = min(wait, Cockpit.step - time), end = turned + seconds * speed
            while filled < turns.count && Double(filled) / PowerplantDSP.sampleRate < time + seconds {
                turns[filled] = turned + (Double(filled) / PowerplantDSP.sampleRate - time) * speed
                filled += 1
            }
            while Double(nextBlade) / bladesPerTurn < end {
                add(propPulse, at: time + max(0, Double(nextBlade) / bladesPerTurn - turned) / speed, propLevel * blades[nextBlade % blades.count])
                nextBlade += 1
            }
            turned = end
            time += seconds
            swing *= exp(-seconds / inertia)
            if wait > seconds || time >= Cockpit.step { break }
            fire(nextFiring % cylinders.count, at: time, exhaustLevel, spread, perSecond: perTurn * speed)
            nextFiring += 1
        }
        while filled < turns.count { turns[filled] = turned; filled += 1 }
        heardRPM = actual + swing
        for i in out.indices { out[i] += ahead[at + i]; ahead[at + i] = 0 }
        at += out.count
    }

    /// The prop gets louder with power, and with the third power of its speed.
    private func bladeLevel() -> Double {
        let flutter = amplitude(demand.flutter * propFlutter.step(Cockpit.step, memory: 1.5, &random)), speed = actual / airplane.cruise
        return (0.4 + 0.6 * min(1.4, demand.power / 0.7)) * speed * speed * speed * flutter * amplitude(demand.propShift)
    }

    /// Spread of the pulses' loudness and work from one firing to the next: more on one mag, when lean, and with the throttle almost closed.
    private var firingSpread: Double {
        let usual = unevenness * (demand.isOnOneMag ? 1.7 : 1) + (demand.isOnOneMag ? 0.015 : 0)
        return usual + 0.05 * max(0, demand.lean - 0.5) + 0.55 * max(0, 0.3 - demand.power)
    }

    private func fire(_ c: Int, at time: Double, _ flutter: Double, _ spread: Double, perSecond: Double) {
        let cylinder = cylinders[c]
        let byPower = min(max(cylinder.slope * (demand.power - 0.65), -0.12), 0.12)
        let share = 1 + byPower + cylinder.warmth * demand.carbHeat + 0.02 * cylinder.ageing.value
        var work = share * (1 - cylinder.leanness * max(0, demand.lean - 0.3)) * max(0, 1 + spread * random.gauss())
        if !trouble.work.isEmpty { work *= trouble.work[c] }
        if !trouble.isFiring || (trouble.misses > 0 && random.chance(trouble.misses)) { work *= 0.1 }
        let load = 0.32 + 0.68 * demand.power / 0.7
        add(cylinder.pulse, at: time, cylinder.strength * work * load * flutter * stackLevels[airplane.stacks[c]])
        // What the firings give on average is in `steady` already.
        usualWork += (work - usualWork) * min(1, catchUp / perSecond)
        swing += (work - usualWork) * actual / (3 * inertia * perSecond)
    }

    private func moveToFront() {
        let left = ahead.count - at
        for i in 0..<left { ahead[i] = ahead[at + i] }
        for i in left..<ahead.count { ahead[i] = 0 }
        at = 0
    }

    /// A pulse that begins so many seconds into this step.
    private func add(_ pulse: [Float], at seconds: Double, _ level: Double) {
        let t = max(0, seconds / Cockpit.step) * Double(Cockpit.stepSamples)
        var first = Int(t.rounded(.up)), phase = Int(((Double(first) - t) * Double(Cabin.phases)).rounded()), g = Float(level)
        if phase == Cabin.phases { phase = 0; first -= 1 }
        let start = at + max(0, first)
        pulse.withUnsafeBufferPointer { from in
            ahead.withUnsafeMutableBufferPointer { to in
                let from = from.baseAddress! + phase * Cabin.pulseLength, to = to.baseAddress! + start
                vDSP_vsma(from, 1, &g, to, 1, to, 1, vDSP_Length(Cabin.pulseLength))
            }
        }
    }
}
