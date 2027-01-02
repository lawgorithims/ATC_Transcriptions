import Foundation

/// The app in one flight. Its class for listening in flight, `EngineFlightWatch`, gets what it gets on a device: sound in pieces, from a microphone
/// that takes a moment to open, on ticks that are never on time; a clock that has run for days; GPS, and which way down is.
final class AppRun {
    /// What came out, one line of the output. `summary.py` reads it.
    struct Result: Encodable {
        struct Notice: Encodable {
            let kind: EngineNotice.Kind
            /// Enough to interrupt the pilot. Otherwise it is a hint for the list after landing.
            let isSure: Bool
            /// Seconds since takeoff.
            let at: Double?
            /// How big the change is, as a share of what one cylinder makes; the usual RPM; and RPM now: on average over the last looks, in the last
            /// look when RPM slips, and the lowest when it drops and comes back or swings.
            let cylinders: Double?, usualRPM: Double?, rpm: Double?
            let phase: Phase
        }

        let flight: Int, fault: Fault
        /// Options that fly this one flight again.
        let again: String
        var airplane: String?, group: String?, mission: Flight.Mission?
        /// Why it was not flown.
        var notFlown: String?
        /// Seconds: when the fault began, how long the flight was, and how long the microphone was on.
        var began: Double?, seconds: Double?, listened: Double?
        /// How often the app thought that a flight began. It should be once.
        var flightsNoticed = 0
        /// Looks, by what the app was doing after each of them, those in which it heard an engine, and those of them with the right RPM.
        var looks: [String: Int] = [:], heard = 0, rightRPM = 0
        var notices: [Notice] = []
    }

    /// RPM counts as right when it is this close, as a share.
    private static let rightWithin = 0.015
    /// Seconds: until the microphone gives sound, and between two ticks with the microphone on and off.
    private static let opensIn = 0.25, tickOn = 0.5, tickOff = 5.0

    private let flight: Flight, spec: PowerplantSpec, options: Options
    private(set) var result: Result
    private var watch: EngineFlightWatch, gate = FlightGate()
    private var random: SimRandom, gravity: Gravity
    /// The app's clock at takeoff.
    private let clock: Double
    private let fieldAltitude: Double, heightError: Double, isHeightKnown: Bool
    private let vibration: Double
    private var pitch = 0.0
    /// Since takeoff.
    private var nextTick = 0.0
    /// When the microphone was opened. nil: it is off.
    private var opened: Double?
    private var listened = 0.0
    private var sound: [Float] = [], part = [Float](repeating: 0, count: Cockpit.stepSamples)

    /// nil: the app does not take these engine details.
    init?(_ flight: Flight, number: Int, _ spec: PowerplantSpec, _ options: Options, _ result: Result) {
        guard let watch = EngineFlightWatch(spec: spec) else { return nil }
        self.flight = flight
        self.spec = spec
        self.options = options
        self.result = result
        self.watch = watch
        random = SimRandom(UInt64(number) &* 77 &+ 11)
        gravity = Gravity(SimRandom(UInt64(number) &* 13 &+ 1))
        vibration = random.range(0.03, 0.12)
        clock = 5_000 + random.uniform() * 1e6
        fieldAltitude = flight.altitude
        // There is no terrain for a third of the flights.
        isHeightKnown = number % 3 != 0 || flight.scenes.contains { $0 is WrongHeight }
        heightError = 40 * random.gauss()
    }

    func fly() {
        while !flight.isDone { step() }
        result.seconds = AppRun.rounded(flight.time)
        result.listened = AppRun.rounded(listened)
    }

    /// As many digits as a reader needs. nil: it is not known.
    private static func rounded(_ x: Double, digits: Int = 0) -> Double? { x.isFinite ? Double(String(format: "%.\(digits)f", x)) : nil }

    private func step() {
        let time = flight.time, now = clock + time + Cockpit.step
        flight.step()
        if result.began == nil && flight.failure.isOn(flight.time) { result.began = AppRun.rounded(time) }
        if options.showsLooks { for e in flight.events { LookTable.event(e, at: time) } }
        tilt()
        if let opened, now - opened > AppRun.opensIn {
            flight.cockpit.render(into: &part)
            sound += part
            listened += Cockpit.step
        } else { flight.cockpit.skip() }
        if now - clock >= nextTick { tick(time, now) }
    }

    /// The device is moved, shakes in a hand, and follows the airplane's nose.
    private func tilt() {
        if flight.wasMoved { gravity.turn(random.uniform() < 0.7 ? random.range(15, 90) : random.range(1, 10)) }
        if flight.cockpit.isHeld { gravity.turn(abs(1.2 * random.gauss())) }
        let wanted = switch flight.leg.phase { case .takeoff, .climb: 8.0; case .descent: -3.0; case .landing: 5.0; default: 1.0 }
        pitch += 0.03 * (wanted - pitch) + 0.1 * random.gauss()
    }

    /// What the app does every half second while it listens, and every 5 to 6 seconds else.
    private func tick(_ time: Double, _ now: Double) {
        let sinceStart = now - clock
        if flight.scenes.contains(where: { $0.isAppGone(at: time) }) {
            closeMicrophone()
            nextTick = sinceStart + 0.5
            return
        }
        let air = conditions(time)
        if gate.follow(air, now: now), let fresh = EngineFlightWatch(spec: spec) {
            watch = fresh
            result.flightsNoticed += 1
            opened = nil
        }
        guard gate.isFlying else {
            closeMicrophone()
            nextTick = sinceStart + AppRun.tickOff * random.range(1, 1.2)
            return
        }
        listen(air, now)
        if !watch.isDue(now) { closeMicrophone() }
        nextTick = sinceStart + (opened == nil ? AppRun.tickOff : AppRun.tickOn) * random.range(1, 1.2)
        if opened == nil { nextTick = min(nextTick, max(sinceStart + 0.5, watch.nextLook - clock)) }
    }

    private func conditions(_ time: Double) -> FlightConditions {
        let height = flight.gpsAltitude - fieldAltitude + heightError
        let air = FlightConditions(groundKt: flight.groundKt, altitudeFt: flight.gpsAltitude, heightFt: isHeightKnown ? height : nil)
        return flight.scenes.reduce(air) { $1.gps($0, at: time) }
    }

    private func closeMicrophone() {
        opened = nil
        sound.removeAll(keepingCapacity: true)
    }

    private func listen(_ air: FlightConditions, _ now: Double) {
        let isDue = watch.isDue(now)
        watch.follow(air, gravity: options.hasMotionSensor ? gravity.read(pitch: pitch, vibration) : nil, now: now)
        guard isDue else { return }
        if opened == nil { opened = now; sound.removeAll(keepingCapacity: true); watch.startLookOver() }
        guard !sound.isEmpty else { return }
        let heard = sound.withUnsafeBufferPointer { watch.hear($0, clipped: false, now: now, groundKt: air.groundKt) }
        sound.removeAll(keepingCapacity: true)
        if let heard { note(heard) }
    }

    private func note(_ heard: EngineFlightWatch.Heard) {
        let trueRPM = flight.cockpit.engine.heardRPM
        result.looks["\(watch.stage)", default: 0] += 1
        if heard.isEngine {
            result.heard += 1
            if abs(heard.look.rpm / trueRPM - 1) < AppRun.rightWithin { result.rightRPM += 1 }
        }
        if let n = heard.notice {
            result.notices.append(.init(kind: n.kind, isSure: n.isSure, at: AppRun.rounded(n.time - clock),
                                        cylinders: AppRun.rounded(n.cylinders, digits: 2), usualRPM: AppRun.rounded(n.usualRPM),
                                        rpm: AppRun.rounded(n.rpm), phase: flight.leg.phase))
        }
        if options.showsLooks { LookTable.row(heard, at: heard.look.time - clock, trueRPM: trueRPM, watch.stage, flight) }
    }
}

/// Which way down is, in the device's own axes.
private struct Gravity {
    private var down: SIMD3<Double>, random: SimRandom

    init(_ random: SimRandom) {
        self.random = random
        down = .zero
        down = Gravity.unit(anywhere())
    }

    private mutating func anywhere() -> SIMD3<Double> { SIMD3(random.gauss(), random.gauss(), random.gauss()) }
    private static func unit(_ v: SIMD3<Double>) -> SIMD3<Double> { v / max((v * v).sum().squareRoot(), 1e-9) }

    /// By so many degrees, in any direction.
    mutating func turn(_ degrees: Double) {
        let away = anywhere(), side = Gravity.unit(away - down * (away * down).sum()), angle = degrees * .pi / 180
        down = Gravity.unit(down * cos(angle) + side * sin(angle))
    }

    /// One reading of the motion sensor, in g. Vibration and gusts are in it, and the airplane's nose is up by so many degrees.
    mutating func read(pitch: Double, _ vibration: Double) -> SIMD3<Double> {
        let side = Gravity.unit(SIMD3(down.y, -down.x, 0.3)), angle = pitch * .pi / 180
        return Gravity.unit(down * cos(angle) + side * sin(angle)) * (1 + vibration * random.gauss()) + anywhere() * vibration
    }
}
