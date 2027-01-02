#if DEBUG
import Accelerate
import Foundation

/// `--demo-engine-flight stopped|misses|slips|dips|deaf|unheard|healthy [landed]`: the last 20 minutes as a flight, for UI tests and pictures of the
/// screens.
///
/// With a constant-speed prop, `dips` is RPM that swings and never rests. `deaf` is a microphone that stops working, and `unheard` one that gets
/// only wind. The sound is made up, and always the same. Everything after it is real: the looks, the watch, its notice and the report. The microphone stays closed.
///
/// DEBUG only, like `--hold-ownship`: a pilot must never see a notice about an engine that nobody heard.
@MainActor
enum EngineFlightDemo {
    enum Fault: String, CaseIterable { case stopped, misses, slips, dips, deaf, unheard, healthy }

    /// Before the listener's first tick, which would begin a flight of its own. It takes 20 to 40 seconds in a debug build, and the app does not
    /// react until then.
    static func runIfAsked(_ model: AppModel, _ flight: EngineFlightMonitor) {
        let a = ProcessInfo.processInfo.arguments
        guard Features.engineInFlightListening, let i = a.firstIndex(of: "--demo-engine-flight"), i + 1 < a.count,
              let fault = Fault(rawValue: a[i + 1]), let aircraft = model.engineListenerAircraft else { return }
        let begin = Date()
        // The listener goes on from here, on its own clock.
        fly(fault, isLanded: a.contains("landed"), aircraft, flight, now: SystemDeviceConditions().now.timeIntervalSinceReferenceDate, date: begin)
        flight.signaled()           // the computer under the simulator stays quiet
        print("engine flight demo: \(fault.rawValue), \(Int(Date().timeIntervalSince(begin) * 1_000)) ms, \(flight.banner == nil ? "no banner" : "a banner")")
    }

    /// The flight ends at `now`, or has landed 90 seconds before.
    static func fly(_ fault: Fault, isLanded: Bool, _ aircraft: AircraftProfile, _ flight: EngineFlightMonitor, now: Double, date: Date) {
        guard let spec = aircraft.powerplant else { return }
        var sound = Sound(spec)
        let length = 20.0 * 60, faultAt = length - (fault == .slips || fault == .unheard ? 9 : fault == .dips ? 6 : 4) * 60, end = isLanded ? -90.0 : 0
        // A governor makes up for half of a drop, and for all that lasts.
        let isGoverned = spec.propeller == .constantSpeed, dip = isGoverned ? 0.05 : 0.1, every = isGoverned ? 1 : 2
        var t = 0.0, looks = 0
        while t < length {
            let ago = end + t - length, isWrong = fault != .healthy && t > faultAt, isClimb = t < 300
            let slip = fault == .slips && isWrong ? min(0.2, (t - faultAt) / 60 * 0.016) : 0, up = min(t, 300) * 12.5
            let air = FlightConditions(groundKt: isClimb ? 82 : 112 * (1 - 0.4 * slip), altitudeFt: 700 + up, heightFt: 200 + up)
            flight.follow(aircraft, air, gravity: nil, now: now + ago, date: date.addingTimeInterval(ago))
            if fault == .deaf, isWrong { flight.hears(.microphone, now: now + ago) }
            guard flight.isDue(now + ago), fault != .deaf || !isWrong else { t += 4; continue }
            let rpm = Double(spec.rpmMax) * (isClimb ? 0.91 : 0.89) * (1 - slip) * (fault == .stopped && isWrong && !isGoverned ? 0.92 : 1)
            looks += 1
            let x = sound.next(rpm: rpm, stopped: fault == .stopped && isWrong, jumps: fault == .misses && isWrong ? 0.012 : 0.0004,
                               dip: fault == .dips && isWrong && looks % every == 0 ? dip : 0, isHeard: fault != .unheard || !isWrong)
            let after = ago + EngineLook.seconds
            x.withUnsafeBufferPointer { flight.hear($0, clipped: false, now: now + after, date: date.addingTimeInterval(after)) }
            t += EngineLook.seconds
        }
        for ago in stride(from: end, to: 0, by: 5) {
            let taxi = FlightConditions(groundKt: 4, altitudeFt: 700, heightFt: 0)
            flight.follow(aircraft, taxi, gravity: nil, now: now + ago, date: date.addingTimeInterval(ago))
        }
    }

    /// The same numbers each time (SplitMix64): a picture that is taken twice has to show the same.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64 = 360
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// The tones of an engine, in step with a crank that wanders a little, and some wind.
    private struct Sound {
        private let fire: Double, cylinders: Double, blades: Double
        private let wind: [Float]
        private var crank = 0.0, dice = Dice(), down = 0.0

        init(_ spec: PowerplantSpec) {
            fire = spec.firingOrder
            cylinders = Double(spec.cylinders)
            blades = spec.bladePassOrder
            var dice = Dice()
            wind = (0..<2 * CrankComb.length).map { _ in Float.random(in: -0.012...0.012, using: &dice) }
        }

        /// 8 seconds. `jumps`: how far RPM goes up and down from each eighth of a second to the next, as a share. `dip`: how much of it is
        /// gone for 3 of the seconds.
        mutating func next(rpm: Double, stopped: Bool, jumps: Double, dip: Double, isHeard: Bool) -> [Float] {
            let n = CrankComb.length, from = Int.random(in: 0..<n, using: &dice)
            var angle = [Double](repeating: 0, count: n), jump = 0.0, out = [Float](wind[from..<from + n])
            guard isHeard else { return out }
            for i in 0..<n {
                if i % 500 == 0 { jump = jumps * Double.random(in: -1.7...1.7, using: &dice) }
                down += ((8_000..<20_000).contains(i) ? dip - down : -down) / (0.6 * PowerplantDSP.sampleRate)
                crank += rpm * (1 + jump) * (1 - down) / 60 / PowerplantDSP.sampleRate
                angle[i] = crank
            }
            for k in 1...Int(PowerplantDSP.maxOrder / fire) { add(Double(k) * fire, 0.1 / Double(k) * (stopped ? 0.8 : 1), Double(k * k)) }
            for k in 1...3 { add(Double(k) * blades, 0.05 / Double(k), Double(3 * k)) }
            for slot in 0..<CrankComb.slots {
                let o = HalfOrderMap.order(slot), beat = max(1, (o / fire).rounded())
                if abs(o / fire - (o / fire).rounded()) > 0.01 { add(o, 0.1 / beat / cylinders * (stopped ? 1 : 0.15), 1.7 * Double(slot)) }
            }
            return out

            func add(_ order: Double, _ level: Double, _ start: Double) {
                let turns = vDSP.multiply(order, angle), share = vDSP.subtract(turns, vForce.floor(turns))
                let wave = vForce.sin(vDSP.doubleToFloat(vDSP.add(start, vDSP.multiply(2 * .pi, share))))
                out = vDSP.add(multiplication: (wave, Float(level)), out)
            }
        }
    }
}
#endif
