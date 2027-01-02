import XCTest
@testable import ATCTranscribe

/// The questions of the watch (`EngineWatch`), one by one, with looks that are made by hand: when it has to speak up, and when it must not.
/// How often it is right is measured on thousands of simulated flights (`docs/ENGINE_IN_FLIGHT.md`). This is what a change must not break.
final class EngineWatchTests: XCTestCase {
    /// A flight as the watch hears it. Every tone has its place in the turn of the crank and keeps it, until something changes.
    private struct Flight {
        var spec = PowerplantSpec()
        var time = 1_000.0, rpm = 2_400.0
        /// What the tones between the beats are worth, in cylinders, and how loud the beat is.
        var between: Float = 0.12, beatDB = -20.0
        /// A stopped cylinder: another pattern on top of the usual one, in cylinders. `filled`: at which orders. A cylinder fills all of them.
        var stopped: Float = 0, filled = Lines.all
        /// A loose part that is hit once a turn: a third pattern, at the whole orders only.
        var rattle: Float = 0, rattled = Lines.wholes
        var jumps = 0.3, spread = 0.002, groundKt: Double? = 110
        /// Noise in each tone, in cylinders.
        var hiss: Float = 0.05
        /// RPM loses this share for a few of the 8 seconds. Below 0: it gains it.
        var dip: Double?
        /// The engine turns at half of `rpm`: every second beat is halfway between two of those that `rpm` has, and there is nothing else.
        var isIdle = false
        /// nil: no GPS altitude.
        var altitudeFt: Double? = 4_500
        enum Lines { case all, halves, wholes }
        private(set) var said: [EngineNotice] = []
        private(set) var last = EngineWatch.Answer()
        private(set) var looks = 0
        let map: HalfOrderMap
        let watch: EngineWatch
        private var random: SimRandom
        /// Of each tone: strength, and place in the turn. The second pair belongs to the stopped cylinder.
        private let shape: [(Float, Float)], other: [(Float, Float)], third: [(Float, Float)]

        /// `engine`: another one of the same type, with other tones.
        init(_ spec: PowerplantSpec = PowerplantSpec(), engine: UInt64 = 0) throws {
            self.spec = spec
            map = HalfOrderMap(orders: try XCTUnwrap(EngineAnalyzer(spec: spec)).orders)
            watch = EngineWatch(spec: spec, map: map)
            random = SimRandom(21 + 1_000 * engine)
            var r = SimRandom(77 + 1_000 * engine)
            func tones() -> [(Float, Float)] { (0..<CrankComb.slots).map { _ in (Float(0.8 + 0.4 * r.uniform()), Float(2 * Double.pi * r.uniform())) } }
            shape = tones()
            other = tones()
            third = tones()
        }

        /// 8 seconds of it.
        private mutating func look() -> EngineLook {
            var x = EngineLook()
            x.time = time
            x.rpm = rpm * (1 + 0.0005 * random.gauss())
            x.spread = spread
            if let dip {
                x.spread = 0.4 * abs(dip)
                x.swing = 0.9 * abs(dip)
                x.top = rpm * (1 + 0.001 * random.gauss() - min(dip, 0))
                x.low = rpm * (1 - max(dip, 0))
            }
            x.unevenness = jumps * (1 + 0.1 * random.gauss())
            x.unevennessNoise = 0.05
            let beat = Float(pow(10, beatDB / 20)), one = beat / Float(map.beats), noise = hiss * one
            x.noise = HalfOrders(repeating: noise * noise)
            for i in 0..<CrankComb.slots {
                let hz = HalfOrderMap.order(i) * rpm / 60
                guard hz > 25, hz < 1_000 else { continue }
                x.inBand[i] = 1
                func fills(_ lines: Lines) -> Bool { lines == .all || HalfOrderMap.isHalf(i) == (lines == .halves) }
                let isFilled = fills(filled), isHalfway = 2 * ((i + 1) % map.beats) == map.beats
                let own = map.isFiring[i] || isIdle && isHalfway ? beat : between * one, more = map.isFiring[i] || !isFilled ? 0 : stopped * one
                let hit = map.isFiring[i] || !fills(rattled) ? 0 : rattle * one
                let re = own * shape[i].0 * cos(shape[i].1) + more * other[i].0 * cos(other[i].1) + hit * third[i].0 * cos(third[i].1)
                let im = own * shape[i].0 * sin(shape[i].1) + more * other[i].0 * sin(other[i].1) + hit * third[i].0 * sin(third[i].1)
                // A tone's power is half of its square.
                x.tones.re[i] = Float(2).squareRoot() * re + noise * Float(random.gauss())
                x.tones.im[i] = Float(2).squareRoot() * im + noise * Float(random.gauss())
            }
            map.sumUp(&x)
            return x
        }

        /// Fly on for so many minutes, looking as often as the watch wants to.
        mutating func fly(_ minutes: Double, _ change: (inout Flight, Double) -> Void = { _, _ in }) {
            let begin = time
            while time < begin + 60 * minutes {
                change(&self, time - begin)
                let a = watch.take(look(), groundKt: groundKt)
                last = a
                looks += 1
                if let n = a.notice { said.append(n) }
                let pause = a.pace == .now ? 8.0 : a.pace == .soon ? 16 : 32
                for t in stride(from: 0, to: pause, by: 4) { watch.note(altitudeFt: altitudeFt, at: time + t) }
                time += pause
            }
        }

        /// Many firings are missing: RPM is ragged, and the engine so quiet that it sounds throttled back.
        mutating func missHard() {
            beatDB -= 12
            jumps = 4
            spread = 0.014              // more than `EngineLook.maxSpread`
        }

        /// What was said for the pilot, and not only for the list.
        var told: [EngineNotice.Kind] { said.filter(\.isSure).map(\.kind) }

        /// One cylinder stops for good, and the beat gets so many dB quieter. Seconds until the pilot is told, if that takes no more than so many minutes.
        mutating func stopCylinder(within minutes: Double = 5, quieter: Double = 2.5) -> Double? {
            let since = time, before = told.count
            stopped = 1
            beatDB -= quieter
            while told.count == before && time < since + 60 * minutes { fly(0.1) }
            return told.count > before ? time - since : nil
        }
    }

    private func spec(_ cylinders: Int = 4, _ propeller: PowerplantSpec.Propeller = .constantSpeed) -> PowerplantSpec {
        var s = PowerplantSpec()
        s.cylinders = cylinders
        s.propeller = propeller
        return s
    }

    // MARK: nothing is wrong

    func testAHealthyEngineHearsNothing() throws {
        for s in [spec(4, .fixedPitch), spec(6), spec(8), spec(9)] {
            var f = try Flight(s)
            f.fly(90) { f, t in
                f.rpm = t < 900 ? 2_550 : t < 3_600 ? 2_400 : 2_300         // climb, cruise, and slower
                f.beatDB = t < 900 ? -18 : -20
            }
            XCTAssertEqual(f.said, [], "\(s.cylinders) cylinders")
            XCTAssertLessThan(Double(f.looks) * 8, 0.45 * 90 * 60, "and it does not listen all the time")
        }
    }

    // MARK: the tones between the beats

    func testAStoppedCylinderInCruise() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            var f = try Flight(s)
            f.fly(20)
            let since = f.time
            f.stopped = 1
            f.beatDB -= 2.5
            f.fly(3)
            let first = try XCTUnwrap(f.said.first(where: \.isSure), "\(s.cylinders) cylinders")
            XCTAssertLessThan(first.time - since, 100)
            XCTAssertTrue([.changed, .loudest].contains(first.kind), "\(first.kind)")
            XCTAssertGreaterThan(first.cylinders, 0.5)
            f.fly(9)
            XCTAssertEqual(f.told.count, 1, "it is said once")
        }
    }

    /// Each question has a case that no other one answers.
    func testEachQuestionAboutTheTonesSpeaks() throws {
        for cylinders in [4, 6] {
            var f = try Flight(spec(cylinders))
            f.fly(20)
            f.stopped = 1                   // but the beat is as loud as before, so it is not the loudest question that answers
            f.fly(5)
            XCTAssertEqual(f.said.map(\.kind), [.louder, .changed], "\(cylinders) cylinders")
            XCTAssertEqual(f.said.map(\.isSure), [false, true])
            f = try Flight(spec(cylinders))
            f.fly(20)
            f.rpm = 2_200                   // new in this flight, so there is no pattern to compare with
            f.stopped = 1
            f.beatDB -= 2.5
            f.fly(5)
            XCTAssertEqual(f.told, [.loudest], "\(cylinders) cylinders")
        }
    }

    /// A loose part that is hit once in every turn makes the whole orders louder, and a passenger in front of one exhaust the half ones. A
    /// cylinder fires in every second turn, so it does both.
    func testARattleIsNoCylinder() throws {
        for lines in [Flight.Lines.wholes, .halves] {
            for s in [spec(4), spec(6), spec(8), spec(4, .fixedPitch)] {
                var f = try Flight(s)
                f.fly(20)
                f.filled = lines
                f.stopped = 0.8
                f.beatDB -= 2.5                     // or nobody asks whether it is the loudest of the flight
                f.fly(20)
                f.rpm = 2_300                       // and at another RPM it goes on
                f.fly(20)
                XCTAssertEqual(f.told, [], "\(s.cylinders) cylinders, \(lines)")
            }
        }
    }

    /// RPM moves too much in every other look to compare its tones. That must not hide a cylinder that stopped.
    func testSomeUnsteadyLooksDoNotHideIt() throws {
        for s in [spec(4), spec(6)] {
            var f = try Flight(s), n = 0
            f.fly(20)
            f.stopped = 1
            f.beatDB -= 2.5
            let since = f.time
            f.fly(5) { f, _ in f.spread = n % 2 == 1 ? 0.008 : 0.002; n += 1 }
            let first = try XCTUnwrap(f.said.first(where: \.isSure), "\(s.cylinders) cylinders")
            XCTAssertLessThan(first.time - since, 200)
        }
    }

    /// Two odd looks, and then nothing for some minutes: the time without a look is no listening, so it does not bring the rest forward.
    func testAHoleIsNoListening() throws {
        var f = try Flight(spec(6))
        f.fly(20)
        f.stopped = 1
        f.fly(0.2)
        f.stopped = 0
        f.time += 320
        f.stopped = 1
        f.beatDB -= 2.5
        let since = f.time
        f.fly(4)
        XCTAssertLessThan(try XCTUnwrap(f.said.first(where: \.isSure)).time - since, 150)
    }

    /// The engine was heard for only one minute at this RPM. That says little about how much its sound changes by itself, so a weak change is not
    /// told. A nudged iPad makes one as well. But a cylinder that stops is told. After half a minute not even that is enough.
    func testOneMinuteIsNotEnoughForAWeakChange() throws {
        for cylinders in [4, 6] {
            for (minutes, size, isTold) in [(1.2, Float(0.4), false), (1.2, 1, true), (0.6, 1, false)] {
                var f = try Flight(spec(cylinders))
                f.rpm = 2_600
                f.fly(4)
                f.rpm = 2_400
                f.fly(minutes)
                f.stopped = size
                f.beatDB -= 1                   // with more, the question about the loudest tones answers
                f.fly(5)
                XCTAssertEqual(f.told, isTold ? [.changed] : [], "\(cylinders) cylinders, \(size) after \(minutes) minutes")
            }
        }
    }

    /// A cylinder stops in the first minutes, right after the pilot has set another power. What was heard until then is little, and none of it at
    /// this RPM, so it takes much proof. A sound of a third of a cylinder is none, and before two minutes were heard nothing is.
    func testACylinderThatStopsEarlyAtANewRPM() throws {
        for cylinders in [4, 6] {
            for (minutes, size, isTold) in [(5.0, Float(0.35), false), (5, 1, true), (3.9, 1, false)] {
                var f = try Flight(spec(cylinders))
                f.between = minutes < 4 ? 0.04 : 0.12           // the smoother it was, the more a cylinder stands out
                f.fly(minutes)
                f.rpm = 2_250
                f.stopped = size
                f.beatDB -= 2.5
                f.fly(3)
                XCTAssertEqual(f.told, isTold ? [.loudest] : [], "\(cylinders) cylinders, \(size) after \(minutes) minutes")
            }
        }
    }

    /// RPM went down, and nobody knows yet whether that was the pilot or the engine. What is heard meanwhile waits for an answer, but it was heard: a
    /// cylinder that stops then is told.
    func testWhatWaitsForAnAnswerWasHeard() throws {
        for cylinders in [4, 6] {
            for minutes in [0.5, 0.8, 1.1] {
                var f = try Flight(spec(cylinders, .fixedPitch))
                f.fly(3.5)
                f.rpm = 2_200
                f.fly(minutes)
                XCTAssertEqual(f.said, [])
                f.rpm *= 0.93
                XCTAssertNotNil(f.stopCylinder(within: 2), "\(cylinders) cylinders, \(minutes) minutes after RPM fell")
            }
        }
    }

    /// In another place the sound between the beats can be louder by itself. What was heard in the old place says nothing about it.
    func testAnotherPlaceIsNoNotice() throws {
        for isKnown in [true, false] {
            var f = try Flight(spec(4))
            f.fly(20)
            f.beatDB -= 3
            f.between = 0.7
            if isKnown { f.watch.deviceMoved() }
            f.fly(5)
            if isKnown { XCTAssertEqual(f.watch.state, .watching, "the new place is learned in some minutes, although it is louder there") }
            f.fly(15)
            XCTAssertEqual(f.told.isEmpty, isKnown, "\(f.told)")
        }
    }

    /// And a cylinder that stops some minutes after the move is no part of the new place.
    func testAStoppedCylinderInAnotherPlace() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            for minutes in [5.0, 10] {
                var f = try Flight(s)
                f.fly(20)
                f.beatDB -= 3
                f.between = 0.4
                f.watch.deviceMoved()
                f.fly(minutes)
                f.stopped = 1
                f.beatDB -= 2.5
                f.fly(4)
                XCTAssertEqual(f.told.count, 1, "\(s.cylinders) cylinders, \(minutes) minutes after the move: \(f.said.map(\.kind))")
            }
        }
    }

    /// The pilot feels it, and tries another RPM for some minutes. How the engine sounded there before is not known, so it clears no suspicion. The beat is
    /// as loud as before: else the question about the loudest tones answers at the other RPM already.
    func testANewRPMDoesNotClearASuspicion() throws {
        for s in [spec(4), spec(6), spec(8)] {
            for minutes in [1.25, 3, 8, 20, 40] {
                var f = try Flight(s)
                f.fly(6)
                f.stopped = 1
                f.fly(0.35)
                f.rpm = 2_200
                f.fly(minutes)
                XCTAssertEqual(f.told, [], "\(s.cylinders) cylinders, \(minutes) minutes: nobody knows how it was there")
                f.rpm = 2_400
                f.fly(6)
                XCTAssertEqual(f.told.count, 1, "\(s.cylinders) cylinders, \(minutes) minutes at the other RPM: \(f.said.map(\.kind))")
            }
        }
    }

    /// Something odd for a moment, and then all is as before: it was chance, and it does not go on listening because of it.
    func testAGoodLookSettlesASuspicion() throws {
        var f = try Flight(spec(4))
        f.fly(10)
        f.stopped = 1
        f.beatDB -= 2.5
        f.fly(0.1)
        f.stopped = 0
        f.beatDB += 2.5
        f.fly(1)
        let before = f.looks
        f.fly(10)
        XCTAssertEqual(f.said, [])
        XCTAssertLessThan(f.looks - before, 22, "nothing is suspicious any more, so it listens only now and then")
    }

    // MARK: a suspicion that is never told

    /// One odd look at an RPM that is not flown again: nothing clears that suspicion. About a quarter of an hour later the pilot sets a new RPM, a cylinder
    /// stops, and after three looks there are bumps for a minute. The old suspicion must not take the three along into what is usual: at an RPM that is so
    /// new, the only question that can answer is whether it is louder than ever.
    func testAnOldSuspicionHidesNothing() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            for seconds in stride(from: 780.0, through: 900, by: 24) {
                var f = try Flight(s)
                f.fly(20)
                let odd = f.time
                f.stopped = 0.6
                f.fly(0.1)
                f.stopped = 0
                f.rpm = 2_250
                while f.time < odd + seconds - 40 { f.fly(0.1) }
                f.rpm = 2_100
                f.fly(0.6)
                f.stopped = 1
                f.beatDB -= 2.5
                for _ in 0..<3 { f.fly(0.1) }
                XCTAssertEqual(f.told, [])
                f.spread = 0.014
                f.fly(1)
                f.spread = 0.002
                f.fly(3)
                XCTAssertEqual(f.told.count, 1, "\(s.cylinders) cylinders, \(seconds) seconds after the odd look: \(f.said.map(\.kind))")
            }
        }
    }

    /// A harmless sound is suspicious for a quarter of an hour, and then its looks are learned one by one. A cylinder that stopped a minute before that is
    /// not learned along with them, though bumps hide it just then.
    func testDoubtfulLooksAreLearnedOneByOne() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            for minutes in [13.75, 14, 14.25, 14.5] {
                var f = try Flight(s)
                f.between = 0.4
                f.fly(20)
                f.between = 0.65
                f.beatDB -= 0.6
                f.fly(minutes)
                f.stopped = 0.8
                f.beatDB -= 1
                for _ in 0..<2 { f.fly(0.1) }
                XCTAssertEqual(f.told, [])
                f.spread = 0.014
                f.fly(1)
                f.spread = 0.002
                f.fly(4)
                XCTAssertEqual(f.told.count, 1, "\(s.cylinders) cylinders, \(minutes) minutes after the harmless sound began: \(f.said.map(\.kind))")
            }
        }
    }

    /// Something rattles from then on: suspicious in every look, and never told. After five minutes it listens only now and then, for ten. A cylinder that
    /// stops in that time is louder than all that was odd before, and is told as soon as any other. Also in a climb, where the beat is louder than usual.
    func testARattleHidesNoCylinder() throws {
        for s in [spec(4), spec(6), spec(8)] {
            for quieter in [2.5, -0.5] {
                for minutes in stride(from: 1.0, through: 25, by: 2) {
                    var f = try Flight(s)
                    f.fly(25)
                    f.rattle = 0.5
                    f.fly(minutes)
                    XCTAssertEqual(f.told, [])
                    let after = f.stopCylinder(quieter: quieter)
                    XCTAssertLessThan(after ?? .infinity, 120, "\(s.cylinders) cylinders, \(quieter) dB, \(minutes) minutes after the rattle began")
                }
            }
        }
    }

    /// With more power everything gets louder, the beat as well. That is not suspicious, and no reason to listen without a pause.
    func testMorePowerIsNotSuspicious() throws {
        for s in [spec(4), spec(6), spec(8)] {
            for isLouder in [true, false] {
                var f = try Flight(s)
                f.fly(25)
                f.rpm = 2_500
                f.between = 0.4
                f.beatDB += isLouder ? 3 : -1
                f.fly(3)                // RPM is new, and that is learned without a pause
                let before = f.looks
                f.fly(6)
                XCTAssertEqual(f.told, [])
                if isLouder { XCTAssertLessThan(f.looks - before, 20, "\(s.cylinders) cylinders") }
                else { XCTAssertGreaterThan(f.looks - before, 20, "\(s.cylinders) cylinders: the beat did not get louder") }
            }
        }
    }

    /// It is part of the usual sound in the end: nothing is suspicious any more, and it listens only now and then.
    func testARattleBecomesUsual() throws {
        for s in [spec(4), spec(6), spec(8)] {
            for rattle in [Float(0.5), 1] {             // the second is louder than all before, so another question asks about it as well
                var f = try Flight(s)
                f.fly(25)
                let begin = f.looks
                f.rattle = rattle
                f.fly(15)
                XCTAssertLessThan(f.looks - begin, 70, "\(s.cylinders) cylinders, \(rattle): it does not listen without a pause all that time")
                f.fly(25)
                XCTAssertEqual(f.told, [])
                let before = f.looks
                f.fly(20)
                XCTAssertLessThan(f.looks - before, 42, "\(s.cylinders) cylinders, \(rattle)")
            }
        }
    }

    /// A cylinder stops, and after a few looks another app comes to the front. The time without a look proves nothing, however long it is.
    func testASuspicionOutlastsAHole() throws {
        for s in [spec(4), spec(6, .fixedPitch)] {
            for looks in 1...4 {
                for minutes in [2.0, 16, 60] {
                    var f = try Flight(s)
                    f.fly(20)
                    f.stopped = 1
                    for _ in 0..<looks { f.fly(0.1) }
                    XCTAssertEqual(f.told, [])
                    f.time += 60 * minutes
                    let after = f.stopCylinder()
                    XCTAssertLessThan(after ?? .infinity, 150, "\(s.cylinders) cylinders, \(looks) looks and then \(minutes) minutes without one")
                }
            }
        }
    }

    /// A cylinder stops early in the flight, and RPM falls. Then nobody listens for some minutes, and after that it is too late to ask about the fall. So
    /// the next look is not odd by itself, but it does not say that all is well either.
    func testALookLongAfterRPMFellSettlesNothing() throws {
        for cylinders in [4, 6] {
            for looks in 1...4 {
                for minutes in [0.0, 5, 30] {
                    var f = try Flight(spec(cylinders, .fixedPitch))
                    f.fly(6)
                    f.stopped = 1
                    f.rpm = 2_256
                    f.beatDB -= 4
                    for _ in 0..<looks { f.fly(0.1) }
                    XCTAssertEqual(f.told, [])
                    f.time += 60 * minutes
                    f.fly(2)
                    XCTAssertEqual(f.told.count, 1, "\(cylinders) cylinders, \(looks) looks and then \(minutes) minutes without one: \(f.said.map(\.kind))")
                }
            }
        }
    }

    /// The pilot goes down at the same RPM. How the engine sounds in a descent was not known before, so that clears no suspicion.
    func testADescentClearsNoSuspicion() throws {
        for s in [spec(4), spec(6)] {
            for fpm in [-500.0, 500] {
                for minutes in [1.0, 2, 4, 12] {
                    var f = try Flight(s)
                    f.fly(6)
                    f.stopped = 1
                    f.beatDB -= 1
                    f.fly(0.1)
                    XCTAssertEqual(f.told, [])
                    f.fly(minutes) { f, t in f.altitudeFt = 4_500 + fpm * t / 60 }
                    f.fly(6)
                    XCTAssertEqual(f.told.count, 1, "\(s.cylinders) cylinders, \(minutes) minutes at \(fpm) ft/min: \(f.said.map(\.kind))")
                }
            }
        }
    }

    /// Radio calls cover two looks of three. Nothing odd can be heard in those, and that clears no suspicion.
    func testNoiseClearsNoSuspicion() throws {
        for s in [spec(4), spec(6)] {
            for first in 0..<3 {
                var f = try Flight(s), n = first
                f.fly(20)
                f.stopped = 1
                f.beatDB -= 2.5
                f.fly(3) { f, _ in
                    f.hiss = n % 3 == 0 ? 0.05 : 1.5
                    n += 1
                }
                f.hiss = 0.05
                f.fly(3)
                XCTAssertEqual(f.told.count, 1, "\(s.cylinders) cylinders, \(first): \(f.said.map(\.kind))")
            }
        }
    }

    /// A cylinder stops, and after two looks it is very loud in the cabin: rain, or an open window. Nobody hears whether the fault is still there, and a
    /// quarter of an hour of that does not make it usual.
    func testALongNoiseHidesNothing() throws {
        for s in [spec(4), spec(6)] {
            for minutes in [16.0, 25] {
                var told = 0
                for engine in 0..<8 {
                    var f = try Flight(s, engine: UInt64(engine))
                    f.fly(20)
                    f.stopped = 1
                    f.beatDB -= 2.5
                    for _ in 0..<2 { f.fly(0.1) }
                    f.hiss = 1.5
                    f.fly(minutes)
                    f.hiss = 0.05
                    f.fly(3)
                    if f.told.count == 1 { told += 1 }
                }
                XCTAssertGreaterThanOrEqual(told, 7, "\(s.cylinders) cylinders, \(minutes) minutes of noise")
            }
        }
    }

    /// After more than one cylinder can make, somebody moved the iPad: everything is learned anew.
    func testLouderThanACylinderCanBeIsNoNotice() throws {
        var f = try Flight(spec(4))
        f.fly(20)
        f.stopped = 2.5
        f.fly(20)
        XCTAssertEqual(f.told, [])
        // At a new RPM no pattern shows that it was moved. So loud, it is no cylinder all the same.
        f = try Flight(spec(4))
        f.fly(20)
        f.rpm = 2_200
        f.stopped = 2.5
        f.beatDB -= 2.5
        f.fly(4)
        XCTAssertEqual(f.told, [])
    }

    /// The loudest look of a few minutes is soon passed. So it takes more then than it does after ten minutes.
    func testTheFirstMinutesNeedMoreProof() throws {
        /// The weakest sound that is told at a new RPM, in cylinders.
        func least(after minutes: Double) throws -> Float {
            for size in stride(from: Float(0.2), through: 1.2, by: 0.05) {
                var f = try Flight(spec(4))
                f.fly(minutes)
                f.rpm = 2_200
                f.stopped = size
                f.beatDB -= 2.5
                f.fly(2)
                if f.told.contains(.loudest) { return size }
            }
            return .infinity
        }
        let early = try least(after: 8), late = try least(after: 12)
        XCTAssertLessThan(late, 0.8)
        XCTAssertGreaterThan(early, late * 1.15, "about 2 dB more")
        XCTAssertLessThan(early, 1, "but a stopped cylinder is told")
    }

    /// With the throttle back there is hardly any sound between the beats, whatever is wrong. It is not judged and not learned, until it has been so for
    /// `mostQuiet` looks: about six minutes, or less when RPM is restless.
    func testTheDescentIsNotJudged() throws {
        var f = try Flight(spec(4))
        f.fly(20)
        f.beatDB -= 13
        f.stopped = 1
        f.jumps = 4
        f.fly(4) { f, t in f.altitudeFt = 4_500 - 500 * t / 60 }
        XCTAssertEqual(f.said, [])
        XCTAssertTrue(f.last.isTooQuiet)
        f.beatDB += 13
        f.stopped = 0
        f.jumps = 0.3
        f.fly(20)
        XCTAssertEqual(f.said, [], "and afterwards everything is as before")
        f.missHard()
        f.fly(6)
        XCTAssertEqual(f.told, [.uneven], "had it learned the descent, this would be nothing new")
    }

    /// The same right after the device was moved, when it has not been heard from there yet. But a quieter place is no throttle.
    func testTheDescentAfterAMoveIsNotJudged() throws {
        var f = try Flight(spec(4))
        f.fly(20)
        f.watch.deviceMoved()
        f.beatDB -= 18
        f.jumps = 4
        f.fly(4) { f, t in f.altitudeFt = 4_500 - 500 * t / 60 }
        XCTAssertEqual(f.said, [])
        XCTAssertTrue(f.last.isTooQuiet)
        f.beatDB += 18
        f.jumps = 0.3
        f.fly(20)
        XCTAssertEqual(f.said, [])
        f.watch.deviceMoved()
        f.beatDB -= 18
        f.fly(20)
        f.jumps = 3
        f.fly(4)
        XCTAssertEqual(f.told, [.uneven], "it is known there by now")
    }

    /// A glide of many minutes from a new place is heard in the end. An engine that idles runs less evenly than one in cruise, and that is no news.
    func testAGlideIsNotComparedWithCruise() throws {
        var f = try Flight(spec(4))
        f.fly(20)
        f.watch.deviceMoved()
        f.beatDB -= 13
        f.jumps = 2
        f.fly(12) { f, t in f.altitudeFt = 9_500 - 500 * t / 60 }
        XCTAssertEqual(f.said, [])
    }

    /// In a cruise through bumps hardly a look is steady. How loud the engine was there is known all the same, so the throttle is back now.
    func testADescentAfterACruiseInBumps() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            var f = try Flight(s)
            f.spread = 0.008
            f.fly(20)
            f.rpm = 2_250
            f.beatDB -= 8
            f.jumps = 1.5
            f.fly(10) { f, t in f.altitudeFt = 9_500 - 500 * t / 60 }
            XCTAssertEqual(f.said, [], "\(s.cylinders) cylinders")
        }
    }

    /// In bumps the engine is louder and quieter with its RPM. A look that was as quiet as the descent is now was no descent.
    func testADescentIsNotComparedWithBumps() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            var f = try Flight(s), n = 0
            f.spread = 0.008
            f.fly(20) { f, _ in
                f.beatDB = n % 3 == 0 ? -27 : -20
                n += 1
            }
            f.rpm = 2_250
            f.beatDB = -28
            f.jumps = 1.5
            f.fly(10) { f, t in f.altitudeFt = 9_500 - 500 * t / 60 }
            XCTAssertEqual(f.said, [], "\(s.cylinders) cylinders")
        }
    }

    /// After a hole in the altitude nobody knows what the airplane did in it. Half a minute of readings is not a minute and a half.
    func testLevelNeedsEnoughReadings() {
        var c = ClimbMeter()
        for t in stride(from: 0.0, through: 200, by: 4) { c.add(4_500, at: t) }
        XCTAssertTrue(c.isLevel(within: 200, now: 200))
        for t in stride(from: 300.0, through: 340, by: 4) { c.add(4_500, at: t) }
        XCTAssertFalse(c.isLevel(within: 200, now: 340))
        for t in stride(from: 344.0, through: 356, by: 4) { c.add(4_500, at: t) }
        XCTAssertFalse(c.isLevel(within: 200, now: 356), "nor is a little less than a minute")
        for t in stride(from: 360.0, through: 372, by: 4) { c.add(4_500, at: t) }
        XCTAssertTrue(c.isLevel(within: 200, now: 372))
    }

    /// Something lies on the microphone from now on: everything is 11 dB quieter. After a while that is the new normal, and a fault is told.
    func testAQuieterEngineIsLearnedAnew() throws {
        var f = try Flight(spec(4))
        f.fly(20)
        f.beatDB -= 11
        f.fly(25)
        XCTAssertEqual(f.said, [])
        f.stopped = 1
        f.beatDB -= 2.5
        f.fly(5)
        XCTAssertEqual(f.told.count, 1, "\(f.told)")
    }

    /// The pilot flies slowly for a while, and in that time a cylinder stops. So far back on the throttle it is hardly heard. When the power comes
    /// back it is, and it is compared with the time before.
    func testACylinderThatStopsWithTheThrottleBack() throws {
        for cylinders in [4, 6] {
            for isHealthy in [false, true] {
                for (minutes, rpm) in [(3.0, 2_400.0), (8, 2_400), (8, 2_250), (30, 2_400)] {
                    var f = try Flight(spec(cylinders))
                    f.fly(20)
                    f.beatDB -= 12
                    f.fly(1)
                    f.stopped = isHealthy ? 0 : 1
                    f.fly(minutes)
                    XCTAssertEqual(f.told, [], "\(cylinders) cylinders, \(minutes) minutes: too quiet to say anything")
                    f.rpm = rpm
                    f.beatDB += isHealthy ? 12 : 9.5
                    f.fly(3)
                    XCTAssertEqual(f.told.count, isHealthy ? 0 : 1, "\(cylinders) cylinders, \(minutes) minutes: \(f.told)")
                }
            }
        }
    }

    /// An hour with the throttle back, at the same RPM. What was learned before that is still there when the power comes back.
    func testAnHourOfLowPowerForgetsNothing() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            for minutes in [20.0, 60, 120] {
                var f = try Flight(s)
                f.fly(40)
                f.beatDB -= 12
                f.fly(minutes)
                XCTAssertEqual(f.said, [])
                f.beatDB += 12
                let after = f.stopCylinder(quieter: 1.5)
                XCTAssertLessThan(after ?? .infinity, 100, "\(s.cylinders) cylinders, after \(minutes) minutes")
            }
        }
    }

    /// The pilot flies slowly for long, with a burst of power every eight minutes that is heard in one look or in two. How the engine sounds with the
    /// throttle back stays known, and a cylinder that stops there a minute after a burst is told.
    func testABurstOfPowerForgetsNothing() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            for long in [1, 2] {
                for isHealthy in [false, true] {
                    var f = try Flight(s), burst = 480.0, loud = 0
                    f.fly(20)
                    for stopped in [Float(0), isHealthy ? 0 : 1] {
                        f.stopped = stopped
                        f.fly(stopped > 0 ? 7 : 42) { f, t in
                            if t >= burst { burst = t + 480; loud = long }
                            let isLoud = loud > 0
                            loud = max(0, loud - 1)
                            f.beatDB = (isLoud ? -20 : -32) - (stopped > 0 ? 2 : 0)
                            if s.propeller == .fixedPitch { f.rpm = isLoud ? 2_400 : 1_920 }
                        }
                        burst = 480
                        XCTAssertEqual(f.told.count, stopped > 0 ? 1 : 0, "\(s.cylinders) cylinders, \(s.propeller), \(long): \(f.said.map(\.kind))")
                    }
                }
            }
        }
    }

    /// RPM falls as the misses begin. The notice about them has both RPMs in it, so three minutes later nothing more is said about the fall.
    func testTheFallOfRPMIsPartOfTheNotice() throws {
        for s in [spec(4, .fixedPitch), spec(6, .fixedPitch)] {
            var f = try Flight(s)
            f.fly(25)
            f.rpm *= 0.892
            f.beatDB -= 2.5
            f.stopped = 1
            f.jumps = 3
            f.fly(12)
            XCTAssertEqual(f.said.map(\.kind), [.uneven], "\(s.cylinders) cylinders")
        }
    }

    /// Misses that begin right after such a time are compared with the minutes before it.
    func testMissesAfterLowPower() throws {
        for minutes in [8.0, 15] {
            var f = try Flight(spec(4))
            f.fly(20)
            f.beatDB -= 12
            f.fly(minutes)
            f.beatDB += 12
            f.fly(0.7)
            XCTAssertEqual(f.said, [])
            f.jumps = 2.2
            f.fly(1)
            XCTAssertEqual(f.told, [.uneven], "\(minutes) minutes")
        }
    }

    /// The device was moved while the throttle was back, and somebody noticed that. Then the sound is not compared with the one before.
    func testAMoveWithTheThrottleBackIsNoNotice() throws {
        var f = try Flight(spec(4))
        f.fly(20)
        f.beatDB -= 12
        f.fly(10)
        f.watch.deviceMoved()
        f.beatDB += 12
        f.between = 0.7
        f.fly(20)
        XCTAssertEqual(f.said, [])
    }

    /// Looks follow each other quickly when something is suspicious. A dozen quiet ones are no quiet minutes then.
    func testAQuietMinuteIsNotLearnedAnew() throws {
        var f = try Flight(spec(4))
        f.fly(20)
        f.beatDB -= 12
        f.fly(4) { f, t in f.jumps = Int(t / 8) % 3 == 0 ? 3 : 0.3 }
        XCTAssertEqual(f.said, [])
        XCTAssertTrue(f.last.isTooQuiet, "after \(f.looks) looks")
        f.jumps = 0.3
        f.fly(8)
        XCTAssertFalse(f.last.isTooQuiet, "but after some minutes more it is how the engine sounds now")
    }

    // MARK: rhythm

    /// Also without an altitude, where nobody knows whether it is level flight, and the question about hard misses is not asked.
    func testUnevenRunning() throws {
        for s in [spec(4), spec(9)] {
            for altitude in [4_500.0, nil] {
                var f = try Flight(s)
                f.altitudeFt = altitude
                f.fly(20)
                let since = f.time
                f.jumps = 3
                f.fly(3)
                XCTAssertEqual(f.told, [.uneven], "\(s.cylinders) cylinders, \(altitude.map { "\($0)" } ?? "no") ft")
                XCTAssertLessThan(try XCTUnwrap(f.said.first(where: \.isSure)).time - since, 80)
            }
        }
    }

    /// When many firings are missing, the engine is so quiet that it sounds throttled back. But an airplane that has been level for a while
    /// needs its power. In a descent or without an altitude it may be a glide, and a glide is not judged.
    func testHardMissesInLevelFlight() throws {
        func flight(_ s: PowerplantSpec, fpm: Double? = 0, learned: Double = 20, jumps: Double = 4) throws -> Flight {
            var f = try Flight(s)
            if fpm == nil { f.altitudeFt = nil }
            f.fly(learned)
            f.missHard()
            f.jumps = jumps
            f.fly(6) { f, t in if let fpm { f.altitudeFt = 9_500 + fpm * t / 60 } }
            return f
        }
        for s in [spec(4), spec(6), spec(7), spec(4, .fixedPitch)] {
            var f = try flight(s)
            XCTAssertEqual(f.told, [.uneven], "\(s.cylinders) cylinders")
            let n = try XCTUnwrap(f.said.first)
            XCTAssertEqual(n.jumps, 4, accuracy: 1.5)
            XCTAssertEqual(n.usualJumps, 0.3, accuracy: 0.1)
            XCTAssertGreaterThan(n.before.count, 0, "and something to show it with")
            f.fly(10)
            XCTAssertEqual(f.told.count, 1, "it is said once")
            f.jumps = 8
            f.fly(3)
            XCTAssertEqual(f.told.count, 2, "and again when it is much worse")
        }
        XCTAssertEqual(try flight(spec(4), fpm: -500).said, [], "going down")
        XCTAssertEqual(try flight(spec(4), fpm: nil).said, [], "nobody knows")
        XCTAssertEqual(try flight(spec(4), learned: 3).said, [], "hardly anything to compare with")
        XCTAssertEqual(try flight(spec(4), jumps: 1.5).said, [], "a healthy engine with the throttle well back runs like that")
    }

    /// An engine that catches for some seconds now and then still misses hard. The good looks between must not teach it the misses.
    func testAGoodLookBetweenHardMisses() throws {
        for spread in [0.002, 0.008] {
            for first in 0..<3 {            // the good look is the third, the second or the first of each three
                var f = try Flight(spec(4)), n = first
                f.fly(20)
                f.fly(5) { f, _ in
                    let isGood = n % 3 == 2
                    f.jumps = isGood ? 0.3 : 4
                    f.beatDB = isGood ? -20 : -28
                    f.spread = isGood ? 0.002 : spread
                    n += 1
                }
                XCTAssertEqual(f.told, [.uneven], "spread \(spread), \(first)")
            }
        }
    }

    /// It missed hard in one look, and runs well in the next. It listens on without a pause, or the looks that count would come too late.
    func testItListensOnAfterAHardMiss() throws {
        var f = try Flight(spec(4))
        f.fly(20)
        f.jumps = 4
        f.beatDB = -28
        f.fly(0.1)
        f.jumps = 0.3
        f.beatDB = -20
        f.fly(0.1)
        XCTAssertEqual(f.last.pace, .now)
        f.fly(2)
        XCTAssertEqual(f.last.pace, .later)
    }

    /// Misses in one look of five for some minutes, and then in most of them. The good looks between must not make the first ones part of the usual sound.
    func testMissesThatGetMoreAreTold() throws {
        for s in [spec(4), spec(9)] {
            var f = try Flight(s), n = 0
            f.altitudeFt = nil              // so that the question about hard misses is not asked
            f.fly(20)
            f.fly(9) { f, _ in
                f.jumps = n % 5 == 0 ? 2.5 : 0.3
                n += 1
            }
            XCTAssertEqual(f.said, [])
            f.fly(4) { f, _ in
                f.jumps = n % 5 == 0 ? 0.3 : 2.5
                n += 1
            }
            XCTAssertEqual(f.told, [.uneven], "\(s.cylinders) cylinders")
        }
    }

    /// Good looks come between the first bad ones. As long as nobody knows whether the bad ones were chance, none of them is learned.
    func testGoodLooksBetweenBadOnesSettleNothing() throws {
        for quieter in [0.0, 8] {           // with 8 dB less it sounds throttled back, and only the question about hard misses is asked
            var f = try Flight(spec(4)), n = 0
            f.fly(20)
            f.fly(4) { f, _ in
                let isGood = n < 6 && n % 2 == 1
                f.jumps = isGood ? 0.3 : 4
                f.beatDB = isGood ? -20 : -20 - quieter
                n += 1
            }
            XCTAssertEqual(f.told, [.uneven], "\(quieter) dB quieter")
        }
    }

    /// An engine that stumbles now and then does so all its life. The looks after it are good, so it was chance, and it is learned: some minutes of the
    /// same are nothing new then. It stumbles at any RPM, so good looks at another one are as good.
    func testWhatWasChanceIsLearned() throws {
        for step in [0.0, 90] {
            var f = try Flight(spec(4))
            f.rpm = 2_500
            f.fly(15)
            for _ in 0..<4 {
                f.jumps = 2.5
                f.fly(0.1)
                f.jumps = 0.3
                f.rpm -= step
                f.fly(6)
            }
            XCTAssertEqual(f.said, [])
            f.jumps = 2.5
            f.fly(4)
            XCTAssertEqual(f.said, [], "RPM \(step) lower each time")
        }
    }

    /// The misses go on for an hour, and RPM is too restless for any of these looks to be learned. They are told once, also when the look that was told is
    /// the best of them.
    func testMissesThatGoOnAreToldOnce() throws {
        for jumps in [[4.0], [7, 7, 7, 4, 7]] {
            var f = try Flight(spec(4)), n = 0
            f.fly(20)
            f.missHard()
            f.fly(60) { f, _ in
                f.jumps = jumps[n % jumps.count]
                n += 1
            }
            XCTAssertEqual(f.told, [.uneven], "\(jumps)")
        }
    }

    /// At first RPM is too restless for a look to be learned, and then it is not. They are the same misses.
    func testTheSameMissesAreToldOnce() throws {
        for (spread, minutes) in [(0.008, 10.0), (0.014, 60)] {         // with the second RPM never settles, and no look is learned
            var f = try Flight(spec(4))
            f.fly(20)
            f.jumps = 4
            f.spread = 0.014
            f.fly(0.8)
            f.spread = spread
            f.fly(minutes)
            XCTAssertEqual(f.told, [.uneven], "spread \(spread)")
        }
    }

    /// The plug is clean again, and later it is not.
    func testMissesThatWereGoneForLongAreToldAgain() throws {
        for (minutes, times) in [(15.0, 1), (25, 2), (60, 2)] {
            var f = try Flight(spec(4))
            f.fly(20)
            for _ in 0..<2 {
                f.jumps = 4
                f.spread = 0.014
                f.fly(0.8)
                f.spread = 0.008
                f.fly(5)
                f.jumps = 0.3
                f.spread = 0.002
                f.fly(minutes)
            }
            XCTAssertEqual(f.told, [EngineNotice.Kind](repeating: .uneven, count: times), "gone for \(minutes) minutes")
        }
    }

    /// An engine at idle runs unevenly, and rising air can keep an airplane level. Its tones say that it is at idle, or how quiet it is.
    func testIdleInLevelFlightIsNotTold() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            for (isIdle, quieter) in [(true, 12.0), (true, 16), (false, 24)] {
                var f = try Flight(s)
                f.fly(20)
                f.beatDB -= quieter
                f.isIdle = isIdle
                f.jumps = 4
                f.spread = 0.014
                f.fly(5)
                f.spread = 0.008
                f.fly(5)
                XCTAssertEqual(f.said, [], "\(s.cylinders) cylinders, \(quieter) dB quieter")
                f.beatDB += quieter
                f.isIdle = false
                f.jumps = 0.3
                f.spread = 0.002
                f.fly(20)
                XCTAssertEqual(f.said, [])
                f.missHard()
                f.fly(6)
                XCTAssertEqual(f.told, [.uneven], "nothing of it was learned, or this would be nothing new")
            }
        }
        var odd = try Flight(spec(4))
        odd.fly(20)
        odd.beatDB -= 7
        odd.fly(3)
        XCTAssertFalse(odd.last.isTooQuiet, "a little less power")
        odd.isIdle = true
        odd.fly(3)
        XCTAssertTrue(odd.last.isTooQuiet, "as quiet as that, but at idle")
    }

    /// As soon as the engine is as loud as before, the card must not say that it is quiet, also when RPM moves too much to compare anything.
    func testALoudEngineIsNotCalledQuiet() throws {
        var f = try Flight(spec(4))
        f.fly(20)
        f.beatDB -= 13
        f.fly(4)
        XCTAssertTrue(f.last.isTooQuiet)
        f.beatDB += 13
        f.spread = 0.014
        f.fly(1)
        XCTAssertFalse(f.last.isTooQuiet)
        XCTAssertFalse(f.last.isCompared)
        XCTAssertTrue(f.last.isEngine)
    }

    /// After two minutes the card must not go on to say that the first two minutes are not compared.
    func testTheFirstTwoMinutesEnd() throws {
        var f = try Flight(spec(4))
        f.spread = 0.014            // RPM never settles
        f.fly(1.5)
        XCTAssertEqual(f.watch.state, .settling)
        f.fly(2)
        XCTAssertEqual(f.watch.state, .learning)
    }

    /// Two of five looks are a gust or a hand on the throttle.
    func testAFewUnevenLooksAreNoNotice() throws {
        var f = try Flight(spec(4)), n = 0
        f.fly(20)
        f.fly(20) { f, _ in f.jumps = [3, 0.3, 0.3, 3, 0.3][n % 5]; n += 1 }
        XCTAssertEqual(f.said, [])
    }

    /// Three of five are for the list, and again when it goes on for ten minutes. Each time the line in the list is about a bad look.
    func testAHintIsAboutABadLook() throws {
        for first in 0..<5 {
            var f = try Flight(spec(4)), n = first
            f.fly(20)
            f.fly(14) { f, _ in
                f.jumps = [3, 3, 0.3, 3, 0.3][n % 5]
                n += 1
            }
            XCTAssertEqual(f.told, [])
            XCTAssertEqual(f.said.map(\.kind), [.uneven, .uneven])
            XCTAssertGreaterThan(f.said.map(\.jumps).min() ?? 0, 1, "it begins with number \(first)")
        }
    }

    /// A look that followed only one tone of the engine says nothing about its rhythm: no proof, no excuse, and nothing to compare with. The height
    /// is not known here, or the question about hard misses would answer as well.
    func testALookWithOneToneSaysNothingAboutTheRhythm() throws {
        var f = try Flight(spec(4)), n = 0
        f.altitudeFt = nil
        f.fly(20)
        f.jumps = .nan
        f.fly(40)
        f.jumps = 0.3
        f.fly(20)
        XCTAssertEqual(f.said, [])
        f.fly(5) { f, _ in f.jumps = n % 2 == 1 ? .nan : 3; n += 1 }
        XCTAssertEqual(f.told, [.uneven], "every other look shows it, and those between do not speak against it")
        // Two of five are a gust (`testAFewUnevenLooksAreNoNotice`), also with such looks between them.
        f = try Flight(spec(4))
        f.altitudeFt = nil
        f.fly(20)
        n = 0
        f.fly(20) { f, _ in f.jumps = n % 2 == 1 ? .nan : [3, 0.3, 0.3, 3, 0.3][n / 2 % 5]; n += 1 }
        XCTAssertEqual(f.said, [], "nor are they a proof")
    }

    /// A strong misfire moves RPM as well, so in some looks nothing can be said about the rhythm. They must not count against it. Where
    /// the engine is not heard at all, they do: there the sound is too poor for a conclusion.
    func testLooksWhoseRPMMovesDoNotCount() throws {
        for isHeard in [true, false] {
            for altitude in [4_500.0, nil] {
                var f = try Flight(spec(4)), n = 0
                f.altitudeFt = altitude
                f.fly(20)
                let usual = f.rpm
                f.jumps = 3
                f.fly(5) { f, _ in
                    f.spread = isHeard && n % 2 == 1 ? 0.016 : 0.002
                    f.rpm = !isHeard && n % 2 == 1 ? .nan : usual
                    n += 1
                }
                XCTAssertEqual(f.told, isHeard ? [.uneven] : [], "\(altitude.map { "\($0)" } ?? "no") ft")
            }
        }
    }

    // MARK: after a notice

    /// What was told belongs to the engine from then on, and is not told again. Something else on top of it is, a few minutes later.
    func testAnotherFaultAfterTheFirstIsTold() throws {
        for pause in [4.0, 15, 40] {
            var f = try Flight(spec(4))
            f.fly(20)
            f.jumps = 3                 // it misses now and then
            f.fly(pause)
            XCTAssertEqual(f.told, [.uneven])
            f.stopped = 1               // and then one cylinder stops
            f.beatDB -= 2.5
            f.fly(5)
            XCTAssertEqual(f.told.count, 2, "after \(pause) minutes: \(f.told)")
            XCTAssertTrue(f.told.last == .changed || f.told.last == .loudest, "\(f.told)")
            f.fly(40)
            XCTAssertEqual(f.told.count, 2, "each of them once: \(f.told)")
        }
    }

    /// The pilot was warned about a sound that was harmless and stays. Minutes later a cylinder stops, and RPM falls. That is compared with the sound that
    /// was told. When the pilot only takes power back, there is no more between the beats than before, and nothing is said.
    func testAStoppedCylinderAfterAHarmlessNotice() throws {
        for cylinders in [4, 6] {
            for minutes in [3.5, 8, 14, 17] {
                for isStopped in [true, false] {
                    var f = try Flight(spec(cylinders, .fixedPitch))
                    f.fly(20)
                    f.rattled = .all
                    f.rattle = 0.5
                    while f.told.isEmpty && f.time < 2_600 { f.fly(0.1) }
                    f.fly(minutes)
                    XCTAssertEqual(f.told.count, 1, "the harmless one")
                    f.rpm = 2_250
                    f.beatDB -= isStopped ? 4 : 2
                    f.stopped = isStopped ? 1 : 0
                    f.fly(4)
                    XCTAssertEqual(f.told.count, isStopped ? 2 : 1, "\(cylinders) cylinders, \(minutes) minutes later: \(f.told)")
                }
            }
        }
    }

    /// Something hums, is told, and goes on as loud as it is. Then the pilot takes power back: RPM falls as after a stopped cylinder, and the hum is louder
    /// than the beat. But it is no louder than it was.
    func testAToldSoundWithLessPowerIsNotToldAgain() throws {
        for cylinders in [4, 6] {
            for hum in [Float(0.5), 0.65] {
                for (rpm, quieter) in [(2_040.0, 4.5), (1_920, 6), (1_800, 7)] {
                    for minutes in [1.0, 6] {
                        var f = try Flight(spec(cylinders, .fixedPitch))
                        f.fly(20)
                        f.rattled = .all
                        f.rattle = hum
                        f.fly(4)
                        XCTAssertEqual(f.told.count, 1)
                        f.fly(minutes)
                        f.rpm = rpm
                        f.beatDB -= quieter
                        f.rattle *= Float(pow(10, quieter / 20))
                        f.fly(10)
                        XCTAssertEqual(f.told.count, 1, "\(cylinders) cylinders, hum \(hum), \(rpm) RPM after \(minutes) minutes: \(f.told)")
                    }
                }
            }
        }
    }

    /// Something hums for some minutes, again and again, or it goes on and RPM is set back to where it was before that began. Nobody wants to read about
    /// it each time.
    func testTheSameSoundIsToldOnce() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            var f = try Flight(s)
            f.fly(20)
            for _ in 0..<4 {
                f.stopped = 0.5
                f.fly(5)
                f.stopped = 0
                f.fly(15)
            }
            XCTAssertEqual(f.told.count, 1, "\(s.cylinders) cylinders, it comes and goes: \(f.told)")
            f = try Flight(s)
            f.rpm = 2_550
            f.fly(12)
            f.rpm = 2_400
            f.fly(25)
            f.stopped = 0.5
            f.fly(20)
            f.rpm = 2_550
            f.fly(12)
            XCTAssertEqual(f.told.count, 1, "\(s.cylinders) cylinders, it goes on: \(f.told)")
        }
    }

    /// Something hums and is told. It is gone again, and some minutes later a cylinder stops that is hardly louder, and RPM stays where it is.
    func testAnotherSoundThatIsAsLoudIsTold() throws {
        for s in [spec(4), spec(6)] {
            for (gone, size) in [(4.0, Float(1)), (6, 0.8), (12, 0.8), (12, 1)] {
                var f = try Flight(s)
                f.fly(20)
                f.rattle = 0.8
                f.rattled = .all
                f.fly(5)
                XCTAssertEqual(f.told.count, 1)
                f.rattle = 0
                f.fly(gone)
                f.stopped = size
                f.beatDB -= 1
                f.fly(5)
                XCTAssertEqual(f.told.count, 2, "\(s.cylinders) cylinders, gone for \(gone) minutes, then \(size): \(f.told)")
                f.fly(15)
                XCTAssertEqual(f.told.count, 2, "\(s.cylinders) cylinders, this one once as well: \(f.told)")
            }
        }
    }

    /// Something loud hums, is told, and goes on. A cylinder that stops some minutes later is told within a minute and a half: the sound that is known
    /// has not used up the time in which one look follows the other.
    func testAFaultBesideAToldSoundIsToldSoon() throws {
        for s in [spec(4), spec(6)] {
            for minutes in [5.0, 8, 12, 14] {
                var f = try Flight(s)
                f.fly(25)
                f.rattle = 0.8
                f.rattled = .all
                f.fly(minutes)
                XCTAssertEqual(f.told.count, 1)
                let t = f.time
                f.stopped = 1
                f.beatDB -= 2.5
                f.fly(5)
                XCTAssertEqual(f.told.count, 2, "\(s.cylinders) cylinders, \(minutes) minutes later: \(f.told)")
                XCTAssertLessThan(try XCTUnwrap(f.said.last { $0.isSure }).time - t, 100, "\(s.cylinders) cylinders, \(minutes) minutes later")
            }
        }
    }

    /// But when it gets clearly louder, or comes back after more than 20 minutes, that is news.
    func testASoundThatIsNewsAgain() throws {
        for s in [spec(4), spec(6)] {
            for (gone, size, times) in [(0.0, Float(1), 2), (0, 0.8, 2), (0, 0.6, 1), (10, 1, 2), (10, 0.8, 2), (15, 0.5, 1), (25, 0.5, 2), (60, 0.5, 2)] {
                var f = try Flight(s)
                f.fly(20)
                f.stopped = 0.5
                f.fly(5)
                XCTAssertEqual(f.told.count, 1)
                if gone > 0 { f.stopped = 0; f.fly(gone) }
                f.stopped = size
                f.fly(6)
                XCTAssertEqual(f.told.count, times, "\(s.cylinders) cylinders, gone for \(gone) minutes, then \(size): \(f.told)")
            }
        }
    }

    /// Something loud hums and is told. Then it is quiet, and RPM is another one, or the iPad lies somewhere else. When it is as loud again there, nobody
    /// knows whether it is the same: it can be a cylinder that stops. So it is told once more, and then no more.
    func testASoundThatBeginsAnewElsewhereIsToldOnceMore() throws {
        for s in [spec(4), spec(6)] {
            for isMoved in [false, true] {
                for size in [Float(0.5), 0.8, 1] {
                    var f = try Flight(s)
                    f.rpm = 2_500
                    f.fly(12)
                    f.rpm = 2_300
                    f.fly(12)
                    f.rattled = .all
                    f.rattle = size
                    f.fly(5)
                    XCTAssertEqual(f.told.count, 1)
                    f.rattle = 0
                    if isMoved { f.watch.deviceMoved() } else { f.rpm = 2_500 }
                    f.fly(6)
                    let what = "\(s.cylinders) cylinders, \(size), moved \(isMoved)", after = f.stopCylinder(quieter: 1)
                    XCTAssertLessThan(after ?? .infinity, 120, what)
                    for _ in 0..<4 {
                        f.stopped = 0
                        f.rpm = f.rpm == 2_500 ? 2_300 : 2_500
                        f.fly(6)
                        f.stopped = size
                        f.fly(5)
                    }
                    XCTAssertEqual(f.told.count, 2, "\(what): \(f.told)")
                }
            }
        }
    }

    /// For three minutes after a notice nothing is said. What happens in them is told at their end, and not forgotten.
    func testWhatHappensInTheSilenceIsTold() throws {
        // `spread`: RPM is also too unsteady to compare the tones while it runs unevenly. Then they are compared with those of before.
        for (cylinders, spread) in [(4, 0.002), (6, 0.002), (4, 0.008), (6, 0.008)] {
            for wait in [0.1, 0.6, 1.2] {
                var f = try Flight(spec(cylinders, .fixedPitch))
                f.fly(4)
                f.jumps = 3
                f.spread = spread
                while f.told.isEmpty && f.time < 1_400 { f.fly(0.1) }
                f.fly(wait)
                f.rpm = 2_200
                f.spread = 0.002
                f.stopped = 1
                f.beatDB -= 1                   // with more, the question about the loudest tones answers first
                f.fly(6)
                XCTAssertEqual(f.told, [.uneven, .roughSinceDrop], "\(cylinders) cylinders, \(wait) minutes after the notice, spread \(spread)")
                XCTAssertEqual(try XCTUnwrap(f.said.last).time - f.said[0].time, EngineWatch.quiet, accuracy: 20)
            }
        }
        // At an RPM that was new when the misses began, it can only be compared with the looks that had them.
        for (before, wait) in [(2_300.0, 0.0), (2_300, 0.6), (2_550, 0), (2_550, 0.6)] {
            var f = try Flight(spec(4, .fixedPitch))
            f.rpm = before
            f.fly(5)
            f.rpm = 2_400
            f.fly(0.3)
            f.jumps = 3
            while f.told.isEmpty && f.time < 1_500 { f.fly(0.1) }
            f.fly(wait)
            f.rpm = 2_200
            f.stopped = 1
            f.beatDB -= 1
            f.fly(6)
            XCTAssertEqual(f.told, [.uneven, .roughSinceDrop], "\(before) RPM before, \(wait) minutes after the notice")
            XCTAssertEqual(f.said.last?.usualRPM ?? .nan, 2_400, accuracy: 10)
        }
        // Too short at that RPM to know it. What the pilot flew before then is not what RPM fell from.
        for before in [2_300.0, 2_550] {
            var f = try Flight(spec(4, .fixedPitch))
            f.rpm = before
            f.fly(8)
            f.rpm = 2_400
            f.jumps = 3
            while f.told.isEmpty && f.time < 1_600 { f.fly(0.1) }
            f.rpm = 2_200
            f.stopped = 1
            f.beatDB -= 4
            f.fly(6)
            XCTAssertEqual(f.told, [.uneven, .loudest], "\(before) RPM before")
        }
        var f = try Flight(spec(4))
        f.fly(20)
        f.stopped = 1
        f.beatDB -= 2.5
        f.fly(2)
        f.jumps = 3
        f.fly(3)
        XCTAssertEqual(f.told.count, 2, "\(f.told)")
        XCTAssertEqual(f.told.last, .uneven)
        XCTAssertEqual(try XCTUnwrap(f.said.last).time - XCTUnwrap(f.said.first(where: \.isSure)).time, EngineWatch.quiet, accuracy: 20)
    }

    /// One look in five is good, also the one at the end of the silence. The notice is not about that one.
    func testANoticeIsAboutABadLook() throws {
        for good in 0..<5 {
            var f = try Flight(spec(4)), n = 0
            f.fly(20)
            f.stopped = 1
            f.beatDB -= 2.5
            while f.told.isEmpty && f.time < 3_000 { f.fly(0.1) }
            f.fly(6) { f, _ in
                f.jumps = n % 5 == good ? 0.3 : 3
                n += 1
            }
            let uneven = try XCTUnwrap(f.said.last)
            XCTAssertEqual(uneven.kind, .uneven)
            XCTAssertTrue(uneven.isSure)
            XCTAssertGreaterThan(uneven.jumps, 2, "the good one is number \(good)")
        }
    }

    /// A training flight has a new RPM every few minutes. Each one is learned, but that must not keep the microphone open all the time.
    func testNewRPMsDoNotKeepItListening() throws {
        var f = try Flight(spec(4, .fixedPitch))
        f.fly(90) { f, t in f.rpm = [2_400, 2_150, 2_550, 2_280, 2_050][Int(t / 240) % 5] }
        XCTAssertLessThan(Double(f.looks) * 8, 0.67 * 90 * 60)
        XCTAssertEqual(f.told, [])
    }

    /// Something is louder than ever, and is no cylinder. It listens without a pause for five minutes, and then not any more: the battery. What gets
    /// louder still is something else, and is worth another five.
    func testALoudSoundDoesNotKeepItListening() throws {
        for s in [spec(4), spec(6), spec(4, .fixedPitch)] {
            var f = try Flight(s)
            f.between = 0.4
            f.fly(20)
            f.between = 0.65
            f.beatDB -= 0.6
            f.fly(4)
            XCTAssertEqual(f.last.pace, .now, "\(s.cylinders) cylinders")
            f.fly(4)
            XCTAssertEqual(f.last.pace, .later)
            let before = f.looks
            f.fly(4)
            XCTAssertLessThan(f.looks - before, 13, "of 30 without a pause")
            f.between = 0.9                 // the ten minutes of rest are not over
            f.fly(1)
            XCTAssertEqual(f.last.pace, .now)
            XCTAssertEqual(f.told, [])
        }
    }

    // MARK: RPM of a fixed-pitch prop

    func testRoughSinceRPMFell() throws {
        for isRough in [true, false] {
            var f = try Flight(spec(4, .fixedPitch))
            f.fly(20)
            f.rpm = 2_200
            f.beatDB -= 1                   // with more, the question about the loudest tones answers first
            f.stopped = isRough ? 1 : 0
            f.fly(3)
            XCTAssertEqual(f.told, isRough ? [.roughSinceDrop] : [])
            if isRough { XCTAssertEqual(try XCTUnwrap(f.said.first(where: \.isSure)).usualRPM, 2_400, accuracy: 5) }
        }
    }

    /// The sound had changed some minutes before RPM fell, and was not told. So it says nothing about the fall: the throttle is back.
    func testTheFirstReductionOfPowerIsNoNotice() throws {
        for cylinders in [4, 6] {
            for (minutes, isTold) in [(5.0, false), (7, false), (14, true)] {
                var f = try Flight(spec(cylinders, .fixedPitch))
                f.between = 0.4
                f.rpm = 2_500
                f.fly(minutes)
                f.rpm = 2_300               // the beat fades by 8 dB, and what is between the beats not at all
                f.beatDB -= 8
                f.between = 1
                f.fly(5)
                XCTAssertEqual(f.told, isTold ? [.roughSinceDrop] : [], "\(cylinders) cylinders, after \(minutes) minutes: \(f.said.map(\.kind))")
                XCTAssertEqual(f.said.count, f.told.count)
            }
        }
    }

    func testASoundFromBeforeRPMFellIsNotAboutTheFall() throws {
        for cylinders in [4, 6] {
            for minutes in [4.0, 12] {
                var f = try Flight(spec(cylinders, .fixedPitch))
                f.fly(20)
                f.stopped = 1
                f.filled = .halves          // no cylinder makes this, so it is not told by itself
                f.fly(minutes)
                f.rpm = 2_230
                f.beatDB -= 1
                f.fly(5)
                XCTAssertEqual(f.said, [], "\(cylinders) cylinders, \(minutes) minutes")
            }
        }
    }

    /// Ice takes a few RPM every minute. A hand on the throttle takes them at once.
    func testRPMThatSlidesAway() throws {
        var ice = try Flight(spec(4, .fixedPitch))
        ice.fly(15)
        ice.fly(15) { f, t in f.rpm = 2_400 - 20 * t / 60; f.groundKt = 110 - t / 60 }
        XCTAssertEqual(ice.told, [.rpmSlides])
        let n = try XCTUnwrap(ice.said.first(where: \.isSure))
        XCTAssertEqual(n.usualRPM, 2_400, accuracy: 25)
        XCTAssertEqual(n.rpm, 2_400 - 20 * (n.time - 1_900) / 60, accuracy: 8, "what the tachometer shows at that moment")
        var hand = try Flight(spec(4, .fixedPitch))
        hand.fly(15)
        hand.rpm = 2_200
        hand.groundKt = 100
        hand.fly(30)
        XCTAssertEqual(hand.told, [])
        // Nor is it ice when the pilot slows down in three steps, two minutes apart.
        var steps = try Flight(spec(4, .fixedPitch))
        steps.fly(15)
        steps.fly(30) { f, t in f.rpm = 2_400 - 75 * Double(min(3, Int(t / 130) + 1)) }
        XCTAssertEqual(steps.told, [])
        // Without an altitude it could be a descent with the throttle coming back.
        var unknown = try Flight(spec(4, .fixedPitch))
        unknown.altitudeFt = nil
        unknown.fly(15)
        unknown.fly(15) { f, t in f.rpm = 2_400 - 20 * t / 60 }
        XCTAssertEqual(unknown.told, [])
        var governor = try Flight(spec(4))
        governor.fly(15)
        governor.fly(15) { f, t in f.rpm = 2_400 - 20 * t / 60 }
        XCTAssertEqual(governor.told, [], "with a constant-speed prop, RPM is what the pilot sets")
    }

    /// GPS that has no speed in one look every three minutes does not hide the ice. Without any speed nothing is said: RPM also falls with it.
    func testRPMThatSlidesAwayWhileGPSHasHoles() throws {
        var ice = try Flight(spec(4, .fixedPitch)), next = 1.0
        ice.fly(15)
        ice.fly(15) { f, t in
            f.rpm = 2_400 - 20 * t / 60
            f.groundKt = t / 60 < next ? 110 - t / 60 : nil
            if f.groundKt == nil { next += 3 }
        }
        XCTAssertGreaterThan(next, 12, "there were holes")
        XCTAssertEqual(ice.told, [.rpmSlides])
        var blind = try Flight(spec(4, .fixedPitch))
        blind.fly(15)
        blind.groundKt = nil
        blind.fly(15) { f, t in f.rpm = 2_400 - 20 * t / 60 }
        XCTAssertEqual(blind.told, [])
    }

    /// A valve that sticks now and then takes a tenth of RPM for some seconds, and gives it back. Twice can be a hand on the throttle, and so
    /// can RPM that stays down.
    func testRPMThatDropsAndComesBack() throws {
        func flight(_ s: PowerplantSpec, times: Int, by share: Double, every seconds: Double = 120, fpm: Double = 0, comesBack: Bool = true) throws -> Flight {
            var f = try Flight(s), last = -Double.infinity, n = 0
            f.fly(15)
            f.fly(40) { f, t in
                let isDip = n < times && t - last >= seconds
                if !comesBack, let dip = f.dip { f.rpm *= 1 - dip }
                if isDip { last = t; n += 1 }
                f.dip = isDip ? share : nil
                f.altitudeFt = 4_500 + fpm * t / 60
            }
            return f
        }
        for s in [spec(4, .fixedPitch), spec(7, .fixedPitch)] {
            let f = try flight(s, times: 4, by: 0.1)
            XCTAssertEqual(f.told, [.rpmDips], "\(s.cylinders) cylinders")
            let n = try XCTUnwrap(f.said.first)
            XCTAssertEqual(n.usualRPM, 2_400, accuracy: 5)
            XCTAssertEqual(n.rpm, 2_160, accuracy: 5)
            XCTAssertEqual(n.time - n.since, 2 * 120, accuracy: 100, "from the first until RPM is back from the third")
        }
        let engine = spec(4, .fixedPitch)
        XCTAssertEqual(try flight(engine, times: 2, by: 0.1).said, [], "twice")
        XCTAssertEqual(try flight(engine, times: 9, by: 0.04).said, [], "rough air does this much")
        XCTAssertEqual(try flight(engine, times: 6, by: 0.1, every: 500).said, [], "too far apart")
        XCTAssertFalse(try flight(engine, times: 5, by: 0.06, every: 200, comesBack: false).told.contains(.rpmDips), "power that is taken back in steps")
        var misread = try Flight(engine)
        misread.fly(15)
        for _ in 0..<5 {
            for dip in [0.07, -0.07] {
                misread.dip = dip
                misread.fly(0.1)
                misread.dip = nil
                misread.fly(1.5)
            }
        }
        XCTAssertEqual(misread.said, [], "RPM that jumps up as well as down")
        XCTAssertEqual(try flight(engine, times: 6, by: 0.1, fpm: 500).said, [], "not level: power is changed there")
        XCTAssertEqual(try flight(spec(4), times: 9, by: 0.1).said, [], "a governor")
    }

    /// The pilot takes power back for a minute, twice. The way back is no drop of its own, or two of them would be told as three. Also when somebody
    /// talks so loudly meanwhile that nothing else is heard.
    func testADropThatLastsIsCountedOnce() throws {
        for seconds in [32.0, 48, 56, 64, 72, 96] {
            for (times, isHeard) in [(2, true), (3, true), (2, false), (3, false)] {
                var f = try Flight(spec(4, .fixedPitch))
                f.fly(15)
                for _ in 0..<times {
                    f.dip = 0.1                 // it falls within one look
                    f.fly(0.1)
                    f.dip = nil
                    f.rpm = isHeard ? 2_160 : .nan
                    f.fly((seconds - 8) / 60)
                    f.rpm = 2_400
                    f.dip = 0.1                 // and comes back within another
                    f.fly(0.1)
                    f.dip = nil
                    f.fly(4)
                }
                XCTAssertEqual(f.told, times == 2 ? [] : [.rpmDips], "\(times) times \(seconds) seconds, \(isHeard ? "" : "not ")heard")
            }
        }
    }

    /// In bumps RPM is hardly ever quite steady. But it was seen back, so the next drop is another one, and not the way back from the last.
    func testDropsInBumpsAllCount() throws {
        var f = try Flight(spec(4, .fixedPitch))
        f.fly(15)
        for _ in 0..<2 {
            f.spread = 0.008
            for _ in 0..<2 {
                f.dip = 0.1
                f.fly(0.1)
                f.dip = nil
                f.fly(0.7)
            }
            f.spread = 0.002                // smooth for half a minute
            f.fly(0.5)
        }
        XCTAssertEqual(f.told, [.rpmDips], "four drops, and not two")
    }

    /// The look that hears it begin can end on the way down. What the pilot reads is what the tach showed.
    func testItSaysHowLowRPMWent() throws {
        var f = try Flight(spec(4, .fixedPitch))
        f.fly(15)
        for _ in 0..<3 {
            f.dip = 0.06
            f.fly(0.1)
            f.dip = nil
            f.rpm = 2_112
            f.fly(0.4)
            f.rpm = 2_400
            f.fly(4)
        }
        XCTAssertEqual(f.told, [.rpmDips])
        XCTAssertEqual(f.said.first?.rpm ?? .nan, 2_112, accuracy: 5)
    }

    /// RPM dropped twice, and then the pilot was told about something else. Only what comes after that counts for the next notice.
    func testANoticeStartsTheCountOfDropsOver() throws {
        var f = try Flight(spec(4, .fixedPitch))
        func drop(_ f: inout Flight) {
            f.spread = 0.014
            f.dip = 0.1
            f.fly(0.1)
            f.dip = nil
            f.spread = 0.002
            f.fly(2)
        }
        f.fly(15)
        for _ in 0..<2 { drop(&f) }
        f.jumps = 3
        f.fly(1.5)
        XCTAssertEqual(f.told, [.uneven])
        f.fly(3)
        drop(&f)
        XCTAssertEqual(f.told, [.uneven], "two before it, and one after it")
        for _ in 0..<2 { drop(&f) }
        XCTAssertEqual(f.told, [.uneven, .rpmDips])
    }

    /// Once RPM moved a little, in rough air, and then minutes of looks that say nothing. That doubt is gone, and does not use up the time of the next one.
    func testAnOldDoubtDoesNotSlowItDown() throws {
        var f = try Flight(spec(4, .fixedPitch))
        f.fly(15)
        f.spread = 0.014
        f.dip = 0.035
        f.fly(0.1)
        XCTAssertEqual(f.last.pace, .now)
        f.dip = nil
        f.fly(5.5)
        XCTAssertEqual(f.last.pace, .soon)
        let since = f.time
        f.dip = 0.1
        f.fly(3)
        XCTAssertLessThan(try XCTUnwrap(f.said.first).time - since, 45, "five looks without a pause")
    }

    /// A cylinder that is out every few seconds: RPM never settles, and no look can be compared. It is an engine all the same. With a governor RPM
    /// swings less.
    func testDropsEveryFewSeconds() throws {
        func flight(_ s: PowerplantSpec, by share: Double = 0.1, fpm: Double = 0) throws -> Flight {
            var f = try Flight(s)
            f.fly(15)
            f.dip = share
            f.fly(30) { f, t in f.altitudeFt = 4_500 + fpm * t / 60 }
            return f
        }
        var f = try flight(spec(4, .fixedPitch))
        XCTAssertEqual(f.told, [.rpmDips], "once, as long as it goes on")
        let n = try XCTUnwrap(f.said.first)
        XCTAssertLessThan(n.time - (1_000 + 15 * 60), 90)
        XCTAssertEqual(n.time - n.since, 32, accuracy: 9, "five looks")
        XCTAssertEqual(n.usualRPM, 2_400, accuracy: 5)
        XCTAssertEqual(n.rpm, 2_160, accuracy: 5)
        XCTAssertTrue(f.last.isEngine && f.last.isDrop)
        f.dip = nil
        f.fly(20)
        XCTAssertFalse(f.last.isDrop)
        f.dip = 0.1
        f.fly(5)
        XCTAssertEqual(f.told.count, 2, "and again when it was gone for a quarter of an hour")
        XCTAssertEqual(try flight(spec(4, .fixedPitch), by: 0.04).said, [], "rough air does this much")
        XCTAssertEqual(try flight(spec(4, .fixedPitch), fpm: 500).said, [], "not level: power is changed there")
        f = try flight(spec(4), by: 0.03)
        XCTAssertEqual(f.told, [.rpmSwings], "a governor holds RPM better than that")
        XCTAssertEqual(f.said.first?.usualRPM ?? .nan, 2_400, accuracy: 5)
        XCTAssertEqual(f.said.first?.rpm ?? .nan, 2_328, accuracy: 5)
        XCTAssertEqual(try flight(spec(4), by: 0.02).said, [], "an old governor")
        XCTAssertEqual(try flight(spec(4), by: 0.03, fpm: 500).said, [], "the lever is moved there")
    }

    /// It began in the climb, and since then RPM is another one. No look is steady, so the drops themselves have to say which. And when the pilot then goes
    /// on with less power, they know already.
    func testDropsEveryFewSecondsAtANewRPM() throws {
        for isFixed in [true, false] {
            var f = try Flight(spec(4, isFixed ? .fixedPitch : .constantSpeed))
            f.fly(15)
            f.rpm = 2_200
            f.dip = isFixed ? 0.1 : 0.03
            let since = f.time
            f.fly(5)
            XCTAssertEqual(f.told, [isFixed ? .rpmDips : .rpmSwings])
            let n = try XCTUnwrap(f.said.first)
            XCTAssertEqual(n.usualRPM, 2_200, accuracy: 5)
            XCTAssertLessThan(n.time - since, 100)
            XCTAssertTrue(f.last.isEngine && f.last.isDrop)
            f.rpm = 2_000
            f.fly(12)
            XCTAssertEqual(f.told.count, 1, "the same at another RPM is nothing new")
            XCTAssertTrue(f.last.isEngine && f.last.isDrop)
        }
        var never = try Flight(spec(4, .fixedPitch))
        never.dip = 0.1
        never.fly(6)
        XCTAssertEqual(never.told, [.rpmDips], "and it was never heard to run steadily")
        var voice = try Flight(spec(4, .fixedPitch)), r = SimRandom(5)
        voice.fly(15)
        voice.fly(60) { f, _ in f.rpm = 1_500 + 1_200 * r.uniform(); f.dip = 0.02 + 0.1 * r.uniform() }
        XCTAssertEqual(voice.said, [], "RPM that goes anywhere")
    }

    /// The governor makes up for a cylinder within a second, and then RPM is too high when it fires again. The pilot reads both ends.
    func testASwingHasTwoEnds() throws {
        var f = try Flight(spec(4))
        f.fly(15)
        f.dip = -0.04
        f.fly(3)
        let n = try XCTUnwrap(f.said.first)
        XCTAssertEqual(n.kind, .rpmSwings)
        XCTAssertEqual(n.rpm, 2_400, accuracy: 5)
        XCTAssertEqual(n.topRPM, 2_496, accuracy: 5)
        XCTAssertEqual(EngineMoment(n, map: f.map, at: 900, date: Date(), air: FlightConditions()).topRPM ?? .nan, 2_496, accuracy: 5)
    }

    /// One odd number between four others does not count.
    func testTheMiddleOfTheLastNumbers() {
        var n = LastNumbers()
        XCTAssertTrue(n.middle.isNaN)
        n.add(3)
        XCTAssertEqual(n.middle, 3)
        for x in [1, 9, 2, 2.5] { n.add(x) }
        XCTAssertEqual(n.middle, 2.5)
        for x in [7, 8, 9] as [Double] { n.add(x) }
        XCTAssertEqual(n.middle, 7, "2, 2.5, 7, 8 and 9 are left")
        n.clear()
        XCTAssertTrue(n.middle.isNaN)
    }

    // MARK: engines

    /// One cylinder of a radial is a small part of its beat. Its tones are not asked, so nothing is claimed about them.
    func testARadialIsWatchedForRhythmAndRPMOnly() throws {
        var f = try Flight(spec(7))
        f.fly(20)
        f.stopped = 1
        f.fly(10)
        XCTAssertEqual(f.said, [])
        XCTAssertFalse(EngineWatch.Limits.of(spec(7)).usesTones)
        XCTAssertTrue(EngineWatch.Limits.of(spec(6)).usesTones)
    }
}
