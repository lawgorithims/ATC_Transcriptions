import XCTest
@testable import ATCTranscribe

/// Listening to the engine in flight, everything around the comparison itself: when a flight begins and ends, what the pilot is told and
/// when, what is kept, and when the microphone is open. How well the comparison works is measured on thousands of simulated flights outside
/// of the app (`docs/ENGINE_IN_FLIGHT.md`); here it only has to find one stopped cylinder and leave one healthy engine alone.
@MainActor
final class EngineFlightTests: XCTestCase {
    private var folder = FileManager.default.temporaryDirectory

    override func setUp() async throws {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("EngineFlightTests-\(UUID().uuidString)", isDirectory: true)
        folder = place
        addTeardownBlock { try? FileManager.default.removeItem(at: place) }
    }

    // MARK: is it a flight?

    /// Seconds from the start at which the gate says that there is a flight. `kt`, `ft`: what is known at a time.
    private func flying(_ seconds: Int, _ g: inout FlightGate, from: Int = 0, _ air: (Int) -> FlightConditions) -> [Int] {
        stride(from: from, through: from + seconds, by: 5).filter { t in _ = g.follow(air(t), now: Double(t)); return g.isFlying }
    }

    func testAnIPadInACarIsNoFlight() {
        var g = FlightGate()
        XCTAssertEqual(flying(3_600, &g) { _ in FlightConditions(groundKt: 65, altitudeFt: 900, heightFt: 4) }, [], "75 mph on the highway")
        XCTAssertEqual(flying(600, &g, from: 3_605) { _ in FlightConditions(groundKt: 65, altitudeFt: 900, heightFt: 150) }, [], "on a bridge, or terrain data that is off")
    }

    func testAFlightBeginsAfterTakeoffAndEndsAfterLanding() {
        var g = FlightGate()
        let t = flying(1_500, &g) { t in
            switch t {
            case ..<60: return FlightConditions(groundKt: 12, altitudeFt: 1_000, heightFt: 0)                       // taxi
            case ..<90: return FlightConditions(groundKt: 65, altitudeFt: 1_000 + 8 * Double(t - 60), heightFt: 8 * Double(t - 60))
            case ..<900: return FlightConditions(groundKt: 105, altitudeFt: 4_500, heightFt: 3_500)
            case ..<1_000: return FlightConditions(groundKt: 24, altitudeFt: 3_000, heightFt: 2_000)                 // slow into a strong wind
            case ..<1_100: return FlightConditions(groundKt: 60, altitudeFt: 1_200, heightFt: 200)
            default: return FlightConditions(groundKt: 9, altitudeFt: 1_000, heightFt: 0)
            }
        }
        XCTAssertEqual(t.first, 85, "200 ft above the ground")
        XCTAssertEqual(t.last, 1_155, "a minute after it became slow")
        XCTAssertEqual(t.count, (1_155 - 85) / 5 + 1, "without a hole: a slow stretch high up is no landing")
    }

    /// The height is taken over the highest ground nearby, so in a narrow valley it reads far too low, or below zero.
    func testAFlightBeginsInAValleyToo() {
        var g = FlightGate()
        let t = flying(300, &g) { t in FlightConditions(groundKt: t < 30 ? 50 : 95, altitudeFt: 6_000, heightFt: -400) }
        XCTAssertEqual(t.first, 90, "a minute at 95 knots")
        var car = FlightGate()
        XCTAssertEqual(flying(3_600, &car) { t in FlightConditions(groundKt: t % 90 < 45 ? 84 : 72, altitudeFt: 900, heightFt: 4) }, [], "fast, but not for a minute")
        var hole = FlightGate()
        _ = hole.follow(FlightConditions(groundKt: 90, heightFt: 0), now: 0)
        XCTAssertFalse(hole.follow(FlightConditions(groundKt: 90, heightFt: 0), now: 1_900), "what was fast before the app slept does not count")
    }

    /// An iPad without terrain data knows no height, and GPS can drop out.
    func testWhatIsNotKnownChangesNothing() {
        var g = FlightGate()
        XCTAssertEqual(flying(20, &g) { _ in FlightConditions(groundKt: 80) }.first, 0, "with no height, the speed decides")
        XCTAssertEqual(flying(1_200, &g, from: 25) { _ in FlightConditions() }.count, 241, "GPS that dropped out is not a landing")
        XCTAssertTrue(g.follow(FlightConditions(groundKt: 80), now: 1_225 + 1_801), "half an hour without a word: another flight")
    }

    /// The airplane landed while another app was in front. Two short looks at this one on the ramp, some minutes apart, are enough to know that.
    func testTwoShortLooksOnTheRampAreALanding() {
        var g = FlightGate()
        XCTAssertEqual(flying(300, &g) { _ in SimCockpit.cruise }.count, 61)
        XCTAssertEqual(flying(20, &g, from: 1_200) { _ in SimCockpit.parked }.last, 1_220, "one is not")
        XCTAssertFalse(g.follow(SimCockpit.parked, now: 1_800))
        XCTAssertFalse(g.isFlying)
        XCTAssertTrue(g.isParked)
    }

    // MARK: was the device moved?

    private func moved(_ looks: [[SIMD3<Double>?]]) -> [Bool] {
        var tilt = DeviceTilt()
        return looks.map { look in look.forEach { tilt.add($0) }; return tilt.isMoved() }
    }

    func testOnlyAMovedDeviceCountsAsMoved() {
        var r = SimRandom(4)
        func still(_ g: SIMD3<Double>) -> [SIMD3<Double>?] { (0..<16).map { _ in g + 0.3 * SIMD3(r.gauss(), r.gauss(), r.gauss()) } }      // it shakes
        let mount = SIMD3(0, -0.8, -0.6), lap = SIMD3(0, -0.1, -0.995), nose = SIMD3(0, -0.70, -0.714)      // the airplane pitches up by 8 degrees
        XCTAssertEqual(moved([still(mount), still(mount), still(nose), still(mount), still(lap), still(lap), still(mount)]),
                       [false, false, false, false, true, false, true])
        XCTAssertEqual(moved([[], [nil, nil, nil, nil, nil], [mount, lap], still(mount)]), [false, false, false, false], "too few readings say nothing")
    }

    // MARK: the whole flight in 256 points

    func testTheTrendCoversTheWholeFlight() {
        var trend = EngineTrend(), look = EngineLook()
        for i in 0..<2_000 {
            look.time = Double(i) * 32
            look.rpm = i % 10 == 0 ? .nan : 2_400
            trend.add(look)
        }
        XCTAssertLessThanOrEqual(trend.count, EngineTrend.capacity)
        XCTAssertGreaterThan(trend.count, EngineTrend.capacity / 2)
        let times = (0..<trend.count).map { trend[$0].time }, gaps = zip(times, times.dropFirst()).map { $1 - $0 }
        XCTAssertEqual(times.first, 7 * 32, "of the eight looks in it, the last one's time")
        XCTAssertEqual(times.last, 1_999 * 32)
        XCTAssertTrue((0..<trend.count).allSatisfy { trend[$0].rpm == 2_400 }, "a look that did not hear the engine hides nobody's RPM")
        XCTAssertEqual(Set(gaps.dropLast()).count, 1, "equally far apart: \(Set(gaps))")
        XCTAssertLessThanOrEqual(gaps.last ?? .infinity, gaps[0])
        XCTAssertGreaterThan(gaps.min() ?? 0, 0)
    }

    /// "1" on the flight's picture has to mean what it means on the bars: as when one cylinder has stopped.
    func testTheTrendKnowsHowLoudItIsBetweenTheBeats() {
        var trend = EngineTrend(), look = EngineLook()
        for (rpm, between, murk) in [(2_400.0, 0.0, 0.05), (2_400, -20, 0.05), (2_400, 0, 0.9), (.nan, 0, 0.05)] {
            look.rpm = rpm; look.between = between; look.murk = murk
            trend.add(look)
        }
        XCTAssertEqual(trend[0].between, 1, accuracy: 1e-9)
        XCTAssertEqual(trend[1].between, 0.1, accuracy: 1e-9)
        XCTAssertTrue(trend[2].between.isNaN, "only noise")
        XCTAssertTrue(trend[3].between.isNaN, "no engine")
    }

    /// In the first hours nothing is left out.
    func testTheTrendOfAShortFlightHasEveryLook() {
        var trend = EngineTrend(), look = EngineLook()
        for i in 0..<EngineTrend.capacity {
            look.time = Double(i)
            trend.add(look)
            XCTAssertEqual(trend.count, i + 1)
            XCTAssertEqual(trend[i].time, look.time)
        }
        look.time = 1_000
        trend.add(look)
        XCTAssertEqual(trend.count, EngineTrend.capacity / 2 + 1)
        XCTAssertEqual(trend[trend.count - 1].time, 1_000)
    }

    /// RPM that dropped for some seconds, hours ago: the picture beside the notice still has to show it.
    func testTheTrendKeepsWhatWasNoticed() {
        for odd in [3, 40, 255, 256, 700, 1_999] {
            var trend = EngineTrend(), look = EngineLook()
            for i in 0..<2_000 {
                look.time = Double(i) * 32
                look.rpm = 2_400
                look.swing = i == odd ? 0.1 : 0
                look.low = 2_160
                look.unevenness = i == odd ? 6 : 0.3
                look.between = i == odd ? 0 : -20
                look.murk = 0.05
                trend.add(look)
            }
            let all = (0..<trend.count).map { trend[$0] }, its = all.filter { $0.rpm < 2_200 }
            XCTAssertEqual(its.count, 1, "look \(odd)")
            XCTAssertEqual(all.map(\.jumps).max(), 6)
            XCTAssertEqual(all.map(\.between).max() ?? 0, 1, accuracy: 1e-9)
            XCTAssertEqual(its.first?.time ?? 0, Double(odd) * 32, accuracy: 8 * 32, "and where it was")
        }
    }

    // MARK: what the pilot is told

    private let airplane = AircraftProfile(callsign: "N360EL", type: "C172", powerplant: PowerplantSpec())
    private var clock = 1_000.0
    private var date: Date { Date(timeIntervalSince1970: 1_800_000_000 + clock) }
    /// There is a flight plan, with the airplane in it. And the only airplane in the hangar that has engine details.
    private var isFiled = true, only: AircraftProfile?

    private func fly(_ m: EngineFlightMonitor, _ air: FlightConditions = SimCockpit.cruise, _ seconds: Double = 5, _ a: AircraftProfile? = nil) {
        for _ in 0..<Int(seconds / 5) {
            clock += 5
            m.follow(isFiled ? a ?? airplane : nil, only: only, air, gravity: nil, now: clock, date: date)
        }
    }

    /// The same, and nothing can listen.
    private func deaf(_ m: EngineFlightMonitor, _ why: EngineFlightReport.Gap.Why?, _ seconds: Double, _ air: FlightConditions = SimCockpit.cruise, _ a: AircraftProfile? = nil) {
        for _ in 0..<Int(seconds / 5) { fly(m, air, 5, a); m.hears(why, now: clock) }
    }

    /// Another flight of the same test, with its own files.
    private func monitor(_ name: String, _ mode: EngineFlightMode = .notices) -> EngineFlightMonitor {
        .forTests(folder.appendingPathComponent(name, isDirectory: true), mode: mode)
    }

    private func moment(_ kind: EngineNotice.Kind = .changed, sure: Bool = true, at: Double = 0) -> EngineMoment {
        EngineMoment(date: date, at: at, kind: kind, isSure: sure, rpm: 2_400, usualRPM: 2_480)
    }

    /// Below pattern height the runway comes first.
    func testANoticeWaitsCloseToTheGround() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices), low = FlightConditions(groundKt: 70, altitudeFt: 1_500, heightFt: 500)
        fly(m)
        fly(m, low)
        let n = moment()
        m.take(n, now: clock)
        fly(m, low)
        XCTAssertNil(m.banner)
        XCTAssertNil(m.signal)
        fly(m)
        XCTAssertEqual(m.banner, .notice(n))
        XCTAssertEqual(m.signal, n)
        m.signaled()
        fly(m, low)
        XCTAssertNil(m.banner, "and it goes again on the approach")
        fly(m)
        XCTAssertEqual(m.banner, .notice(n))
        XCTAssertNil(m.signal, "one sound for one notice")
    }

    /// An approach takes less than two minutes from there. And in a valley the height can read low for an hour, because it is measured from the highest
    /// ground nearby.
    func testANoticeWaitsForTwoMinutesAtMost() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices), low = FlightConditions(groundKt: 90, altitudeFt: 3_000, heightFt: 400)
        fly(m)
        fly(m, low, 600)
        let n = moment()
        m.take(n, now: clock)
        fly(m, low, 115)
        XCTAssertNil(m.banner)
        XCTAssertNil(m.signal)
        fly(m, low)
        XCTAssertEqual(m.banner, .notice(n))
        XCTAssertEqual(m.signal, n)
        XCTAssertFalse(m.isDue(clock), "the microphone makes room for a sound that has waited, too")
    }

    func testTheBannerDoesNotBlinkAtPatternHeight() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices), n = moment()
        fly(m)
        m.take(n, now: clock)
        let shown = [950.0, 800, 720, 690, 720, 850, 890, 910, 720].map { ft -> Bool in
            fly(m, FlightConditions(groundKt: 90, altitudeFt: 1_000 + ft, heightFt: ft))
            return m.banner == .notice(n)
        }
        XCTAssertEqual(shown, [true, true, true, false, false, false, false, true, true])
    }

    func testTheMicrophoneIsClosedForTheSound() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(m)
        XCTAssertTrue(m.isDue(clock))
        m.take(moment(), now: clock)
        XCTAssertFalse(m.isDue(clock))
        XCTAssertFalse(m.isDue(clock + EngineFlightMonitor.signalLasts - 0.1))
        XCTAssertTrue(m.isDue(clock + EngineFlightMonitor.signalLasts))
    }

    func testOKAndMute() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(m)
        m.take(moment(), now: clock)
        fly(m)
        m.closeBanner()
        fly(m, SimCockpit.cruise, 60)
        XCTAssertNil(m.banner)
        XCTAssertNil(m.signal, "who has read it needs no sound")
        let second = moment(.uneven)
        m.take(second, now: clock)
        XCTAssertEqual(m.signal, second)
        fly(m)
        XCTAssertEqual(m.banner, .notice(second), "another notice shows again")
        m.muteThisFlight()
        XCTAssertNil(m.banner)
        m.take(moment(.rpmSlides), now: clock)
        fly(m)
        XCTAssertNil(m.banner)
        XCTAssertNil(m.signal)
        XCTAssertEqual(m.current?.moments.count, 3, "but it is in the list")
        fly(m, SimCockpit.parked, 65)
        XCTAssertFalse(m.isWatching)
        guard case .landed(let r) = m.banner else { return XCTFail("\(String(describing: m.banner))") }
        XCTAssertEqual(r.moments.count, 3)
        m.closeBanner()
        fly(m)
        m.take(moment(), now: clock)
        XCTAssertNotNil(m.signal, "Mute was for that flight")
    }

    /// Who hit Mute by mistake can take it back. What came meanwhile is in the list, and is not told late. What was up before is back.
    func testMuteCanBeTakenBack() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices), first = moment(.rpmSlides)
        fly(m)
        m.take(first, now: clock)
        m.signaled()
        fly(m)
        m.muteThisFlight()
        XCTAssertNil(m.banner)
        m.muteThisFlight(false)
        XCTAssertEqual(m.banner, .notice(first), "nobody has tapped OK on this one")
        XCTAssertNil(m.signal)
        m.muteThisFlight()
        m.take(moment(), now: clock)
        m.muteThisFlight(false)
        fly(m)
        XCTAssertEqual(m.banner, .notice(first), "nor on it")
        XCTAssertNil(m.signal)
        m.closeBanner()
        m.muteThisFlight()
        m.take(moment(), now: clock)
        m.muteThisFlight(false)
        fly(m)
        XCTAssertNil(m.banner, "that one came while it was muted")
        let next = moment(.uneven)
        m.take(next, now: clock)
        fly(m)
        XCTAssertEqual(m.banner, .notice(next))
        XCTAssertEqual(m.signal, next)
    }

    func testMuteStaysWhenTheSameFlightGoesOn() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(m)
        m.muteThisFlight()
        var corrected = airplane
        corrected.powerplant?.propBlades = 3
        fly(m, SimCockpit.cruise, 5, corrected)
        XCTAssertTrue(m.isMuted, "somebody corrected the engine details")
        clock += 2_400
        fly(m, SimCockpit.cruise, 5, corrected)
        XCTAssertTrue(m.isMuted, "the pilot was away from the app for 40 minutes, and is still high above the ground")
        fly(m, SimCockpit.parked, 65, corrected)
        fly(m, SimCockpit.cruise, 5, corrected)
        XCTAssertFalse(m.isMuted, "after a landing it is another flight")
    }

    /// A flight with one airplane, and 40 minutes later one with another. Nobody saw the landing: the app was not in front, or only in a building, where
    /// the pilot filed the next airplane. What was muted, closed or noticed was about the first engine.
    func testAnotherAirplaneIsAnotherFlight() {
        enum What: String, CaseIterable { case muted, open, closed }
        var next = airplane
        next.id = UUID()
        for what in What.allCases {
            for (isOpenedOnTheGround, hasHeight) in [(true, true), (true, false), (false, true), (false, false)] {
                let m = monitor("\(what) \(isOpenedOnTheGround) \(hasHeight)"), n = moment(.uneven)
                fly(m, SimCockpit.cruise, 300)
                if what == .closed { deaf(m, .lowPower, 150); m.closeBanner() } else { m.take(moment(), now: clock) }
                if what == .muted { m.muteThisFlight() }
                fly(m)
                clock += 1_200
                if isOpenedOnTheGround { fly(m, FlightConditions(), 180, next) }
                clock += 1_100
                if !hasHeight { fly(m, FlightConditions(groundKt: 110), 10, next) }
                fly(m, SimCockpit.cruise, 5, next)
                XCTAssertEqual(m.current?.aircraftID, next.id)
                XCTAssertFalse(m.isMuted, "\(what) \(isOpenedOnTheGround)")
                XCTAssertNil(m.banner, "\(what) \(isOpenedOnTheGround): that was the other engine")
                deaf(m, .lowPower, 150, SimCockpit.cruise, next)
                XCTAssertEqual(m.banner, .silent(.deaf(.lowPower)), "\(what) \(isOpenedOnTheGround)")
                m.take(n, now: clock)
                XCTAssertNotNil(m.signal)
                fly(m, SimCockpit.cruise, 5, next)
                XCTAssertEqual(m.banner, .notice(n), "\(what) \(isOpenedOnTheGround)")
            }
        }
    }

    /// Whoever files another airplane in the air had the wrong one in the plan. The engine is the same, and so is the flight. But a Mute that stays on by
    /// mistake costs every warning, and so it ends.
    func testAnAirplaneCorrectedInTheAirIsTheSameFlight() {
        var right = airplane
        right.id = UUID()
        for isMuted in [true, false] {
            let m = monitor("\(isMuted)"), n = moment()
            fly(m, SimCockpit.cruise, 300)
            m.take(n, now: clock)
            if isMuted { m.muteThisFlight() }
            fly(m, SimCockpit.cruise, 30, right)
            XCTAssertEqual(m.current?.aircraftID, right.id)
            XCTAssertFalse(m.isMuted, "for this one nobody has asked for that")
            XCTAssertEqual(m.banner, isMuted ? nil : .notice(n))
        }
    }

    /// The same for a warning that nobody has read: after other engine details, and after 40 minutes in another app. GPS needs some seconds then.
    func testANoticeStaysWhenTheSameFlightGoesOn() throws {
        for isSpeedKnown in [true, false] {
            let m = monitor("\(isSpeedKnown)"), n = moment()
            fly(m)
            m.take(n, now: clock)
            m.signaled()
            let first = try XCTUnwrap(m.current?.id)
            var corrected = airplane
            corrected.powerplant?.propBlades = 3
            fly(m, SimCockpit.cruise, 5, corrected)
            XCTAssertNotEqual(m.current?.id, first)
            XCTAssertEqual(m.banner, .notice(n), "somebody corrected the engine details")
            XCTAssertEqual(m.report(with: n)?.id, first, "and its page still finds the numbers")
            clock += 2_400
            if !isSpeedKnown {
                fly(m, FlightConditions(), 5, corrected)
                XCTAssertEqual(m.banner, .notice(n), "it does not go away until a speed is known")
            }
            fly(m, SimCockpit.cruise, 5, corrected)
            XCTAssertTrue(m.isWatching)
            XCTAssertEqual(m.banner, .notice(n))
            XCTAssertNil(m.signal, "one sound for one notice")
            m.closeBanner()
            clock += 2_400
            fly(m, SimCockpit.cruise, 5, corrected)
            XCTAssertNil(m.banner, "once read, it is read")
        }
    }

    /// Five hours later nobody knows what was in between. A Mute that stays on would cost every warning of another flight.
    func testAfterHoursItIsAnotherFlight() {
        for isSpeedKnown in [true, false] {
            for isMuted in [true, false] {
                let m = monitor("\(isSpeedKnown) \(isMuted)")
                fly(m)
                m.take(moment(), now: clock)
                if isMuted { m.muteThisFlight() }
                clock += 5 * 3_600
                if !isSpeedKnown { fly(m, FlightConditions()) }
                fly(m)
                XCTAssertFalse(m.isMuted)
                XCTAssertNil(m.banner, "the list after landing has it")
                let next = moment(.uneven)
                m.take(next, now: clock)
                fly(m)
                XCTAssertEqual(m.banner, .notice(next))
                fly(m, SimCockpit.parked, 65)
                guard case .landed = m.banner else { XCTFail("\(String(describing: m.banner))"); continue }
                XCTAssertEqual(m.reports.filter(\.isUnread).count, 2)
            }
        }
    }

    /// iOS ends an app that is not in front. The warning that nobody has read is there again when the pilot comes back.
    func testANoticeSurvivesTheEndOfTheApp() {
        enum Way: String, CaseIterable { case unread, read, muted, landed, late, otherAirplane }
        for way in Way.allCases {
            let m = monitor(way.rawValue), n = moment()
            fly(m, SimCockpit.cruise, 300)
            m.take(n, now: clock)
            fly(m)
            if way == .read { m.closeBanner() }
            if way == .muted { m.muteThisFlight() }
            if way == .landed { fly(m, SimCockpit.parked, 65) }
            clock += way == .late ? 4_000 : 600
            let next = monitor(way.rawValue)
            fly(next, FlightConditions())
            XCTAssertNil(next.banner, "\(way): nobody knows yet whether it flies")
            var other = airplane
            other.id = UUID()
            fly(next, SimCockpit.cruise, 5, way == .otherAirplane ? other : nil)
            XCTAssertTrue(next.isWatching)
            XCTAssertEqual(next.banner, way == .unread ? .notice(n) : nil, "\(way)")
            XCTAssertNil(next.signal, "\(way)")
            guard way == .unread else { continue }
            XCTAssertEqual(next.report(with: n)?.moments.map(\.id), [n.id], "its page finds the numbers")
            next.closeBanner()
            let last = monitor(way.rawValue)
            clock += 60
            fly(last)
            XCTAssertNil(last.banner, "once read, it is read")
        }
    }

    /// iOS has ended the app in flight, and the pilot reads the list: for some seconds on the ramp, in a hangar without GPS, or in the air before the
    /// receiver has a speed. It does not come back as news in the next flight.
    func testWhatWasReadStaysRead() throws {
        for (place, air, seconds) in [("ramp", SimCockpit.parked, 15.0), ("hangar", FlightConditions(), 90), ("air", FlightConditions(), 90)] {
            for isInTheLaterPart in [false, true] {
                let name = "\(place) \(isInTheLaterPart)", n = moment()
                var m = monitor(name)
                fly(m, SimCockpit.cruise, 300)
                m.take(n, now: clock)
                if isInTheLaterPart {           // the newest report says that a notice of the one before is still open
                    clock += 2_100
                    fly(m, SimCockpit.cruise, 300)
                }
                m.keep()
                m = restarted(name, after: 300)
                fly(m, air, seconds)
                guard case .landed(let r) = m.banner else { XCTFail("\(name): \(String(describing: m.banner))"); continue }
                XCTAssertEqual(r.moments.map(\.id), [n.id])
                m.closeBanner()
                XCTAssertTrue(m.reports.allSatisfy { $0.openNotice == nil }, name)
                fly(m, air, 30)
                XCTAssertNil(m.banner, name)
                if place != "air" { clock += 1_200 }
                fly(m, SimCockpit.cruise, 60)
                XCTAssertNil(m.banner, "\(name): read is read")
                m = restarted(name)
                fly(m, SimCockpit.cruise, 60)
                XCTAssertNil(m.banner, name)
            }
        }
        // A version before this one left the notice open in a flight that was read.
        let m = monitor("old"), n = moment(), store = EngineFlightStore(directory: folder.appendingPathComponent("old", isDirectory: true))
        fly(m, SimCockpit.cruise, 300)
        m.take(n, now: clock)
        fly(m)
        m.keep()
        var old = try XCTUnwrap(store.load().first)
        XCTAssertEqual(old.openNotice, n.id)
        old.isUnread = false
        store.save(old)
        let next = restarted("old", after: 900)
        fly(next, SimCockpit.cruise, 60)
        XCTAssertNil(next.banner)
    }

    /// Something was noticed before 35 minutes in another app. Later in the same flight the pilot opens the page of an old flight.
    func testAPageOfAnOldFlightHidesNothing() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices), n = moment(.changed, sure: false)
        fly(m, SimCockpit.cruise, 300)
        fly(m, SimCockpit.parked, 65)
        let old = try XCTUnwrap(m.reports.first)
        clock += 80_000
        fly(m, SimCockpit.cruise, 300)
        m.take(n, now: clock)
        fly(m)
        clock += 2_100
        fly(m, SimCockpit.cruise, 300)
        m.read(old)
        XCTAssertNil(m.banner, "in the air it waits")
        fly(m, SimCockpit.parked, 65)
        guard case .landed(let r) = m.banner else { return XCTFail("\(String(describing: m.banner))") }
        XCTAssertEqual(r.moments.map(\.id), [n.id])
    }

    /// The app as iOS starts it again, after so many seconds.
    private func restarted(_ name: String, after seconds: Double = 60) -> EngineFlightMonitor {
        clock += seconds
        return monitor(name)
    }

    /// An iPad in flight is used for other things, and iOS can end the app each time.
    func testANoticeSurvivesEveryEndOfTheApp() {
        enum Way { case ended, away, hot }
        for (way, seconds) in [(Way.ended, 30.0), (.ended, 60), (.ended, 110), (.ended, 130), (.ended, 600), (.away, 30), (.away, 60), (.away, 200), (.away, 600), (.hot, 5)] {
            let name = "\(way) \(seconds)", n = moment()
            var m = monitor(name)
            fly(m, SimCockpit.cruise, 300)
            m.take(n, now: clock)
            fly(m)
            switch way {
            case .ended:
                m.keep()
                m = restarted(name)
            case .away: clock += 2_100
            case .hot: for _ in 0..<780 { fly(m); m.hears(.hot, now: clock) }
            }
            fly(m, SimCockpit.cruise, seconds)
            XCTAssertEqual(m.banner, .notice(n), name)
            m.keep()
            m = restarted(name)
            fly(m)
            XCTAssertEqual(m.banner, .notice(n), "\(name): and it is back again")
            XCTAssertNotNil(m.report(with: n), name)
            XCTAssertNil(m.signal, name)
            m.closeBanner()
            m = restarted(name)
            fly(m)
            XCTAssertNil(m.banner, "\(name): once read, it is read")
        }
    }

    /// It came while the app said nothing in flight. Then the pilot wants to be warned, and iOS ends the app.
    func testAnotherModeIsWrittenDown() {
        var m = monitor("mode", .list)
        let n = moment()
        fly(m, SimCockpit.cruise, 300)
        m.take(n, now: clock)
        fly(m)
        XCTAssertNil(m.banner)
        m.mode = .notices
        XCTAssertEqual(m.banner, .notice(n))
        m = restarted("mode")
        fly(m)
        XCTAssertEqual(m.banner, .notice(n))
        m.mode = .list
        m = restarted("mode")
        fly(m)
        XCTAssertNil(m.banner, "the pilot did not want it any more")
    }

    /// iOS has ended the app in flight, and the receiver needs some seconds. Whoever tries the switch or Mute meanwhile loses no warning.
    func testTheFirstTapsLoseNothing() {
        let noHeight = FlightConditions(groundKt: 110)
        for isMute in [true, false] {
            for isBack in [true, false] {
                let name = "\(isMute) \(isBack)", n = moment()
                var m = monitor(name)
                fly(m, SimCockpit.cruise, 300)
                m.take(n, now: clock)
                m = restarted(name)
                fly(m, isMute ? noHeight : FlightConditions(), 10)
                if isMute { m.muteThisFlight() } else { m.mode = .list }
                fly(m, isMute ? noHeight : FlightConditions())
                if isBack { if isMute { m.muteThisFlight(false) } else { m.mode = .notices } }
                fly(m)
                XCTAssertEqual(m.banner, isBack ? .notice(n) : nil, name)
                XCTAssertEqual(m.isMuted, isMute && !isBack)
                m = restarted(name)
                m.mode = .notices
                fly(m)
                XCTAssertEqual(m.banner, isBack ? .notice(n) : nil, "\(name): and the file says the same")
            }
        }
        // Mute in the first seconds means the flight that has just begun, also when it turns out to be another one.
        let m = monitor("first seconds")
        fly(m, SimCockpit.cruise, 300)
        m.take(moment(), now: clock)
        fly(m)
        clock += 2_400
        fly(m, FlightConditions(groundKt: 60))
        m.muteThisFlight()
        fly(m, FlightConditions(groundKt: 75, altitudeFt: 1_400, heightFt: 400))
        XCTAssertTrue(m.isMuted)
        m.muteThisFlight(false)
        fly(m, SimCockpit.cruise, 130)
        XCTAssertNil(m.banner, "the notice was about the flight before")
    }

    /// Mute and "Warn me again" count after the end of the app too.
    func testAMutedNoticeStaysAway() {
        let n = moment()
        var m = monitor("muted")
        fly(m, SimCockpit.cruise, 300)
        m.take(n, now: clock)
        m.muteThisFlight()
        m.muteThisFlight(false)
        m = restarted("muted")
        fly(m)
        XCTAssertEqual(m.banner, .notice(n), "the pilot has taken Mute back")
        m.muteThisFlight()
        m = restarted("muted")
        fly(m)
        XCTAssertNil(m.banner)
    }

    /// The first thing that a receiver says after the start can be a speed without a height, or a speed of zero.
    func testTheFirstSpeedDecidesNothing() {
        let slow = FlightConditions(groundKt: 75), takeoff = FlightConditions(groundKt: 75, altitudeFt: 1_400, heightFt: 400)
        for isEnded in [true, false] {
            for (first, then, isBack) in [(slow, SimCockpit.cruise, true), (SimCockpit.parked, SimCockpit.cruise, true), (slow, takeoff, false)] {
                let name = "\(isEnded) \(first) \(then)", n = moment()
                var m = monitor(name)
                fly(m, SimCockpit.cruise, 300)
                m.take(n, now: clock)
                fly(m)
                m.keep()
                clock += 2_400
                if isEnded { m = monitor(name) }
                fly(m, first, 10)
                if first == slow {
                    XCTAssertEqual(m.banner, isEnded ? nil : .notice(n), "\(name): nobody knows yet")
                } else if case .notice = m.banner { XCTFail("\(name): it seems to stand on the ground") }
                fly(m, then)
                XCTAssertEqual(m.banner, isBack ? .notice(n) : nil, name)
            }
        }
        // Where the height stays unknown, the speed tells after a minute.
        for (kt, isBack) in [(75.0, false), (110, true)] {
            var m = monitor("\(kt)")
            let n = moment()
            fly(m, SimCockpit.cruise, 300)
            m.take(n, now: clock)
            m = restarted("\(kt)")
            fly(m, FlightConditions(groundKt: kt), 180)
            XCTAssertEqual(m.banner, isBack ? .notice(n) : nil, "\(kt) knots")
        }
    }

    /// The pilot has cleared the flight plan, and iOS has ended the app: the airplane is in the report.
    func testAClearedPlanAndTheEndOfTheApp() {
        var m = monitor("cleared")
        let n = moment()
        fly(m, SimCockpit.cruise, 300)
        isFiled = false
        m.take(n, now: clock)
        m = restarted("cleared")
        fly(m)
        XCTAssertEqual(m.current?.aircraftID, airplane.id)
        XCTAssertEqual(m.banner, .notice(n))
        only = without(.twin)
        only?.powerplant?.engineCount = 1
        fly(m)
        XCTAssertEqual(m.current?.aircraftID, airplane.id, "the hangar does not change what flies")
        only = nil
        fly(m, SimCockpit.parked, 65)
        m = restarted("cleared", after: 1_200)
        fly(m, SimCockpit.cruise, 60)
        XCTAssertFalse(m.isWatching, "it has landed, and nobody knows what flies now")
        m = monitor("sold")
        isFiled = true
        fly(m, SimCockpit.cruise, 300)
        m.keep()
        isFiled = false
        only = without(.twin)
        only?.powerplant?.engineCount = 1
        m = restarted("sold")
        fly(m)
        XCTAssertEqual(m.current?.aircraftID, only?.id, "the hangar has only another one now")
    }

    /// For some seconds after the start nobody knows whether the airplane flies, and the list of an old flight must not cover the screen of a pilot in the air.
    func testTheListOfAnOldFlightWaitsForTheGround() {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        m.take(moment(), now: clock)
        fly(m, SimCockpit.parked, 65)
        let air = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(air, FlightConditions(), 55)
        XCTAssertNil(air.banner)
        fly(air)
        XCTAssertNil(air.banner, "it flies")
        let hangar = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(hangar, FlightConditions(), 65)
        guard case .landed = hangar.banner else { return XCTFail("no GPS in the hangar: \(String(describing: hangar.banner))") }
        var twin = airplane
        twin.id = UUID()
        twin.powerplant?.engineCount = 2
        fly(hangar, SimCockpit.cruise, 5, twin)
        XCTAssertFalse(hangar.isWatching)
        XCTAssertNil(hangar.banner, "nobody listens to this one, but it is in the air all the same")
    }

    /// Who takes off again at once, or whose iPad was restarted, still gets to know it.
    func testWhatWasNotReadComesBack() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(m)
        m.take(moment(), now: clock)
        fly(m, SimCockpit.parked, 65)
        guard case .landed(let r) = m.banner else { return XCTFail("\(String(describing: m.banner))") }
        fly(m, FlightConditions(groundKt: 70, altitudeFt: 1_300, heightFt: 300))
        XCTAssertNil(m.banner, "not in the takeoff")
        fly(m)
        XCTAssertNil(m.banner, "nor in the air, where it would read as news about this flight")
        for _ in 0..<26 { fly(m); m.hears(.busy, now: clock) }
        XCTAssertEqual(m.banner, .silent(.deaf(.busy)), "and it hides nothing that the pilot has to know now")
        let next = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(next, SimCockpit.parked)
        XCTAssertEqual(next.banner, .landed(r), "the app was ended in between")
        next.closeBanner()
        XCTAssertNil(next.banner)
        let last = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(last, SimCockpit.parked)
        XCTAssertNil(last.banner, "once read, it is read")
        XCTAssertEqual(last.reports.count, 1)
    }

    /// Two flights, and nobody looked at the list of either.
    func testEachUnreadFlightHasItsTurn() {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        for _ in 0..<2 {
            fly(m)
            m.take(moment(), now: clock)
            fly(m, SimCockpit.parked, 65)
        }
        guard case .landed(let second) = m.banner else { return XCTFail("\(String(describing: m.banner))") }
        m.read(second)
        guard case .landed(let first) = m.banner else { return XCTFail("\(String(describing: m.banner))") }
        XCTAssertNotEqual(first.id, second.id)
        m.delete(first)
        XCTAssertNil(m.banner)
    }

    // MARK: silence

    /// A pilot who counts on it must not take its silence for good news.
    func testItSaysWhenNothingListens() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(m)
        listen(m, looks: 3)
        func deaf(_ why: EngineFlightReport.Gap.Why, _ seconds: Int) { for _ in 0..<seconds / 5 { fly(m); m.hears(why, now: clock) } }
        deaf(.busy, 110)
        XCTAssertNil(m.banner, "a look or two can be left out")
        deaf(.busy, 20)
        XCTAssertEqual(m.banner, .silent(.deaf(.busy)))
        XCTAssertNil(m.signal, "no sound for that")
        m.closeBanner()
        deaf(.busy, 900)
        XCTAssertNil(m.banner, "said once")
        let now = try XCTUnwrap(m.current)
        XCTAssertEqual(now.gaps, [])
        XCTAssertEqual(m.shown(now).gaps.map(\.why), [.busy], "a page that is open says it before the silence is over")
        deaf(.hot, 25)
        XCTAssertNil(m.banner, "it can be over at once")
        deaf(.hot, 10)
        XCTAssertEqual(m.banner, .silent(.deaf(.hot)), "another reason")
        listen(m, looks: 1)
        XCTAssertNil(m.banner, "it listens again")
        let gap = try XCTUnwrap(m.current?.gaps.first)
        XCTAssertEqual(m.current?.gaps.count, 1)
        XCTAssertEqual(gap.why, .busy, "it was that for most of the time")
        XCTAssertEqual(gap.seconds, 1_070, accuracy: 15)
    }

    /// Which reason the banner names, and which one the report.
    func testTheReasonOfASilence() {
        typealias Why = EngineFlightReport.Gap.Why
        let stories: [([(Why?, Double)], now: Why?, most: Why?)] = [
            ([(.hidden, 1_200), (.microphone, 5), (nil, 20)], nil, .hidden),            // the first start of the microphone fails, and the next one works
            ([(.busy, 1_200), (.microphone, 5), (nil, 20)], nil, .busy),
            ([(.hot, 1_740), (.hidden, 60)], .hidden, .hot),
            ([(.hidden, 1_500), (.hot, 20)], nil, .hidden), ([(.hidden, 1_500), (.hot, 40)], .hot, .hidden),
            ([(nil, 110)], nil, nil), ([(nil, 130)], .microphone, .microphone),         // nothing stands in the way, and no look is ever complete
            ([(nil, 130), (.hot, 40)], .hot, .microphone),
            ([(Why?, Double)](repeating: (.microphone, 5), count: 8).flatMap { [$0, (nil, 10)] }, .microphone, .microphone),
        ]
        for (story, now, most) in stories {
            var s = EngineSilence(), t = 100.0
            s.end(at: t)
            for (why, seconds) in story {
                s.follow(why, at: t)
                t += seconds
                s.follow(why, at: t)
            }
            XCTAssertEqual(s.why, now, "\(story)")
            XCTAssertEqual(s.most, most, "\(story)")
            s.end(at: t)
            XCTAssertNil(s.most)
        }
    }

    /// Back from another app, the microphone gets as much time as after a look. What else stands in the way has done so all along.
    func testTheTimeInAnotherApp() {
        for (why, isSaidSoon) in [(EngineFlightReport.Gap.Why.hot, true), (.lowPower, true), (.busy, true), (.microphone, false)] {
            let m = monitor("\(why)"), said = EngineFlightMonitor.Banner.silent(.deaf(why))
            func wait(_ seconds: Int) { for _ in 0..<seconds / 5 { fly(m); m.hears(why, now: clock) } }
            fly(m)
            listen(m, looks: 3, to: Self.hum)
            m.hears(.hidden, now: clock)
            clock += 1_200
            wait(25)
            XCTAssertNil(m.banner, "\(why): it can be over at once")
            wait(15)
            XCTAssertEqual(m.banner, isSaidSoon ? said : nil, "\(why)")
            wait(70)
            XCTAssertEqual(m.banner, isSaidSoon ? said : nil, "\(why)")
            wait(30)
            XCTAssertEqual(m.banner, said)
        }
    }

    /// OK means: I know. It does not mean: never tell me again.
    func testTheNextSilenceIsNews() {
        for (looks, isTold) in [(15, false), (80, true)] {
            let m = monitor("\(looks)")
            func hot(_ seconds: Int) { for _ in 0..<seconds / 5 { fly(m); m.hears(.hot, now: clock) } }
            fly(m)
            listen(m, looks: 3, to: Self.hum)
            hot(150)
            XCTAssertEqual(m.banner, .silent(.deaf(.hot)))
            m.closeBanner()
            hot(2_400)
            XCTAssertNil(m.banner, "and it does not count as listening")
            let begin = clock
            listen(m, looks: looks, to: Self.hum)
            XCTAssertEqual(clock - begin > EngineFlightMonitor.newsAgain, isTold, "\(clock - begin) seconds")
            hot(150)
            XCTAssertEqual(m.banner, isTold ? .silent(.deaf(.hot)) : nil, "\(looks) looks")
        }
    }

    /// The approach comes first. But in a valley the height reads low for an hour.
    func testSilenceIsSaidLowTooAfterAWhile() {
        let low = FlightConditions(groundKt: 90, altitudeFt: 3_000, heightFt: 400), m = EngineFlightMonitor.forTests(folder, mode: .notices)
        func busy(_ seconds: Int, _ air: FlightConditions) { for _ in 0..<seconds / 5 { fly(m, air); m.hears(.busy, now: clock) } }
        fly(m)
        busy(200, SimCockpit.cruise)
        XCTAssertEqual(m.banner, .silent(.deaf(.busy)))
        busy(115, low)
        XCTAssertNil(m.banner, "this can be the approach")
        busy(10, low)
        XCTAssertEqual(m.banner, .silent(.deaf(.busy)))
        m.muteThisFlight()
        busy(60, SimCockpit.cruise)
        XCTAssertNil(m.banner, "muted")
        // In the pattern it stays below the height where the quiet ends.
        let pattern = monitor("pattern")
        for ft in stride(from: 300.0, through: 800, by: 50) { fly(pattern, FlightConditions(groundKt: 80, altitudeFt: 1_000 + ft, heightFt: ft)) }
        for _ in 0..<30 { fly(pattern, FlightConditions(groundKt: 90, altitudeFt: 1_800, heightFt: 800)); pattern.hears(.busy, now: clock) }
        XCTAssertEqual(pattern.banner, .silent(.deaf(.busy)))
    }

    /// An open door, or the device in a bag: it listens, and hears no engine. "Nothing noticed" would read like praise.
    func testItSaysWhenTheEngineIsNotHeard() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices), list = monitor("list", .list)
        fly(m)
        listen(m, looks: EngineFlightMonitor.mostUnheard - 1)
        XCTAssertNil(m.banner)
        listen(m, looks: 1)
        XCTAssertEqual(m.banner, .silent(.unheard))
        XCTAssertNil(m.signal, "no sound for that")
        listen(m, looks: 5, to: Self.hum)
        XCTAssertEqual(m.banner, .silent(.unheard), "one look of some can be a voice")
        listen(m, looks: 1, to: Self.hum)
        XCTAssertNil(m.banner, "there it is")
        listen(m, looks: 10)
        XCTAssertEqual(m.banner, .silent(.unheard))
        m.closeBanner()
        listen(m, looks: 90)
        XCTAssertNil(m.banner, "said once, and nothing has changed since then")
        fly(m, SimCockpit.parked, 65)
        let r = try XCTUnwrap(m.reports.first)
        XCTAssertTrue(EngineFlightWords.row(r).hasSuffix("The engine was hardly heard."), EngineFlightWords.row(r))
        XCTAssertEqual(EngineFlightWords.count([r], isOneUnderWay: false), "1 flight, engine hardly heard in 1")
        fly(list)
        listen(list, looks: 30)
        XCTAssertNil(list.banner, "who wants nothing in flight finds it in the list")
    }

    /// It flies, and nothing listens, because the app does not know with which airplane, or cannot listen to this one.
    func testItSaysWhenItCannotListenToTheAirplane() {
        for (listed, why) in [(nil, .noAirplane), (without(.undescribed), .undescribed), (without(.helicopter), .helicopter), (without(.twin), .twin)]
            as [(AircraftProfile?, EngineFlightMonitor.Silence)] {
            let m = monitor("\(why)"), quiet = monitor("quiet \(why)", .list)
            func go(_ m: EngineFlightMonitor, _ seconds: Int, _ air: FlightConditions = SimCockpit.cruise) {
                for _ in 0..<seconds / 5 { clock += 5; m.follow(listed, air, gravity: nil, now: clock, date: date); m.hears(nil, now: clock) }
            }
            go(m, 300, SimCockpit.parked)
            go(m, 120)
            XCTAssertNil(m.banner)
            go(m, 10)
            XCTAssertEqual(m.banner, .silent(why))
            XCTAssertFalse(m.isWatching)
            m.closeBanner()
            go(m, 2 * 3_600)
            XCTAssertNil(m.banner, "said once in a flight")
            go(m, 65, SimCockpit.parked)
            go(m, 130)
            XCTAssertEqual(m.banner, listed == nil ? .silent(why) : nil, "and in the next one, when the pilot can do something about it in flight")
            fly(m)
            XCTAssertTrue(m.isWatching, "now the right one is filed")
            XCTAssertNil(m.banner)
            go(quiet, 300)
            XCTAssertNil(quiet.banner)
        }
    }

    /// An airplane that nobody can listen to, for this reason.
    private func without(_ why: EngineFlightMonitor.Silence) -> AircraftProfile {
        var a = airplane
        a.id = UUID()
        if why == .twin { a.powerplant?.engineCount = 2 }
        if why == .helicopter { a.isRotorcraft = true }
        if why == .undescribed { a.powerplant = nil }
        return a
    }

    /// The pilot clears the flight plan of an airplane that nobody can listen to. The hangar has another one, and that one does not fly. Nor is there
    /// anything new to say.
    func testAClearedPlanBringsNoOtherAirplane() {
        for why in [EngineFlightMonitor.Silence.undescribed, .helicopter, .twin] {
            let m = monitor("\(why)"), filed = without(why)
            isFiled = true
            only = airplane
            fly(m, SimCockpit.cruise, 130, filed)
            XCTAssertEqual(m.banner, .silent(why))
            m.closeBanner()
            isFiled = false
            fly(m, SimCockpit.cruise, 600)
            XCTAssertFalse(m.isWatching, "\(why)")
            XCTAssertNil(m.banner, "\(why)")
            XCTAssertEqual(m.flying?.id, filed.id)
            clock += 2_400
            fly(m, SimCockpit.cruise, 300)
            XCTAssertFalse(m.isWatching, "\(why): after 40 minutes in another app, high up, it is still that flight")
            XCTAssertNil(m.banner, "\(why)")
            fly(m, SimCockpit.parked, 65)
            XCTAssertNil(m.flying)
            fly(m)
            XCTAssertEqual(m.current?.aircraftID, airplane.id, "\(why): in the next flight nobody has said that it is another one")
            only = nil
            fly(m, SimCockpit.cruise, 60)
            XCTAssertTrue(m.isWatching, "nor does the hangar change that in the air")
        }
    }

    /// The same, and then iOS ends the app. No report tells what flies, and the height can be missing for some seconds after the start.
    func testAClearedPlanBringsNoOtherAirplaneAfterTheEndOfTheApp() throws {
        let noHeight = FlightConditions(groundKt: 110)
        for (why, late) in [(EngineFlightMonitor.Silence.undescribed, 0.0), (.undescribed, 10), (.undescribed, 70), (.helicopter, 10), (.twin, 0)] {
            let settings = try XCTUnwrap(SettingsInMemory(suiteName: nil)), what = "\(why), the height after \(late) s", filed = without(why)
            let place = folder.appendingPathComponent("ended \(why) \(late)", isDirectory: true)
            func start(after seconds: Double) -> EngineFlightMonitor {
                clock += seconds
                let m = EngineFlightMonitor.forTests(place, mode: .notices, settings: settings)
                fly(m, noHeight, late)
                return m
            }
            func clearedInFlight() -> EngineFlightMonitor {
                clock += 7_200
                let m = EngineFlightMonitor.forTests(place, mode: .notices, settings: settings)
                isFiled = true
                only = airplane
                fly(m, SimCockpit.parked, 65)
                fly(m, SimCockpit.cruise, 130, filed)
                XCTAssertEqual(m.banner, .silent(why))
                isFiled = false
                fly(m, SimCockpit.cruise, 700)
                return m
            }
            _ = clearedInFlight()
            var m = start(after: 60)
            fly(m, SimCockpit.cruise, 130)
            XCTAssertFalse(m.isWatching, what)
            XCTAssertEqual(m.flying?.id, filed.id, what)
            XCTAssertEqual(m.banner, .silent(why), "and why")
            m = start(after: 60)
            fly(m, SimCockpit.cruise, 60)
            XCTAssertFalse(m.isWatching, "\(what): iOS can end the app more than once")
            fly(m, SimCockpit.parked, 65)
            m = start(after: 60)
            fly(m, SimCockpit.cruise, 60)
            XCTAssertEqual(m.current?.aircraftID, airplane.id, "\(what): it has landed, and nobody has said that another one flies now")
            _ = clearedInFlight()
            m = start(after: 3_700)
            fly(m, SimCockpit.cruise, 60)
            XCTAssertEqual(m.current?.aircraftID, airplane.id, "\(what): too long ago")
            _ = clearedInFlight()
            clock += 1_200
            m = .forTests(place, mode: .notices, settings: settings)
            fly(m, FlightConditions(groundKt: 75, altitudeFt: 1_300, heightFt: 300), 60)
            XCTAssertEqual(m.current?.aircraftID, airplane.id, "\(what): that is a takeoff, and it must have landed before")
            clearedInFlight().stop()
            m = start(after: 60)
            fly(m, SimCockpit.cruise, 60)
            XCTAssertEqual(m.current?.aircraftID, airplane.id, "\(what): switched off and on, it begins anew")
            m = clearedInFlight()
            isFiled = true
            fly(m, SimCockpit.cruise, 300)
            isFiled = false
            m = start(after: 60)
            fly(m, SimCockpit.cruise, 60)
            XCTAssertEqual(m.current?.aircraftID, airplane.id, "\(what): the pilot has filed it in the air")
            _ = clearedInFlight()
            isFiled = true
            m = start(after: 60)
            fly(m, SimCockpit.cruise, 300)
            isFiled = false
            m = start(after: 60)
            fly(m, SimCockpit.cruise, 60)
            XCTAssertEqual(m.current?.aircraftID, airplane.id, "\(what): the pilot has filed it after the start")
        }
    }

    /// Forty minutes after a flight whose landing nobody saw, another takeoff, and no airplane is filed for it. In the first seconds the height is missing,
    /// and nobody knows whether that flight goes on. Until that is known nothing listens, and then nobody knows what flies.
    func testATakeoffWithoutAPlanHasNoAirplane() {
        let m = monitor("takeoff")
        fly(m, SimCockpit.cruise, 300)
        clock += 2_400
        isFiled = false
        fly(m, FlightConditions(groundKt: 75), 10)
        XCTAssertFalse(m.isWatching, "nobody knows yet")
        fly(m, FlightConditions(groundKt: 75, altitudeFt: 1_400, heightFt: 400), 60)
        XCTAssertFalse(m.isWatching)
        XCTAssertNil(m.flying, "another flight")
    }

    /// No plan, and the only airplane in the hangar is another one now: then that one was never more than a guess.
    func testWithoutAPlanTheHangarTells() {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        var corrected = airplane, next = airplane
        corrected.powerplant?.propBlades = 3
        next.id = UUID()
        isFiled = false
        for a in [airplane, corrected, next] {
            only = a
            fly(m)
            XCTAssertEqual(m.current?.aircraftID, a.id)
            XCTAssertEqual(m.current?.engine, a.powerplant)
        }
    }

    /// A flight that nobody listens to was last seen to fly 90 minutes ago: for 50 minutes there was no speed, and then another app was in front. That is
    /// too long for the same flight, and what the pilot closed in it counts no more.
    func testAFlightThatNobodyListensToIsAsOldAsItsLastSpeed() {
        let m = monitor("speed")
        isFiled = false
        for (without, isSame) in [(300.0, true), (3_000, false)] {
            fly(m, SimCockpit.parked, 65)
            fly(m, SimCockpit.cruise, 130)
            XCTAssertEqual(m.banner, .silent(.noAirplane))
            m.closeBanner()
            fly(m, FlightConditions(), without)
            clock += 2_400
            fly(m, SimCockpit.cruise, 130)
            XCTAssertEqual(m.banner, isSame ? nil : .silent(.noAirplane), "\(without) seconds without a speed")
        }
    }

    /// The same when nothing can listen: a closed iPad that is opened again at home looks like a flight without GPS. What an earlier flight left
    /// behind must show there.
    func testAFlightThatNobodyListensToEndsToo() {
        for why in [EngineFlightMonitor.Silence.noAirplane, .undescribed, .twin] {
            let m = monitor("\(why)"), a = why == .noAirplane ? nil : without(why)
            isFiled = true
            fly(m, SimCockpit.cruise, 300)
            m.take(moment(), now: clock)
            fly(m, SimCockpit.parked, 65)
            isFiled = a != nil
            fly(m, SimCockpit.cruise, 300, a)
            XCTAssertEqual(m.banner, .silent(why))
            fly(m, FlightConditions(), 3_590, a)
            XCTAssertEqual(m.banner, .silent(why), "GPS can be gone for some time")
            fly(m, FlightConditions(), 15, a)
            guard case .landed = m.banner else { return XCTFail("\(why): \(String(describing: m.banner))") }
            m.closeBanner()
            fly(m, SimCockpit.cruise, 300, a)
            XCTAssertEqual(m.banner, .silent(why), "GPS is back, and it still flies")
        }
    }

    /// Nobody can do anything in flight about a second engine, or about one that is not described. So that is said once for each airplane, and not in each
    /// flight.
    func testThatNobodyCanListenIsSaidOnce() {
        for why in [EngineFlightMonitor.Silence.undescribed, .helicopter, .twin] { saidOnce(why) }
    }

    private func saidOnce(_ why: EngineFlightMonitor.Silence) {
        let settings = SettingsInMemory(suiteName: nil), one = without(why), other = without(why)
        var m = EngineFlightMonitor.forTests(folder, mode: .notices, settings: settings)
        func flies(_ a: AircraftProfile) -> EngineFlightMonitor.Banner? {
            fly(m, SimCockpit.parked, 65, a)
            fly(m, SimCockpit.cruise, 130, a)
            return m.banner
        }
        XCTAssertEqual(flies(one), .silent(why))
        XCTAssertEqual(flies(one), .silent(why), "nobody has read it yet")
        m.closeBanner()
        XCTAssertNil(m.banner)
        XCTAssertNil(flies(one))
        XCTAssertEqual(flies(other), .silent(why), "another airplane")
        m.closeBanner()
        m = .forTests(folder, mode: .notices, settings: settings)
        XCTAssertNil(flies(one), "also after the end of the app")
        XCTAssertNil(flies(other))
        var described = one
        described.powerplant = PowerplantSpec()
        described.isRotorcraft = nil
        XCTAssertNil(flies(described))
        XCTAssertTrue(m.isWatching)
        XCTAssertEqual(flies(one), .silent(why), "it was listened to, and now it is not any more")
    }

    /// The list of these airplanes has an end, and the newest stay in it.
    func testTheListOfTheseAirplanesHasAnEnd() throws {
        let settings = try XCTUnwrap(SettingsInMemory(suiteName: nil)), all = (0..<EngineFlightMonitor.mostAccepted + 2).map { _ in without(.twin) }
        let m = EngineFlightMonitor.forTests(folder, mode: .notices, settings: settings)
        for a in all {
            fly(m, SimCockpit.parked, 65, a)
            fly(m, SimCockpit.cruise, 130, a)
            XCTAssertEqual(m.banner, .silent(.twin))
            m.closeBanner()
        }
        XCTAssertEqual(settings.stringArray(forKey: EngineFlightMonitor.acceptedKey), all.suffix(EngineFlightMonitor.mostAccepted).map(\.id.uuidString))
    }

    /// The microphone starts each time, and stops before a look is complete. Nothing stands in the way, and nothing is ever heard.
    func testALookThatNeverComesIsSaid() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        func wait(_ why: EngineFlightReport.Gap.Why?, _ seconds: Int) { for _ in 0..<seconds / 5 { fly(m); m.hears(why, now: clock) } }
        fly(m)
        listen(m, looks: 3)
        wait(nil, 110)
        XCTAssertNil(m.banner)
        wait(nil, 20)
        XCTAssertEqual(m.banner, .silent(.deaf(.microphone)))
        listen(m, looks: 1)
        XCTAssertNil(m.banner)
        wait(.hidden, 600)
        wait(nil, 110)
        XCTAssertNil(m.banner, "back from another app, it has its two minutes again")
        wait(nil, 20)
        XCTAssertEqual(m.banner, .silent(.deaf(.microphone)))
    }

    /// Another app in front, or the mode that says nothing in flight: then only the report has it.
    func testSomeSilenceIsOnlyInTheReport() {
        for (mode, why) in [(EngineFlightMode.list, EngineFlightReport.Gap.Why.busy), (.notices, .hidden)] {
            let m = EngineFlightMonitor.forTests(folder, mode: mode)
            fly(m)
            listen(m, looks: 3)
            for _ in 0..<60 { fly(m); m.hears(why, now: clock) }
            XCTAssertNil(m.banner)
            listen(m, looks: 1)
            XCTAssertEqual(m.current?.gaps.map(\.why), [why])
            XCTAssertEqual(m.current.map(EngineFlightWords.gaps)?.count, 1)
        }
    }

    func testTheQuietModeSpeaksOnlyAfterLanding() {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        m.take(moment(), now: clock)
        fly(m)
        XCTAssertNil(m.banner)
        XCTAssertNil(m.signal)
        fly(m, SimCockpit.parked, 65)
        guard case .landed = m.banner else { return XCTFail("\(String(describing: m.banner))") }
    }

    /// What was only likely is never told in flight. When it turns out to be sure, it is one thing and not two.
    func testAHintIsForTheListUntilItIsSure() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(m)
        m.take(moment(.louder, sure: false, at: 100), now: clock)
        m.take(moment(.louder, sure: false, at: 1_900), now: clock)
        fly(m)
        XCTAssertNil(m.banner)
        XCTAssertNil(m.signal)
        XCTAssertEqual(m.current?.moments.count, 2)
        m.take(moment(.changed, at: 2_100), now: clock)
        let now = try XCTUnwrap(m.current)
        XCTAssertEqual(now.moments.map(\.at), [100, 2_100], "the hint from half an hour before stays")
        XCTAssertEqual(m.shown(now).moments.map(\.at), [2_100], "but in flight no screen shows it")
        m.mode = .list
        XCTAssertEqual(m.shown(now).moments, [], "and in this mode nothing at all")
        fly(m, SimCockpit.parked, 65)
        XCTAssertEqual(try XCTUnwrap(m.reports.first.map(m.shown)).moments.map(\.at), [100, 2_100], "after the landing everything")
    }

    /// The pilot was in another app for long. What was not sure before waits for the landing all the same.
    func testThePartBeforeKeepsItToItselfToo() throws {
        for isEnded in [true, false] {
            let name = "\(isEnded)"
            var m = monitor(name)
            fly(m, SimCockpit.cruise, 300)
            m.take(moment(.louder, sure: false, at: 100), now: clock)
            m.keep()
            clock += 2_400
            if isEnded { m = monitor(name) }
            fly(m, SimCockpit.cruise, 200)
            m.loadReports()
            let part = try XCTUnwrap(m.reports.first { !$0.moments.isEmpty })
            XCTAssertNotEqual(part.id, m.current?.id)
            XCTAssertTrue(m.isUnderWay(part))
            XCTAssertEqual(m.shown(part).moments, [])
            m.read(part)
            m.delete(part)
            XCTAssertEqual(m.reports.first { $0.id == part.id }?.isUnread, true, "nobody has seen it")
            fly(m, SimCockpit.parked, 65)
            XCTAssertFalse(m.isUnderWay(part))
            XCTAssertEqual(m.shown(part).moments.count, 1)
            XCTAssertEqual(m.banner, .landed(part))
        }
    }

    /// iOS has ended the app twice. The first part keeps to itself what was not sure, like the second. A flight that has landed does not.
    func testAllPartsOfAFlightKeepItToThemselves() throws {
        for hasLanded in [false, true] {
            let name = "\(hasLanded)"
            var m = monitor(name)
            fly(m, SimCockpit.cruise, 300)
            m.take(moment(.louder, sure: false, at: 100), now: clock)
            m.keep()
            if hasLanded { fly(m, SimCockpit.parked, 65) }
            for _ in 0..<2 {
                m = restarted(name)
                fly(m, SimCockpit.cruise, 300)
                m.keep()
            }
            XCTAssertEqual(m.reports.count, 3)
            let first = try XCTUnwrap(m.reports.last)
            XCTAssertEqual(first.moments.count, 1)
            XCTAssertEqual(m.isUnderWay(first), !hasLanded)
            XCTAssertEqual(m.shown(first).moments.count, hasLanded ? 1 : 0)
        }
    }

    /// A sound that stays is only likely again and again. The pilot reads one line about it, and not one for every ten minutes.
    func testTheListSaysTheSameThingOnce() {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        for (kind, at) in [(EngineNotice.Kind.louder, 100.0), (.loudest, 700), (.uneven, 1_300), (.changed, 1_600), (.uneven, 1_950), (.louder, 2_000)] {
            m.take(moment(kind, sure: false, at: at), now: clock)
        }
        XCTAssertEqual(m.current?.moments.map(\.at), [100, 1_300, 2_000])
        m.take(moment(.changed, at: 3_500), now: clock)
        XCTAssertEqual(m.current?.moments.map(\.at), [100, 1_300, 3_500], "now it is sure, and this one thing")
        m.take(moment(.loudest, sure: false, at: 4_200), now: clock)
        m.take(moment(.loudest, at: 4_300), now: clock)
        XCTAssertEqual(m.current?.moments.map(\.at), [100, 1_300, 3_500, 4_300], "a notice is always written down")
    }

    /// It was once taken back when a few looks sounded as before. In simulated flights the cylinder was still dead in most of these.
    func testANoticeStaysUntilItIsRead() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices), n = moment()
        fly(m)
        listen(m, looks: 20, to: Self.hum)
        m.take(n, now: clock)
        let before = m.current?.compared ?? 0
        listen(m, looks: 20, to: Self.hum)
        m.keep()
        XCTAssertGreaterThan(m.current?.compared ?? 0, before + 10, "they sound as before")
        XCTAssertEqual(m.banner, .notice(n))
        listen(m, looks: 20)
        fly(m, SimCockpit.cruise, 30 * 60)
        XCTAssertEqual(m.banner, .notice(n))
    }

    /// Switched off in flight, because it is annoying. Then it does not go on about it.
    func testSwitchedOffItIsQuietAtOnce() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(m)
        m.take(moment(), now: clock)
        m.stop()
        XCTAssertNil(m.banner)
        XCTAssertNil(m.stage)
        XCTAssertEqual(m.reports.map(\.isUnread), [false], "the list still has it")
    }

    /// The last part of a flight can be too short to be kept. Then the part before it says that the flight is over.
    func testAShortLastPartEndsTheFlightToo() {
        for isSwitchedOff in [true, false] {
            let m = monitor("\(isSwitchedOff)")
            fly(m, SimCockpit.cruise, 300)
            m.take(moment(), now: clock)
            clock += 2_100
            fly(m, SimCockpit.cruise, 60)
            XCTAssertEqual(m.reports.count, 1)
            XCTAssertNotNil(m.reports.first?.openNotice)
            XCTAssertNotEqual(m.reports.first?.isOver, true)
            if isSwitchedOff { m.stop() } else { fly(m, SimCockpit.parked, 65) }
            XCTAssertEqual(m.reports.map(\.isOver), [true])
            XCTAssertNil(m.reports.first?.openNotice)
        }
    }

    /// It landed while the app was not in front, and then the app was open on the ramp. What is said about that flight must not come back in the next.
    func testALandingThatIsSeenLaterEndsTheFlight() {
        let m = monitor("seen later")
        fly(m, SimCockpit.cruise, 300)
        m.take(moment(), now: clock)
        clock += 2_100
        fly(m, SimCockpit.parked, 70)
        XCTAssertEqual(m.reports.map(\.isOver), [true])
        XCTAssertNil(m.reports.first?.openNotice)
    }

    // MARK: what is kept

    nonisolated private static let silence = [Float](repeating: 0, count: 2_000)
    /// It passes for an engine.
    private static let hum = (0..<2_000).map { Float(0.1 * (sin(Double($0) * 0.06 * .pi) + sin(Double($0) * 0.12 * .pi))) }

    /// So many looks at silence, or at another sound, in flight.
    private func listen(_ m: EngineFlightMonitor, looks: Int, _ air: FlightConditions = SimCockpit.cruise, to sound: [Float] = EngineFlightTests.silence) {
        for _ in 0..<looks {
            while m.isWatching && !m.isDue(clock) { fly(m, air) }
            guard m.isWatching else { return }
            for _ in 0..<16 { clock += 0.5; sound.withUnsafeBufferPointer { m.hear($0, clipped: false, now: clock, date: date) } }
            m.follow(isFiled ? airplane : nil, only: only, air, gravity: nil, now: clock, date: date)
        }
    }

    /// GPS is lost in flight, the listening goes on, and the speed is back only on the ramp. The report must not end where GPS was lost.
    func testASpeedThatIsBackOnlyOnTheGroundDoesNotCutTheFlight() throws {
        for withSpeed in [60.0, 600] {
            let m = monitor("back \(withSpeed)", .list), begin = date
            fly(m, SimCockpit.cruise, withSpeed)
            listen(m, looks: 40, FlightConditions(), to: Self.hum)
            let length = date.timeIntervalSince(begin)
            XCTAssertGreaterThan(length, withSpeed + 600, "setup")
            fly(m, SimCockpit.parked, 65)
            let r = try XCTUnwrap(m.reports.first, "\(withSpeed)")
            XCTAssertEqual(r.end?.timeIntervalSince(r.start) ?? 0, length, accuracy: 15, "\(withSpeed)")
            XCTAssertEqual(r.isOver, true)
        }
    }

    /// Lost on the ground, it says nothing about the flight.
    func testASpeedThatIsLostOnTheGroundDoesNotLengthenTheFlight() throws {
        let m = monitor("taxi", .list), begin = date
        fly(m, SimCockpit.cruise, 600)
        let length = date.timeIntervalSince(begin)
        fly(m, SimCockpit.parked, 30)
        listen(m, looks: 10, FlightConditions(), to: Self.hum)
        fly(m, SimCockpit.parked, 65)
        let r = try XCTUnwrap(m.reports.first)
        XCTAssertEqual(r.end?.timeIntervalSince(r.start) ?? 0, length, accuracy: 15)
    }

    /// A list has room for so many. What the banner shows must be in it, or "What to do" opens nothing.
    func testAFullListStillTakesANotice() {
        let m = monitor("full"), most = EngineFlightMonitor.mostMoments, first = moment()
        fly(m)
        m.take(first, now: clock)
        for i in 1..<most + 5 { m.take(moment(sure: false, at: Double(i) * 2_000), now: clock) }
        XCTAssertEqual(m.current?.moments.count, most)
        let n = moment(at: 100_000)
        m.take(n, now: clock)
        XCTAssertEqual(m.current?.moments.count, most)
        XCTAssertEqual(m.report(with: n)?.id, m.current?.id)
        XCTAssertEqual(m.current?.moments.prefix(2).map(\.at), [0, 4_000], "the oldest hint has made room, and no notice")
    }

    func testAShortHopWithNothingInItIsNotKept() {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        listen(m, looks: 2)
        fly(m, SimCockpit.parked, 65)
        XCTAssertFalse(m.isWatching)
        XCTAssertEqual(EngineFlightStore(directory: folder).load().count, 0)
        XCTAssertNil(m.banner)
    }

    func testTheReportSaysHowMuchWasHeard() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        let begin = date
        listen(m, looks: 10)
        XCTAssertEqual(m.stage, .unheard, "after four looks without an engine")
        fly(m, SimCockpit.parked, 65)
        XCTAssertNil(m.banner, "nothing was noticed, so nothing is said")
        let r = try XCTUnwrap(EngineFlightStore(directory: folder).load().first)
        XCTAssertEqual(r, m.reports.first, "what the file has is what the app shows")
        XCTAssertEqual([r.looks, r.heard, r.compared], [10, 0, 0])
        XCTAssertEqual(r.start.timeIntervalSince(begin), 0, accuracy: 1)
        XCTAssertEqual(r.end.map { $0.timeIntervalSince(date) } ?? .nan, -65, accuracy: 6, "it ended when it was last fast, and not a minute later")
        XCTAssertEqual(r.points.count, 10)
        XCTAssertNil(r.points.first?.rpm)
        XCTAssertTrue(EngineFlightWords.coverage(r).contains("only 0 of 10"), EngineFlightWords.coverage(r))
    }

    /// The app is closed in flight, or iOS ends it while it is away.
    func testAFlightThatWasCutShortIsKept() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(m)
        m.take(moment(), now: clock)
        let told = clock
        listen(m, looks: 1)
        XCTAssertLessThan(clock - told, EngineFlightMonitor.longestRoom + 30, "nobody makes the sound here, and the watch goes on")
        XCTAssertNil(m.signal)
        listen(m, looks: 7)
        m.keep()
        let r = try XCTUnwrap(EngineFlightStore(directory: folder).load().first)
        XCTAssertNil(r.end)
        XCTAssertEqual(r.moments.count, 1)
        XCTAssertTrue(r.isUnread)
        XCTAssertTrue(EngineFlightWords.flight(r).contains("then the app was closed"))
        let today = EngineFlightWords.which(r, now: r.start.addingTimeInterval(60)), later = EngineFlightWords.which(r, now: r.start.addingTimeInterval(3 * 86_400))
        XCTAssertEqual(today, "\(r.title), \(EngineFlightWords.flight(r)).")
        XCTAssertTrue(later.contains(r.start.formatted(.dateTime.month(.abbreviated).day())), "three days later the time alone would look like today: \(later)")
        XCTAssertTrue(EngineFlightWords.flight(r, isUnderWay: true).hasSuffix("still flying"))
    }

    /// Nothing listened at the end, and then iOS ended the app: the list has to say that too.
    func testTheSilenceBeforeTheEndOfTheAppIsKept() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        let begin = clock
        listen(m, looks: 8)
        let heard = clock
        for _ in 0..<240 { fly(m); m.hears(.lowPower, now: clock) }
        m.keep()
        let r = try XCTUnwrap(EngineFlightStore(directory: folder).load().first)
        XCTAssertNil(r.end)
        XCTAssertEqual(r.through.timeIntervalSince(r.start), clock - begin, accuracy: 2, "so long the app was there")
        XCTAssertEqual(r.gaps.map(\.why), [.lowPower])
        XCTAssertEqual(try XCTUnwrap(r.gaps.first).seconds, clock - heard, accuracy: 10)
        XCTAssertEqual(m.current?.gaps, [], "it can still end")
        listen(m, looks: 1)
        XCTAssertEqual(m.current?.gaps.count, 1)
    }

    /// The disk is full for a while. The log of a test build goes on when there is room again, and ends with the flight.
    func testALogGoesOnWhenThereIsRoomAgain() throws {
        let place = folder.appendingPathComponent("logs", isDirectory: true), log = EngineFlightLog(directory: place)
        log.begin(EngineFlightReport(aircraftID: airplane.id, engine: PowerplantSpec(), start: date), at: clock)
        let written = try XCTUnwrap(log.folder)
        func climb(_ n: Int) { for _ in 0..<n { clock += 4; log.climbed(SimCockpit.cruise, at: clock) } }
        climb(5)
        var limit = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_FSIZE, &limit), 0)
        let size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: written.appendingPathComponent(EngineRecording.logName).path)[.size] as? Int)
        let before = signal(SIGXFSZ, SIG_IGN)
        var full = rlimit(rlim_cur: rlim_t(size + 10), rlim_max: limit.rlim_max)
        XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &full), 0)
        climb(3)
        XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &limit), 0)
        signal(SIGXFSZ, before)
        climb(4)
        log.end("the flight is over")
        XCTAssertNil(log.folder, "nothing is being written any more, so it is in the list, and can be deleted")
        let (_, events) = try XCTUnwrap(EngineRecording.readLog(written))
        XCTAssertEqual(events.filter { $0.event == .air }.count, 9, "only what came while it was full is missing")
        XCTAssertEqual(events.last?.event, .end)
    }

    /// Without that a crash would lose the whole flight.
    func testAFlightIsSavedOnTheWay() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        listen(m, looks: 4)
        XCTAssertEqual(EngineFlightStore(directory: folder).load().count, 0)
        fly(m, SimCockpit.cruise, EngineFlightMonitor.keepEvery)
        XCTAssertEqual(try XCTUnwrap(EngineFlightStore(directory: folder).load().first).looks, 4)
        XCTAssertFalse(m.isDiskFull)
    }

    /// An iPad that goes home in a bag knows no speed and hears no engine. That is no flight of ten hours.
    func testAFlightWithoutSpeedAndEngineEnds() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        listen(m, looks: 3)
        listen(m, looks: 200, FlightConditions())
        XCTAssertFalse(m.isWatching)
        XCTAssertEqual(m.reports.count, 0, "a hop of a minute, although it was saved on the way")
        XCTAssertEqual(EngineFlightStore(directory: folder).load().count, 0)
        fly(m)
        listen(m, looks: 12)
        let last = clock
        listen(m, looks: 200, FlightConditions())
        XCTAssertFalse(m.isWatching)
        XCTAssertLessThan(clock - last, EngineFlightMonitor.lostAfter + 60)
        XCTAssertEqual(try XCTUnwrap(m.reports.first?.end).timeIntervalSince1970, 1_800_000_000 + last, accuracy: 6)
        // A fan sounds like an engine, and nothing knows the speed: that has an end too.
        fly(m)
        let fan = clock
        while m.isWatching && clock < fan + 9_000 {
            fly(m, FlightConditions(), 1_500)
            for _ in 0..<16 where m.isWatching { clock += 0.5; Self.hum.withUnsafeBufferPointer { m.hear($0, clipped: false, now: clock, date: date) } }
            XCTAssertTrue(!m.isWatching || m.current.map { _ in m.stage != .unheard } ?? false, "\(String(describing: m.stage))")
        }
        XCTAssertEqual(clock - fan, EngineFlightMonitor.lostForGood, accuracy: 1_600)
        // Where the microphone is taken, nobody knows whether there is an engine, so it takes longer.
        fly(m)
        let begin = clock
        while m.isWatching && clock < begin + 7_200 { fly(m, FlightConditions()); m.hears(.busy, now: clock) }
        XCTAssertEqual(clock - begin, EngineFlightMonitor.lostUnheard, accuracy: 10)
    }

    /// After the landing people talk. One look at a voice in some can pass for an engine, but the flight has ended when it was last fast.
    func testVoicesDoNotMakeAFlightLonger() throws {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        listen(m, looks: 12)
        let last = clock
        var voice = SimVoice(seed: 4)
        while m.isWatching && clock < last + 3_600 {
            while m.isWatching && !m.isDue(clock) { fly(m, FlightConditions()) }
            for _ in 0..<16 where m.isWatching { clock += 0.5; voice.say(2_000).withUnsafeBufferPointer { m.hear($0, clipped: false, now: clock, date: date) } }
            m.follow(airplane, FlightConditions(), gravity: nil, now: clock, date: date)
        }
        XCTAssertFalse(m.isWatching)
        XCTAssertEqual(try XCTUnwrap(m.reports.first?.end).timeIntervalSince1970, 1_800_000_000 + last, accuracy: 60)
    }

    /// Pilots clear the flight plan in flight. The airplane stays the same.
    func testAClearedFlightPlanChangesNothing() {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        let id = m.current?.id
        isFiled = false
        fly(m, SimCockpit.cruise, 60)
        XCTAssertEqual(m.current?.id, id)
        fly(m, SimCockpit.parked, 65)
        XCTAssertFalse(m.isWatching)
        fly(m, SimCockpit.cruise, 60)
        XCTAssertFalse(m.isWatching, "nobody knows what flies now")
    }

    /// Nor after a long time in another app, or without GPS: then the watch begins anew, with the airplane that it knew.
    func testWithoutAPlanItStillBeginsAnew() {
        for isSpeedKnown in [true, false] {
            let m = monitor("away \(isSpeedKnown)", .list)
            isFiled = true
            fly(m)
            isFiled = false
            clock += 2_400
            if !isSpeedKnown { fly(m, FlightConditions()) }
            fly(m, SimCockpit.cruise, 10)
            XCTAssertEqual(m.current?.aircraftID, airplane.id)
        }
        let m = monitor("lost", .list)
        isFiled = true
        fly(m)
        listen(m, looks: 12)
        isFiled = false
        listen(m, looks: 200, FlightConditions())
        XCTAssertFalse(m.isWatching, "no speed and no engine")
        fly(m, SimCockpit.cruise, 10)
        XCTAssertEqual(m.current?.aircraftID, airplane.id, "GPS is back")
    }

    /// Cleared is not the same as filed for an airplane that has no engine details: that is another one, and nobody can listen to it.
    func testAnotherFiledAirplaneEndsIt() {
        let m = EngineFlightMonitor.forTests(folder, mode: .notices)
        fly(m)
        m.take(moment(), now: clock)
        fly(m, SimCockpit.cruise, 60, without(.undescribed))
        XCTAssertFalse(m.isWatching)
        XCTAssertNil(m.stage)
        fly(m)
        XCTAssertTrue(m.isWatching)
        var helicopter = airplane
        helicopter.isRotorcraft = true
        fly(m, SimCockpit.cruise, 60, helicopter)
        XCTAssertFalse(m.isWatching, "the same airplane, and the pilot has corrected what it is")
    }

    func testAnotherAirplaneOrEngineBeginsAnotherReport() {
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        let first = m.current?.id
        var other = airplane
        other.powerplant?.propBlades = 3
        fly(m, SimCockpit.cruise, 5, other)
        XCTAssertNotEqual(m.current?.id, first, "with another prop the old looks are worth nothing")
        XCTAssertEqual(m.current?.engine.propBlades, 3)
        var second = other
        second.id = UUID()
        fly(m, SimCockpit.cruise, 5, second)
        XCTAssertEqual(m.current?.aircraftID, second.id, "the other airplane of a club, with the same engine")
        var twin = airplane
        twin.id = UUID()
        twin.powerplant?.engineCount = 2
        fly(m, SimCockpit.cruise, 5, twin)
        XCTAssertFalse(m.isWatching, "a twin is not watched")
        XCTAssertNil(m.stage)
    }

    /// An ordinary build after a test build: it has no list of flights, and "Delete all" takes them too.
    func testAllReportsCanBeDeleted() throws {
        let store = EngineFlightStore(directory: folder.appendingPathComponent("old", isDirectory: true))
        XCTAssertTrue(store.isEmpty)
        XCTAssertTrue(store.removeAll(), "nothing was there")
        for _ in 0..<3 { XCTAssertTrue(store.save(EngineFlightReport(aircraftID: airplane.id, engine: PowerplantSpec(), start: date))) }
        try Data("another version wrote this".utf8).write(to: store.directory.appendingPathComponent("\(UUID()).json"))
        XCTAssertEqual(store.load().count, 3)
        XCTAssertFalse(store.isEmpty)
        XCTAssertTrue(store.removeAll())
        XCTAssertTrue(store.isEmpty)
    }

    func testTheLastTwentyFlightsStay() throws {
        let store = EngineFlightStore(directory: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not a flight".utf8).write(to: folder.appendingPathComponent("other.json"))
        for i in 0..<EngineFlightStore.most {
            XCTAssertTrue(store.save(EngineFlightReport(aircraftID: airplane.id, engine: PowerplantSpec(), start: Date(timeIntervalSince1970: Double(i) * 86_400))))
        }
        let m = EngineFlightMonitor.forTests(folder, mode: .list)
        fly(m)
        m.take(moment(), now: clock)
        XCTAssertEqual(m.reports.count, EngineFlightStore.most)
        XCTAssertEqual(m.reports.first?.moments.count, 1)
        let left = store.load()
        XCTAssertEqual(left.map(\.id), m.reports.map(\.id))
        XCTAssertEqual(left.last?.start, Date(timeIntervalSince1970: 86_400), "the oldest one went")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("other.json").path), "what it cannot read, it leaves alone")
        m.delete(left[3])
        XCTAssertEqual(store.load().count, EngineFlightStore.most - 1)
        m.delete(left[0])
        XCTAssertEqual(store.load().count, EngineFlightStore.most - 1, "the flight that is under way would only be written again")
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    // MARK: from the watch to the screen

    private func notice(_ kind: EngineNotice.Kind, _ map: HalfOrderMap) -> EngineNotice {
        var n = EngineNotice(kind: kind, time: 1_240)
        func mean(_ cylinders: Float, _ rpm: Double) -> LookMean {
            var look = EngineLook()
            look.rpm = rpm
            look.spread = 0.001
            look.unevenness = 4
            look.unevennessNoise = 1
            for i in 0..<CrankComb.slots {
                look.inBand[i] = 1
                look.noise[i] = 0.0001
                look.tones.re[i] = map.isBetween[i] ? 0.2 * cylinders : 1
            }
            map.sumUp(&look)
            var m = LookMean()
            m.add(look)
            return m
        }
        if kind.isOfRPM { n.since = 820 } else { n.now = mean(1, 2_410); n.before = mean(0.2, 2_460) }
        n.rpm = 2_410
        n.usualRPM = 2_460
        if kind == .uneven { n.jumps = 12; n.usualJumps = 2.5 }
        return n
    }

    func testAMomentHasTheNumbersOfItsNotice() throws {
        let map = try XCTUnwrap(EngineFlightWatch(spec: PowerplantSpec())).map
        for kind in EngineNotice.Kind.allCases {
            let m = EngineMoment(notice(kind, map), map: map, at: 240, date: date, air: SimCockpit.cruise)
            XCTAssertEqual(m.altitudeFt, 5_500)
            XCTAssertEqual(m.usualRPM ?? .nan, 2_460, accuracy: 0.01)
            // JSON has no NaN, so a moment with one could not be saved.
            XCTAssertEqual(try EngineRecording.decoder().decode(EngineMoment.self, from: EngineRecording.encoder().encode(m)).kind, kind)
            XCTAssertEqual(m.rpm ?? .nan, 2_410, accuracy: 0.01)
            if kind.isOfRPM {
                XCTAssertEqual(m.slidFor, 420)
                XCTAssertTrue(m.tones.isEmpty)
                continue
            }
            XCTAssertEqual(m.tones.map(\.order), map.isBetween.prefix(EngineMoment.drawnSlots).enumerated().filter(\.element).map { HalfOrderMap.order($0.offset) })
            for t in m.tones { XCTAssertEqual((t.now ?? .nan) / (t.before ?? .nan), 5, accuracy: 0.5, "five times as loud") }
            XCTAssertEqual(m.jumps != nil, kind == .uneven)
            if kind == .uneven { XCTAssertEqual(m.jumps ?? .nan, 12 * 2.41, accuracy: 0.01, "in RPM, not in thousandths") }
        }
    }

    /// At an RPM that is new in this flight there is nothing to compare with. The page still shows what was heard.
    func testANoticeWithoutEarlierLooksShowsItsTones() throws {
        let map = try XCTUnwrap(EngineFlightWatch(spec: PowerplantSpec())).map
        var n = notice(.loudest, map)
        n.before = LookMean()
        let m = EngineMoment(n, map: map, at: 240, date: date, air: SimCockpit.cruise)
        XCTAssertFalse(m.tones.isEmpty)
        XCTAssertTrue(m.tones.allSatisfy { $0.now != nil && $0.before == nil })
        XCTAssertNil(m.beatDB)
        XCTAssertTrue(EngineFlightWords.what(m, PowerplantSpec()).contains("than at almost any time before in this flight"))
    }

    // MARK: words

    private let engines = [
        PowerplantSpec(), PowerplantSpec(cylinders: 6, propBlades: 3, induction: .injected, propeller: .constantSpeed),
        PowerplantSpec(cylinders: 4, propBlades: 3, gearRatio: 0.412, rpmMin: 1_400, rpmMax: 5_800, ignition: .electronic),
        PowerplantSpec(cylinders: 4, propBlades: 3, gearRatio: 0.59, rpmMin: 800, rpmMax: 3_880, ignition: .diesel, propeller: .constantSpeed),
        PowerplantSpec(cylinders: 9, propBlades: 2, rpmMax: 2_300), PowerplantSpec(cylinders: 6, propeller: .constantSpeed),
    ]

    /// Whatever is known or not, the words are complete, and they never say more than the app can know.
    func testNothingIsClaimedThatNobodyCanHear() {
        let full = [EngineMoment.Tone(order: 0.5, before: 0.2, now: 1.1)]
        for engine in engines {
            for kind in EngineNotice.Kind.allCases {
                for isSure in [true, false] {
                    for isKnown in [true, false] {
                        var m = EngineMoment(date: date, at: 700, kind: kind, isSure: isSure)
                        if isKnown {
                            m.rpm = 2_290; m.usualRPM = 2_400; m.slidFor = 420; m.jumps = 28.4; m.usualJumps = 0.6; m.beatDB = -3; m.tones = full
                            m.altitudeFt = 5_480; m.groundKt = 104
                        }
                        let steps = EngineFlightWords.whatToDo(m, engine)
                        let all = [EngineFlightWords.headline(m), EngineFlightWords.detail(m, engine), EngineFlightWords.what(m, engine),
                                   EngineFlightWords.spoken(m, engine), EngineFlightWords.canBe(m, engine), EngineFlightWords.afterward(m, engine),
                                   EngineFlightWords.circumstances(m, engine)] + steps
                        for text in all {
                            for word in ["nan", "inf", "Optional", "nil", "failed", "failure", "detonation", "bearing", "is fine", "fuel pump", "single mag", "  ", ".."] {
                                XCTAssertFalse(text.contains(word), "\"\(word)\" in: \(text)")
                            }
                            XCTAssertTrue(text.hasSuffix(".") || text == EngineFlightWords.headline(m), text)
                        }
                        XCTAssertTrue(EngineFlightWords.detail(m, engine).hasPrefix("Check "), "what to do comes before what was heard")
                        XCTAssertTrue(EngineFlightWords.detail(m, engine).contains("gauges"), "every notice sends the pilot to the gauges")
                        XCTAssertEqual(steps.first, "Fly first. This can be a false alarm.")
                        XCTAssertTrue(steps.last?.hasPrefix("You cannot hold altitude?") ?? false, "nobody slows to best glide because of a sound")
                        let inFlight = ([EngineFlightWords.detail(m, engine), EngineFlightWords.canBe(m, engine)] + steps).joined()
                        XCTAssertEqual(inFlight.contains("arburetor"), EngineFlightWords.hasCarburetor(engine))
                        if engine.propeller == .constantSpeed {
                            let words = EngineFlightWords.canBe(m, engine) + steps.joined()
                            XCTAssertFalse(words.contains("RPM fell") || words.contains("RPM can fall"), "a governor holds RPM, and ice costs manifold pressure: \(words)")
                        }
                        if engine.ignition == .diesel { XCTAssertFalse(all.joined().contains("plug") || all.joined().contains("mag check"), "a diesel has neither") }
                        // The harmless reasons come before the bad ones.
                        let canBe = EngineFlightWords.canBe(m, engine)
                        if kind == .rpmDips {
                            XCTAssertTrue(canBe.hasPrefix("Did RPM drop because you moved the throttle") && canBe.contains("If it dropped first"), canBe)
                            XCTAssertFalse(canBe.contains("that is all"), "nobody can know that")
                        } else if kind != .rpmSlides { XCTAssertFalse(canBe.hasPrefix("It can also"), canBe); XCTAssertTrue(canBe.contains("It can also be"), canBe) }
                    }
                }
            }
        }
        for text in [EngineFlightWords.limits, EngineFlightWords.nothing, EngineFlightWords.nothingMeans] { XCTAssertTrue(text.contains("not mean that the engine is fine")) }
        for s in EngineFlightWords.tones.split(separator: ".") { XCTAssertFalse(s.contains("weaker"), "a weaker beat is no proof of anything") }
    }

    func testTheWordsNameTheNumbers() {
        let direct = PowerplantSpec(), geared = PowerplantSpec(gearRatio: 0.5, rpmMax: 5_800)
        var m = EngineMoment(date: date, at: 700, kind: .rpmSlides, isSure: true, rpm: 2_290.4, usualRPM: 2_399.6, slidFor: 420)
        XCTAssertEqual(EngineFlightWords.what(m, direct), "RPM went from 2400 to 2290 in 7 minutes, in level flight.")
        m.kind = .rpmDips
        XCTAssertEqual(EngineFlightWords.what(m, direct), "RPM dropped at least 3 times in 7 minutes, from 2400 to 2290, and came back each time.")
        m.altitudeFt = 4_480
        XCTAssertFalse(EngineFlightWords.circumstances(m, direct).contains("RPM"), "the lowest RPM of the drops is not the one of that moment")
        XCTAssertTrue(EngineFlightWords.circumstances(m, direct).hasSuffix(", 4500 ft."))
        m.kind = .rpmSwings
        m.slidFor = 42
        m.topRPM = 2_452
        XCTAssertEqual(EngineFlightWords.what(m, direct), "RPM keeps swinging between 2290 and 2452, for at least 42 seconds now. The propeller governor should hold it steady.")
        XCTAssertEqual(EngineFlightWords.what(m, geared), "RPM keeps swinging between 2290 and 2452 (1145 to 1226 at the prop), for at least 42 seconds now. The propeller "
                       + "governor should hold it steady.")
        XCTAssertFalse(EngineFlightWords.circumstances(m, direct).contains("RPM"))
        m.topRPM = nil
        XCTAssertEqual(EngineFlightWords.what(m, direct), "RPM keeps swinging, for at least 42 seconds now. The propeller governor should hold it steady.")
        XCTAssertTrue(EngineFlightWords.canBe(m, direct).contains("it is often the propeller governor"), "RPM that swings is no loss of power")
        m = EngineMoment(date: date, at: 700, kind: .uneven, isSure: true, rpm: 2_400, jumps: 28.4, usualJumps: 0.6)
        XCTAssertEqual(EngineFlightWords.what(m, direct), "RPM flutters by about 28. Before, it was less than 1. Your tach can show more or less of it.")
        m = EngineMoment(date: date, at: 700, kind: .changed, isSure: true, rpm: 4_800, usualRPM: 4_810)
        XCTAssertEqual(EngineFlightWords.what(m, geared), "It sounds rougher than earlier in this flight, at 4800 RPM (2400 at the prop).")
        m = EngineMoment(date: date, at: 700, kind: .roughSinceDrop, isSure: true, rpm: 2_268, usualRPM: 2_430)
        XCTAssertEqual(EngineFlightWords.what(m, direct), "RPM fell from 2430 to 2268, and it has sounded rougher since.")
        // The loudest of the flight: RPM that fell is on the tach too, so it is said first.
        m = EngineMoment(date: date, at: 700, kind: .loudest, isSure: true, rpm: 2_300, usualRPM: 2_320)
        XCTAssertEqual(EngineFlightWords.what(m, direct), "It sounds rougher than at almost any time before in this flight, at 2300 RPM.")
        m.usualRPM = 2_500
        XCTAssertEqual(EngineFlightWords.what(m, direct), "RPM went down from 2500 to 2300, and it sounds rougher than at almost any time before in this flight.")
        XCTAssertTrue(EngineFlightWords.canBe(m, direct).contains("RPM fell as well, so think of carburetor ice."))
        XCTAssertEqual(EngineFlightWords.minutes(42), "42 seconds")
        XCTAssertEqual(EngineFlightWords.minutes(1.2), "1 second")
        XCTAssertEqual(EngineFlightWords.minutes(4_330), "1 h 12 min")
        for s in [EngineFlightWatch.Stage.settling, .learning, .comparing, .suspicious, .restless, .quiet, .unheard] { XCTAssertTrue(EngineFlightWords.stage(s).hasSuffix(".")) }
        XCTAssertEqual(EngineFlightWords.now(.comparing, .paused(.lowBattery)), "Paused: battery below 20%. Charge the device. Nothing is compared now.")
        XCTAssertEqual(EngineFlightWords.now(.comparing, .waiting), EngineFlightWords.stage(.comparing), "a pause between two looks is no silence")
    }

    /// An empty list must not look like praise.
    func testTheReportSaysWhenNobodyListened() {
        var r = EngineFlightReport(aircraftID: airplane.id, engine: PowerplantSpec(), start: date, end: date.addingTimeInterval(7_200), looks: 180, heard: 170, compared: 140)
        XCTAssertEqual(EngineFlightWords.coverage(r), "Compared with earlier in the flight 140 times, 8 seconds of sound each.")
        XCTAssertEqual(EngineFlightWords.gaps(r), [])
        for (i, why) in EngineFlightReport.Gap.Why.allCases.enumerated() { r.gaps.append(.init(at: Double(i) * 1_000, seconds: 200 + 100 * Double(i), why: why)) }
        r.gaps.append(.init(at: 6_500, seconds: 2_460))
        let lines = EngineFlightWords.gaps(r)
        XCTAssertEqual(lines.count, 6, "the five longest, and how many more")
        XCTAssertEqual(lines.last, "And 2 shorter times.")
        XCTAssertTrue(lines.contains("Not listened to from \(EngineFlightWords.time(date.addingTimeInterval(6_500))), for 41 minutes."))
        XCTAssertTrue(lines.contains { $0.hasSuffix("for 10 minutes: the battery was below 20%.") }, "\(lines)")
        r.gaps.removeLast()
        XCTAssertEqual(EngineFlightWords.gaps(r).last, "And 1 shorter time.")
        r.compared = 0
        XCTAssertTrue(EngineFlightWords.row(r).hasSuffix("The engine was not compared."), EngineFlightWords.row(r))
        XCTAssertEqual(EngineFlightWords.coverage(r), "The sound was never compared. That takes some minutes of listening at a steady RPM.",
                       "a flight of two hours is not too short")
        XCTAssertEqual(EngineFlightWords.nothing(r, isUnderWay: false, .notices), "Nothing noticed, but the engine was never compared. So this says nothing about it.")
        XCTAssertEqual(EngineFlightWords.count([r], isOneUnderWay: false), "1 flight, not compared in 1")
        let blank = r
        r.compared = 9
        XCTAssertTrue(EngineFlightWords.row(r).hasSuffix("Nothing noticed."))
        XCTAssertEqual(EngineFlightWords.count([r, blank], isOneUnderWay: false), "2 flights, nothing noticed, not compared in 1")
        XCTAssertFalse(EngineFlightWords.coverage(r).contains("heard"), "in 170 of 180 looks")
        r.heard = 100
        XCTAssertTrue(EngineFlightWords.coverage(r).hasSuffix(" The engine was heard in 100 of 180 looks."), EngineFlightWords.coverage(r))
        XCTAssertEqual(EngineFlightWords.nothing(r, isUnderWay: false, .notices), EngineFlightWords.nothing)
        r.heard = 80
        XCTAssertEqual(EngineFlightWords.nothing(r, isUnderWay: false, .notices), "Nothing noticed, but the engine was hardly heard. So this says nothing about it.")
    }

    /// What was not sure is told after the landing. Until then no list may say that nothing was noticed.
    func testTheListOfAFlightUnderWaySaysWhatItKeepsBack() {
        var r = EngineFlightReport(aircraftID: airplane.id, engine: PowerplantSpec(), start: date, end: date.addingTimeInterval(3_600), looks: 90, heard: 90, compared: 60)
        XCTAssertTrue(EngineFlightWords.row(r, isUnderWay: true, .notices).hasSuffix("No warning so far."))
        XCTAssertTrue(EngineFlightWords.row(r, isUnderWay: true, .list).hasSuffix(EngineFlightWords.quietMode))
        XCTAssertTrue(EngineFlightWords.nothing(r, isUnderWay: true, .notices).contains("What was not sure is shown after landing."))
        XCTAssertEqual(EngineFlightWords.nothing(r, isUnderWay: true, .list), EngineFlightWords.quietMode)
        XCTAssertEqual(EngineFlightWords.nothing(r, isUnderWay: false, .notices), EngineFlightWords.nothing)
        XCTAssertEqual(EngineFlightWords.count([], isOneUnderWay: true), "1 flight, under way")
        XCTAssertEqual(EngineFlightWords.count([r], isOneUnderWay: false), "1 flight, nothing noticed")
        r.moments = [moment()]
        XCTAssertEqual(EngineFlightWords.count([r, r], isOneUnderWay: true), "2 flights, something noticed in 2. One more is under way.")
    }

    /// Before somebody switches it on, they read what it cannot do, when it listens, and what it keeps.
    func testTheConditionsAreOnTheCard() {
        for keeps in [true, false] {
            let text = EngineFlightWords.conditions(keepsNumbers: keeps)
            for part in ["only while Obelisk is on the screen", "orange dot", "set Auto-Lock to Never", "No sound is recorded, and nothing is sent", "the engine is fine"] {
                XCTAssertTrue(text.contains(part), part)
            }
            XCTAssertEqual(text.contains("under Recordings"), keeps)
        }
        XCTAssertTrue(EngineFlightWords.bounds(isTest: false).contains("what was wrong in the first 5 minutes or so sounds normal to it"))
        XCTAssertTrue(EngineFlightWords.bounds(isTest: true).hasSuffix("never on a real one."))
        XCTAssertEqual(EngineFlightWords.special(PowerplantSpec(engineCount: 2)), EngineFlightWords.twin)
        XCTAssertEqual(EngineFlightWords.special(PowerplantSpec(cylinders: 7)), EngineFlightWords.radial + " " + EngineFlightWords.ice(PowerplantSpec()))
        XCTAssertTrue(EngineFlightWords.special(PowerplantSpec(cylinders: 9, propeller: .constantSpeed))?.contains("RPM that keeps swinging") ?? false)
        XCTAssertEqual(EngineFlightWords.special(PowerplantSpec()), EngineFlightWords.ice(PowerplantSpec()))
        XCTAssertTrue(EngineFlightWords.ice(PowerplantSpec()).contains("down by 150 or more, often by 300."))
        XCTAssertTrue(EngineFlightWords.ice(engines[2]).contains("down by 300 or more, often by 650."), "a Rotax runs at twice the RPM: \(EngineFlightWords.ice(engines[2]))")
        XCTAssertNil(EngineFlightWords.special(PowerplantSpec(induction: .injected)))
        XCTAssertEqual(EngineFlightWords.special(PowerplantSpec(cylinders: 6, induction: .injected, propeller: .constantSpeed)), EngineFlightWords.governed + "airspeed, manifold pressure and "
                       + "fuel flow, and EGT and CHT if you have them.")
        XCTAssertEqual(EngineFlightWords.special(engines[3]), EngineFlightWords.governed + "airspeed, load and fuel flow.")
        for s in EngineFlightReport.Gap.Why.allCases.map(EngineFlightMonitor.Silence.deaf) + [.unheard, .noAirplane, .undescribed, .helicopter, .twin] {
            XCTAssertTrue(EngineFlightWords.reason(s).hasSuffix("."))
            XCTAssertTrue(EngineFlightWords.obstacle(s).hasSuffix("."))
            XCTAssertEqual(EngineFlightWords.headline(s), s == .unheard ? "Cannot hear the engine" : "Not listening to the engine")
        }
    }

    // MARK: the demo

    /// The pictures of the screens and the UI tests stand on these flights: what they show has to come from the rules, each time the same.
    func testTheDemoFlightsSayWhatTheyAreFor() throws {
        let kinds: [EngineFlightDemo.Fault: [EngineNotice.Kind]] = [.stopped: [.changed, .roughSinceDrop, .loudest], .misses: [.uneven], .slips: [.rpmSlides], .dips: [.rpmDips]]
        for fault in EngineFlightDemo.Fault.allCases {
            let m = EngineFlightMonitor.forTests(folder.appendingPathComponent(fault.rawValue, isDirectory: true), mode: .notices)
            EngineFlightDemo.fly(fault, isLanded: false, airplane, m, now: clock + 3_000, date: date)
            guard let expected = kinds[fault] else { XCTAssertEqual(m.banner, fault == .deaf ? .silent(.deaf(.microphone)) : fault == .unheard ? .silent(.unheard) : nil, fault.rawValue); continue }
            guard case .notice(let n) = m.banner else { XCTFail("\(fault.rawValue): \(String(describing: m.banner)), \(m.current?.moments ?? [])"); continue }
            XCTAssertTrue(expected.contains(n.kind), "\(fault.rawValue): \(n.kind)")
            let told = m.current?.moments.filter(\.isSure).map { Int($0.at) } ?? []
            XCTAssertEqual(told.count, 1, "\(fault.rawValue), told after \(told) seconds: each picture shows one notice")
            XCTAssertTrue(m.report(with: n)?.points.contains { $0.at == n.at } ?? false, "\(fault.rawValue): its line stands at a point of the picture")
            XCTAssertNil(m.signal, "the computer under the simulator stays quiet")
        }
        let m = EngineFlightMonitor.forTests(folder.appendingPathComponent("landed", isDirectory: true), mode: .notices)
        EngineFlightDemo.fly(.stopped, isLanded: true, airplane, m, now: clock + 3_000, date: date)
        guard case .landed = m.banner else { return XCTFail("\(String(describing: m.banner))") }
        // The pages of the other engines.
        var six = airplane, diesel = airplane
        six.powerplant = PowerplantSpec(cylinders: 6, propBlades: 3, induction: .injected, propeller: .constantSpeed)
        diesel.powerplant = PowerplantSpec(propBlades: 3, rpmMax: 2_300, induction: .injected, ignition: .diesel, propeller: .constantSpeed)
        for (other, fault, kinds) in [(six, EngineFlightDemo.Fault.dips, [EngineNotice.Kind.rpmSwings]), (diesel, .stopped, [.changed, .loudest])] {
            let m = monitor("\(fault) of another engine")
            EngineFlightDemo.fly(fault, isLanded: false, other, m, now: clock + 3_000, date: date)
            guard case .notice(let n) = m.banner else { XCTFail("\(fault): \(String(describing: m.banner)), \(m.current?.moments ?? [])"); continue }
            XCTAssertTrue(kinds.contains(n.kind), "\(fault): \(n.kind)")
        }
    }

    // MARK: the picture

    func testTheScalesHaveRoundNumbersAroundTheData() {
        let all: [([Double], EngineTimeline.Value)] = [([2_395.0, 2_404], .rpm), ([1_800, 2_650], .rpm), ([5_020, 5_480], .rpm), ([], .rpm), ([0.4, 1.1], .jumps),
                                                       ([1, 46], .jumps), ([0.1, 0.2], .between), ([0.2, 1.3], .between), ([0.2, 9], .between), ([], .between)]
        for (values, kind) in all {
            let s = EngineTimeline.scale(values, kind)
            let lines = (s.range.upperBound - s.range.lowerBound) / s.step
            XCTAssertLessThanOrEqual(lines, 6, "\(values)")
            XCTAssertGreaterThanOrEqual(lines, 1)
            XCTAssertEqual(lines, lines.rounded(), accuracy: 1e-9)
            for v in values { XCTAssertTrue(s.range.contains(v), "\(v) in \(s)") }
        }
        XCTAssertGreaterThan(EngineTimeline.scale([0.1, 0.2], .between).range.upperBound, 1, "sound that hardly changes must look like it")
        let steady = EngineTimeline.scale([2_395, 2_404], .rpm).range
        XCTAssertGreaterThanOrEqual(steady.upperBound - steady.lowerBound, 200, "RPM that hardly moves must look like it")
        XCTAssertEqual([0.5, 1, 1.5, 2, 7.5].map(EngineTonesChart.name), ["½", "1", "1½", "2", "7½"])
    }

    /// It cannot tap a place in the picture, and has to get to every part of the flight, also over a hole and back.
    func testAScreenReaderGoesThroughThePicture() {
        let all = [30.0, 62, 94, 126, 158, 1_000, 1_032]
        func walk(from begin: Double?, isForward: Bool) -> [Double?] {
            var at = begin, seen: [Double?] = []
            for _ in 0..<6 { at = EngineTimeline.next(from: at, isForward: isForward, in: all, step: 50); seen.append(at) }
            return seen
        }
        XCTAssertEqual(walk(from: nil, isForward: false), [1_032, 158, 94, 30, 30, 30], "it begins at the end, and stays at the start")
        XCTAssertEqual(walk(from: nil, isForward: true).first, 1_032)
        XCTAssertEqual(walk(from: 30, isForward: true), [94, 158, 1_000, 1_032, 1_032, 1_032])
        XCTAssertNil(EngineTimeline.next(from: nil, isForward: true, in: [], step: 50), "nothing was heard")
        XCTAssertEqual(EngineTimeline.next(from: 30, isForward: true, in: [30], step: 50), 30)
    }
}
