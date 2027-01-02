import Foundation

/// What goes wrong with the engine. How bad each of them is, is an estimate.
enum Fault: String, CaseIterable, Encodable {
    case none
    /// One cylinder does nothing or next to nothing, or about half of its work.
    case deadCylinder = "dead-cylinder", weakCylinder = "weak-cylinder"
    /// One cylinder comes and goes, and is gone more and more: a plug or a valve.
    case intermittentCylinder = "intermittent-cylinder"
    /// A valve sticks and comes free again: one cylinder is out for 5 seconds to 10 minutes, once to three times, and then works as before. With
    /// `stuckValve` it stays out.
    case stickyValve = "sticky-valve"
    /// One plug fires only now and then, and clears after some minutes.
    case fouledPlug = "fouled-plug"
    /// Any cylinder misses at random: water in the fuel, a mag that fails, a mixture that is far too lean.
    case misfires
    /// Everything misses for about a second, again and again.
    case coughs
    /// One of two carburetors ices up, and every other cylinder gets weak.
    case oneCarbIces = "one-carb-ices"
    /// RPM creeps down, and at the end the engine runs rough and stops.
    case carbIce = "carb-ice"
    /// The throttle creeps back by itself.
    case throttleCreep = "throttle-creep"
    /// RPM surges, and the engine stops after 25 seconds.
    case fuelRunsOut = "fuel-runs-out"
    case deadMag = "dead-mag"
    case governorHunts = "governor-hunts"
    /// Far more misfires: a stripped distributor gear, or a lot of water in the fuel.
    case hardMisfires = "hard-misfires"
    /// A valve sticks for good, and not for a while as with `stickyValve`. Its cylinder does nothing or next to nothing, and costs more RPM than its
    /// missing work alone.
    case stuckValve = "stuck-valve"
    /// One cylinder is out for some seconds again and again, with only seconds between, so RPM never settles.
    case cutOuts = "cut-outs"

    /// Does the airplane have the part, and would it show?
    func suits(_ a: Airplane) -> Bool {
        switch self {
        case .carbIce, .throttleCreep, .deadMag, .stuckValve: a.isFixedPitch && a.fuel != .diesel
        case .governorHunts: !a.isFixedPitch
        case .oneCarbIces: a.isRotax
        default: true
        }
    }

    /// It needs a longer cruise to show.
    var takesTime: Bool { [.intermittentCylinder, .carbIce, .throttleCreep, .stickyValve, .coughs].contains(self) }
    /// It says itself how many firings fail, so the coughs of a healthy engine do not count beside it.
    var setsMisses: Bool { [.misfires, .hardMisfires, .fuelRunsOut, .carbIce, .coughs].contains(self) }

    /// How bad it is: the share of its work that the cylinder still does, the share of firings that fail, RPM that are lost in a minute (at 2,400),
    /// coughs in an hour, or the seconds that a valve sticks.
    fileprivate func size(_ random: inout SimRandom) -> Double {
        switch self {
        case .deadCylinder, .stuckValve: random.range(0, 0.15)
        case .weakCylinder: random.range(0.4, 0.6)
        case .misfires: random.range(0.06, 0.2)
        case .hardMisfires: random.range(0.2, 0.5)
        case .carbIce: random.range(6, 45)
        case .throttleCreep: random.range(6, 40)
        case .fouledPlug: random.range(0.2, 0.6)
        case .coughs: random.range(20, 120)
        case .stickyValve: random.pick([5, 15, 30, 60, 180, 600])
        default: 0
        }
    }
}

/// The fault of one flight, and what it does to the engine.
final class Failure {
    let fault: Fault
    /// Share of its RPM and power that the engine has lost, and RPM that come and go.
    private(set) var lost = 0.0, surge = 0.0
    private(set) var hasStoppedEngine = false

    private let start: Double, size: Double, cylinder: Int
    /// RPM of a fixed pitch that one dead cylinder costs, as a share. It is worth more than its part of the power, because the friction stays, and
    /// RPM goes with the cube root of the power.
    private let oneCylinder: Double
    /// A stuck valve costs so many times as much RPM. 0: it has not begun.
    private var timesLost = 0.0
    private var isOut = false, outsLeft = 0, nextChange = 0.0, outUntil = -1.0, phase = 0.0

    /// It begins somewhere in the cruise, not in the first four minutes of it, and one in six at any time from the sixth minute of the flight on.
    init(_ fault: Fault, _ airplane: Airplane, _ legs: [Leg], size dice: inout SimRandom, _ random: inout SimRandom) {
        self.fault = fault
        size = fault.size(&dice)
        if fault == .stickyValve { outsLeft = 1 + dice.below(3) }
        _ = random.uniform()    // Nothing needs this number: see `Flight`.
        cylinder = random.below(airplane.cylinders)
        oneCylinder = airplane.isFixedPitch ? 1 - pow(1 - 1.2 / Double(airplane.cylinders), 1.0 / 3) : 0
        let cruise = legs.firstIndex { $0.phase == .cruise && $0.seconds > 200 }, length = legs.reduce(0) { $0 + $1.seconds }
        let cruiseBegins = cruise.map { legs[..<$0].reduce(0) { $0 + $1.seconds } } ?? 0, cruiseLasts = cruise.map { legs[$0].seconds } ?? 0
        start = random.chance(0.17) ? random.range(360, max(420, length - 400)) : cruiseBegins + random.range(240, max(300, cruiseLasts - 300))
    }

    func isOn(_ time: Double) -> Bool { fault != .none && time >= start }

    func act(on flight: Flight, _ random: inout SimRandom) {
        guard isOn(flight.time) else { return }
        let engine = flight.cockpit.engine, since = flight.time - start, scale = flight.airplane.cruise / 2_400
        switch fault {
        case .none: break
        case .deadCylinder, .weakCylinder:
            weaken(engine, to: size)
            lose((1 - size) * oneCylinder, within: 1.5)
        case .stuckValve:
            if timesLost == 0 { timesLost = random.range(1.3, 2.6) }
            weaken(engine, to: size)
            lose((1 - size) * oneCylinder * timesLost, within: 1.5)
        case .intermittentCylinder:
            if since >= nextChange {
                isOut.toggle()
                let worse = 1 + since / 300
                nextChange = since + (isOut ? random.range(1, 6) * worse : random.range(8, 70) / worse)
            }
            weaken(engine, to: isOut ? 0.1 : 1)
            lose(isOut ? oneCylinder : 0, within: 1)
        case .cutOuts:
            if since >= nextChange {
                isOut.toggle()
                nextChange = since + (isOut ? random.range(1.5, 6) : random.range(2, 8))
            }
            weaken(engine, to: isOut ? 0.1 : 1)
            lose(isOut ? oneCylinder : 0, within: 1)
        case .stickyValve:
            if since >= nextChange && outsLeft > 0 {
                isOut.toggle()
                nextChange = since + (isOut ? size * random.range(0.8, 1.25) : random.range(60, 400))
                if !isOut { outsLeft -= 1 }
            }
            weaken(engine, to: isOut ? 0.05 : 1)
            lose(isOut ? oneCylinder : 0, within: 1)
        case .fouledPlug:
            if outUntil < 0 { outUntil = random.range(180, 600) }
            isOut = since < outUntil
            // The other plug lights the mixture later: a weaker push, not none.
            weaken(engine, to: isOut && random.chance(size) ? 0.45 : 1)
            lose(isOut ? 0.3 * size * oneCylinder : 0, within: 1.5)
        case .misfires, .hardMisfires:
            engine.trouble.misses = size * min(1, since / 60)
            lose(flight.airplane.isFixedPitch ? size * min(1, since / 60) * 0.4 : 0, within: 1.5)
        case .coughs:
            if since >= nextChange { nextChange = since + max(4, random.wait(perHour: size)); outUntil = since + random.range(0.5, 2.5) }
            isOut = since < outUntil
            engine.trouble.misses = isOut ? 0.75 : 0
            lose(isOut ? 0.08 : 0, within: 0.6)
        case .oneCarbIces:
            engine.trouble.work = (0..<flight.airplane.cylinders).map { $0 % 2 == 0 ? 1 - 0.65 * min(1, since / 90) : 1 }
            lose(0.13 * min(1, since / 120), within: 1.5)
        case .carbIce:
            let minutes = since / 60
            lost = min(0.5, size / 2_400 * (minutes + 0.06 * minutes * minutes))
            engine.trouble.misses = max(0, lost - 0.09) * 1.2
            hasStoppedEngine = lost > 0.33
        case .throttleCreep:
            flight.throttle -= size * scale / 60 * Cockpit.step
            flight.throttleGoal = flight.throttle
            flight.power = max(0.1, flight.power - size / 2_400 / 60 * Cockpit.step * 2)
            hasStoppedEngine = since * size / 60 > 600
        case .fuelRunsOut:
            phase += 2 * .pi * Cockpit.step / 2.2
            surge = -scale * 260 * max(0, sin(phase) + 0.35 * random.gauss()) * min(1, since / 5)
            engine.trouble.misses = 0.35 * max(0, sin(phase))
            hasStoppedEngine = since > 25
        case .deadMag: lose(0.025, within: 0.8)
        case .governorHunts:
            phase += 2 * .pi * Cockpit.step / 3.4
            surge = scale / flight.airplane.gear * 32 * sin(phase)
        }
    }

    /// The faulty cylinder does only this share of its work.
    private func weaken(_ engine: EngineSound, to share: Double) {
        engine.trouble.work = [Double](repeating: 1, count: engine.airplane.cylinders)
        engine.trouble.work[cylinder] = share
    }

    private func lose(_ share: Double, within seconds: Double) { lost += (share - lost) * min(1, Cockpit.step / seconds) }
}
