import XCTest
@testable import ATCTranscribe

/// The traffic rules of the 3D view. A contact drawn at a wrong height is the worst error the picture can
/// make, so these tests hold the tracker to the rules rather than to its arithmetic:
///
/// 1. A contact's height is the ownship altitude of the same input sample plus the like-with-like difference,
///    exactly, and nothing else. There is no field that could hold the contact's own altitude.
/// 2. A height that cannot be compared is a ground ring and a pole with no number: no symbol at any height.
/// 3. A contact is drawn where it was reported. It glides to a new report, stops there, and never moves again
///    until the next one.
/// 4. Reports age: hollow after 15 s, gone after 60 s, and the time of each change can be asked for in advance.
/// 5. Only the pilot's own tail WITH matching position, track and speed hides a contact. Every weaker match
///    stays on the picture, hollow, as `OWN?`; closeness alone does nothing.
///
/// Every scene is synthetic and the clock is a number, so a failure repeats.
final class Flight3DTrafficTests: XCTestCase {

    // MARK: Fixtures

    private static let grid = Flight3DTestSupport.bundledGrid
    private static let home = F3Coord(latDeg: 40.0, lonDeg: -105.0)
    private static let plan = Flight3DTerrainPlan.make(centre: home, latMaxDeg: grid.latMaxDeg, lonMinDeg: grid.lonMinDeg,
                                                       cellsPerDegree: grid.cellsPerDegree)
    /// Level ground at 500 m everywhere in the block.
    private static let flat = surface { _, _ in 500 }
    /// Ground that differs from cell to cell, with a strip of no data, so "on the drawn surface" is a real
    /// lookup and not a constant.
    private static let rough = surface { row, col in col % 23 == 0 ? nil : Double((row * 3 + col * 7) % 13) * 100 }

    private static func surface(_ height: (_ row: Int, _ col: Int) -> Double?) -> Flight3DTerrainSurface {
        Flight3DTerrainBuilder.surface(window: Flight3DTestSupport.syntheticWindow(plan: plan, grid: grid, height: height),
                                       plan: plan)
    }

    private var flat: Flight3DTerrainSurface { Self.flat }
    private var home: F3Coord { Self.home }

    /// The point `nm` away from `from` on a TRUE bearing.
    private func point(_ nm: Double, bearing: Double, from: F3Coord = Flight3DTrafficTests.home) -> F3Coord {
        Flight3DGeo.destination(from: from, bearingDeg: bearing, distanceNm: nm)
    }

    /// A contact 5 NM north at 1,000 ft above us, reported at t = 100, unless said otherwise.
    private func contact(_ id: String, at position: F3Coord? = nil, vertical: Flight3DTrafficVertical = .relative(differenceFt: 1_000),
                         tag: String? = "+10", reportAtS: TimeInterval = 100, track: Double? = 90, speed: Double? = 300,
                         rate: Double? = nil, name: String? = nil, callsign: String? = nil, registration: String? = nil,
                         isDemo: Bool = false) -> Flight3DContactInput {
        Flight3DContactInput(id: id, name: name ?? callsign ?? registration, callsign: callsign, registration: registration,
                             position: position ?? point(5, bearing: 0), vertical: vertical, altitudeTag: tag,
                             trackDeg: track, groundSpeedKt: speed, verticalRateFpm: rate, reportAtS: reportAtS, isDemo: isDemo)
    }

    /// One input sample: our position, our altitude of that sample, our track and speed, and the contacts.
    private func ingest(_ tracker: inout Flight3DTrafficTracker, _ contacts: [Flight3DContactInput], at nowS: TimeInterval,
                        ownship: F3Coord? = Flight3DTrafficTests.home, anchorM: Double? = 1_000, ownTrack: Double? = 90,
                        ownSpeed: Double? = 120, tail: String? = nil) {
        tracker.ingest(contacts, ownship: ownship, ownAltitudeAnchorM: anchorM, ownTrackDeg: ownTrack, ownSpeedKt: ownSpeed,
                       ownTail: tail, nowS: nowS)
    }

    private func states(_ tracker: inout Flight3DTrafficTracker, at nowS: TimeInterval,
                        surface: Flight3DTerrainSurface = Flight3DTrafficTests.flat) -> [Flight3DContactState] {
        var out: [Flight3DContactState] = []
        tracker.states(nowS: nowS, frame: surface.frame, surface: surface, into: &out)
        return out
    }

    /// The one state a tracker holding one drawn contact gives.
    private func only(_ tracker: inout Flight3DTrafficTracker, at nowS: TimeInterval,
                      surface: Flight3DTerrainSurface = Flight3DTrafficTests.flat,
                      file: StaticString = #filePath, line: UInt = #line) throws -> Flight3DContactState {
        let all = states(&tracker, at: nowS, surface: surface)
        XCTAssertEqual(all.count, 1, "expected exactly one drawn contact", file: file, line: line)
        return try XCTUnwrap(all.first, file: file, line: line)
    }

    private func world(_ coord: F3Coord, _ altitudeM: Double = 0) -> F3Vec3 {
        flat.frame.world(coord, altitudeM: altitudeM)
    }

    private func hasDigit(_ text: String) -> Bool { text.contains { $0.isNumber } }

    // MARK: Height

    func testRelativeSitsExactlyDifferenceAboveAnchor() throws {
        var tracker = Flight3DTrafficTracker()
        let anchorM = 1_234.5
        let differencesFt: [Double] = [2_000, -700, 0, 12_345.6]
        let contacts = differencesFt.enumerated().map { n, d in
            contact("c\(n)", at: point(Double(n + 1), bearing: 45), vertical: .relative(differenceFt: d))
        }
        ingest(&tracker, contacts, at: 100, anchorM: anchorM)
        let drawn = states(&tracker, at: 100)
        XCTAssertEqual(drawn.count, differencesFt.count)
        for (state, differenceFt) in zip(drawn, differencesFt) {
            XCTAssertEqual(state.position.z, anchorM + differenceFt * 0.3048,
                           "the drawn height is the anchor plus the difference, to the last bit")
            XCTAssertEqual(state.form, .symbol)
            XCTAssertEqual(state.groundM, 500, "the stalk ends on the drawn surface")
        }
        XCTAssertEqual(tracker.counts, Flight3DTrafficCounts(inRange: 4, shown: 4, airborne: 4, comparable: 4))

        // A symbol is not lifted onto the terrain: a height under the drawn surface is drawn where it is.
        ingest(&tracker, [contact("low", vertical: .relative(differenceFt: -3_000))], at: 101, anchorM: anchorM)
        let low = try only(&tracker, at: 101)
        XCTAssertEqual(low.position.z, anchorM - 3_000 * 0.3048)
        XCTAssertLessThan(low.position.z, low.groundM)
        XCTAssertEqual(low.form, .symbol)
    }

    func testClimbingOwnshipLevelContactStaysAtItsHeight() throws {
        var tracker = Flight3DTrafficTracker()
        let levelM = 3_000 * 0.3048
        for step in 0 ... 10 {
            let ownFt = 1_000 + 100 * Double(step)
            // One unchanged report of a level contact, and one of a contact that climbs in formation with us.
            // The bridge recomputes each difference against the altitude of the sample it sends with it.
            let level = contact("level", vertical: .relative(differenceFt: 3_000 - ownFt))
            let wing = contact("wing", at: point(2, bearing: 180), vertical: .relative(differenceFt: 500))
            let nowS = 100 + Double(step)
            ingest(&tracker, [level, wing], at: nowS, anchorM: ownFt * 0.3048)
            for offsetS in [0.0, 0.1, 0.3, 0.59, 0.6, 0.99] {
                let drawn = states(&tracker, at: nowS + offsetS)
                let levelState = try XCTUnwrap(drawn.first { $0.id == "level" })
                XCTAssertEqual(levelState.position.z, levelM, accuracy: 0.1,
                               "a level contact must not sink as the ownship climbs (own \(ownFt) ft, +\(offsetS) s)")
                XCTAssertEqual(levelState.form, .symbol)
                let wingState = try XCTUnwrap(drawn.first { $0.id == "wing" })
                let wingTargetM = ownFt * 0.3048 + 500 * 0.3048
                XCTAssertLessThanOrEqual(wingState.position.z, wingTargetM + 1.0e-9, "an easing height never passes its target")
                XCTAssertGreaterThanOrEqual(wingState.position.z, wingTargetM - 100 * 0.3048 - 1.0e-9,
                                            "and never falls behind the sample before")
                if offsetS >= 0.6 { XCTAssertEqual(wingState.position.z, wingTargetM, "it has arrived after the ease") }
            }
        }
        // With the level contact alone nothing is gliding: its target did not move, so no frame is asked for.
        var alone = Flight3DTrafficTracker()
        for step in 0 ... 10 {
            let ownFt = 1_000 + 100 * Double(step)
            ingest(&alone, [contact("level", vertical: .relative(differenceFt: 3_000 - ownFt))], at: 100 + Double(step),
                   anchorM: ownFt * 0.3048)
            XCTAssertFalse(alone.isEasing(nowS: 100 + Double(step)), "an unchanged height starts no ease")
        }
    }

    func testNoAnchorTurnsEveryRelativeContactIntoAPole() throws {
        var tracker = Flight3DTrafficTracker()
        let contacts = [
            contact("a", at: point(1, bearing: 0), vertical: .relative(differenceFt: 1_000), tag: "+10", name: "N1AA"),
            contact("b", at: point(2, bearing: 0), vertical: .relative(differenceFt: -500), tag: "-05", rate: 900, name: "N2BB"),
            contact("c", at: point(3, bearing: 0), vertical: .onGround, tag: nil, name: "N3CC"),
        ]
        ingest(&tracker, contacts, at: 100, anchorM: nil)
        let drawn = states(&tracker, at: 100)
        XCTAssertEqual(drawn.map(\.form), [.pole, .pole, .groundDisc])
        XCTAssertEqual(drawn.map(\.labelText), ["N1AA", "N2BB", "N3CC GND"],
                       "a pole carries the name only: no tag, no arrow, nothing that reads as a height")
        for state in drawn {
            XCTAssertEqual(state.position.z, state.groundM, "no symbol at any height")
            XCTAssertFalse(hasDigit(String(state.labelText.dropFirst(4))))
        }
        XCTAssertEqual(tracker.counts, Flight3DTrafficCounts(inRange: 3, shown: 3, airborne: 2, comparable: 0))

        // The altitude comes back: the symbols stand at their heights at once, with no glide up from the ground.
        ingest(&tracker, contacts, at: 101, anchorM: 2_000)
        let back = states(&tracker, at: 101)
        XCTAssertEqual(back.map(\.form), [.symbol, .symbol, .groundDisc])
        XCTAssertEqual(back[0].position.z, 2_000 + 1_000 * 0.3048)
        XCTAssertEqual(back[1].position.z, 2_000 - 500 * 0.3048)
        XCTAssertEqual(back[0].labelText, "N1AA +10")
        XCTAssertEqual(back[1].labelText, "N2BB -05 ↑")
        XCTAssertFalse(tracker.isEasing(nowS: 101))
        XCTAssertEqual(tracker.counts.comparable, 2)

        // And goes again: poles at once.
        ingest(&tracker, contacts, at: 102, anchorM: nil)
        XCTAssertEqual(states(&tracker, at: 102).map(\.form), [.pole, .pole, .groundDisc])
    }

    func testPoleAndGroundDiscSitOnDrawnSurface() throws {
        let rough = Self.rough
        var tracker = Flight3DTrafficTracker()
        var contacts: [Flight3DContactInput] = []
        for n in 0 ..< 12 {
            let vertical: Flight3DTrafficVertical = [.uncomparable, .unknown, .onGround][n % 3]
            contacts.append(contact("c\(n)", at: point(2 + 3 * Double(n), bearing: 30 * Double(n)), vertical: vertical, tag: nil))
        }
        ingest(&tracker, contacts, at: 100)
        let drawn = states(&tracker, at: 100, surface: rough)
        XCTAssertEqual(drawn.count, 12)
        var heights = Set<Double>()
        for state in drawn {
            let n = try XCTUnwrap(Int(state.id.dropFirst()))
            XCTAssertEqual(state.form, n % 3 == 2 ? .groundDisc : .pole)
            let expected = rough.heightM(x: state.position.x, y: state.position.y) ?? rough.lowestM
            XCTAssertEqual(state.groundM, expected, "the ground under a contact is the drawn surface there")
            XCTAssertEqual(state.position.z, expected, "a pole and a ground disc stand on it")
            heights.insert(expected)
        }
        XCTAssertGreaterThan(heights.count, 3, "the fixture must put the contacts on different ground")

        // Off the block, and over a cell with no data, there is no surface: the block's lowest ground is used.
        var far = Flight3DTrafficTracker()
        let offBlock = contact("far", at: point(150, bearing: 90), vertical: .unknown, tag: nil)
        far.ingest([offBlock], ownship: nil, ownAltitudeAnchorM: 1_000, ownTrackDeg: nil, ownSpeedKt: nil, ownTail: nil, nowS: 100)
        let farState = try only(&far, at: 100, surface: rough)
        XCTAssertNil(rough.heightM(x: farState.position.x, y: farState.position.y))
        XCTAssertEqual(farState.groundM, rough.lowestM)
        XCTAssertEqual(farState.position.z, rough.lowestM)
    }

    // MARK: Motion

    func testEaseReachesReportAndNeverPassesIt() throws {
        var tracker = Flight3DTrafficTracker()
        let from = point(5, bearing: 0), to = point(0.5, bearing: 70, from: point(5, bearing: 0))
        ingest(&tracker, [contact("a", at: from, vertical: .relative(differenceFt: 1_000))], at: 100)
        XCTAssertEqual(try only(&tracker, at: 100).position, world(from, 1_000 + 304.8))
        ingest(&tracker, [contact("a", at: to, vertical: .relative(differenceFt: 1_600), reportAtS: 105)], at: 105)

        let start = world(from, 1_000 + 1_000 * 0.3048), end = world(to, 1_000 + 1_600 * 0.3048)
        let path = end - start
        var last = -1.0
        for tick in 0 ... 30 {
            let nowS = 105 + 0.05 * Double(tick)
            let position = try only(&tracker, at: nowS).position
            let along = (position - start).dot(path) / path.dot(path)
            XCTAssertGreaterThanOrEqual(along, last, "the glide only goes forward (t = \(nowS))")
            XCTAssertLessThanOrEqual(along, 1, "and never passes the reported point")
            XCTAssertLessThan(((position - start) - path.scaled(along)).length, 0.01, "on the straight line between the two")
            if tick == 6 { XCTAssertEqual(along, 0.5, accuracy: 0.02, "half way at half time: the ease is linear") }
            if tick >= 12 {
                XCTAssertEqual(position, end, "at 0.6 s and ever after the contact is exactly where it was reported")
            } else {
                XCTAssertLessThan(along, 1)
            }
            XCTAssertEqual(tracker.isEasing(nowS: nowS), tick < 12)
            last = along
        }
    }

    func testNoMotionBetweenReports() throws {
        var tracker = Flight3DTrafficTracker()
        let first = point(8, bearing: 200), second = point(0.42, bearing: 90, from: point(8, bearing: 200))
        ingest(&tracker, [contact("jet", at: first, speed: 300)], at: 100)
        ingest(&tracker, [contact("jet", at: second, reportAtS: 105, speed: 300)], at: 105)
        let rest = world(second, 1_000 + 304.8)
        for tick in 6 ... 50 {
            let nowS = 105 + 0.1 * Double(tick)
            // The ownship keeps sending samples with the same report; none of them may move the contact.
            if tick % 10 == 0 { ingest(&tracker, [contact("jet", at: second, reportAtS: 105, speed: 300)], at: nowS) }
            XCTAssertEqual(try only(&tracker, at: nowS).position, rest,
                           "a 300 kt contact is drawn where it was reported, not where it would be by now (t = \(nowS))")
            XCTAssertFalse(tracker.isEasing(nowS: nowS))
        }
    }

    func testSnapOnFirstSightAndBigJump() throws {
        var tracker = Flight3DTrafficTracker()
        let a = point(5, bearing: 0)
        ingest(&tracker, [contact("a", at: a)], at: 100)
        XCTAssertEqual(try only(&tracker, at: 100).position, world(a, 1_000 + 304.8), "first sight: at its report at once")
        XCTAssertFalse(tracker.isEasing(nowS: 100))

        // Under the snap distance: a glide.
        let near = point(1.9, bearing: 90, from: a)
        ingest(&tracker, [contact("a", at: near, reportAtS: 105)], at: 105)
        XCTAssertTrue(tracker.isEasing(nowS: 105.3))
        XCTAssertNotEqual(try only(&tracker, at: 105.3).position, world(near, 1_000 + 304.8))

        // Over it: a different place, taken at once, height included.
        let jump = point(2.5, bearing: 90, from: near)
        ingest(&tracker, [contact("a", at: jump, vertical: .relative(differenceFt: 4_000), reportAtS: 110)], at: 110)
        XCTAssertEqual(try only(&tracker, at: 110).position, world(jump, 1_000 + 4_000 * 0.3048))
        XCTAssertFalse(tracker.isEasing(nowS: 110))

        // A contact the previous sample did not carry is new to the picture, wherever it was drawn before.
        ingest(&tracker, [], at: 111)
        XCTAssertTrue(states(&tracker, at: 111).isEmpty)
        let back = point(0.5, bearing: 0, from: jump)
        ingest(&tracker, [contact("a", at: back, reportAtS: 112)], at: 112)
        XCTAssertEqual(try only(&tracker, at: 112).position, world(back, 1_000 + 304.8))
        XCTAssertFalse(tracker.isEasing(nowS: 112))
    }

    // MARK: Age

    func testHollowAfterFifteenRemovedAfterSixtyDemoExempt() throws {
        var tracker = Flight3DTrafficTracker()
        let contacts = [
            contact("sym", at: point(1, bearing: 0), name: "N1AA"),
            contact("pole", at: point(2, bearing: 0), vertical: .uncomparable, tag: nil, name: "N2BB"),
            contact("gnd", at: point(3, bearing: 0), vertical: .onGround, tag: nil, name: "N3CC"),
            contact("demo", at: point(4, bearing: 0), name: "DEMO1", isDemo: true),
        ]
        ingest(&tracker, contacts, at: 100)

        let fresh = states(&tracker, at: 114.9)
        XCTAssertEqual(fresh.map(\.form), [.symbol, .pole, .groundDisc, .symbol])
        XCTAssertEqual(fresh.map(\.isOld), [false, false, false, false])

        let old = states(&tracker, at: 115)
        XCTAssertEqual(old.map(\.form), [.hollowSymbol, .pole, .groundDisc, .symbol], "a symbol turns hollow; the others keep their form")
        XCTAssertEqual(old.map(\.isOld), [true, true, true, false])
        XCTAssertEqual(old.map(\.labelText), ["N1AA +10 old 15 s", "N2BB old 15 s", "N3CC GND old 15 s", "DEMO1 +10"])
        XCTAssertEqual(old[0].position.z, 1_000 + 304.8, "a hollow symbol keeps its height")

        XCTAssertEqual(states(&tracker, at: 159.9).count, 4)
        XCTAssertEqual(tracker.counts.inRange, 4)
        let late = states(&tracker, at: 160)
        XCTAssertEqual(late.map(\.id), ["demo"], "a report 60 s old is gone; a seeded contact never ages")
        XCTAssertEqual(tracker.counts, Flight3DTrafficCounts(inRange: 1, shown: 1, airborne: 1, comparable: 1))

        let muchLater = try only(&tracker, at: 100_000)
        XCTAssertEqual(muchLater.form, .symbol)
        XCTAssertFalse(muchLater.isOld)

        // An expired report offered again is not taken back in.
        ingest(&tracker, contacts, at: 161)
        XCTAssertEqual(states(&tracker, at: 161).map(\.id), ["demo"])
        XCTAssertEqual(tracker.counts.inRange, 1)
    }

    func testAgeTextStepsAndNextTimedChange() throws {
        var tracker = Flight3DTrafficTracker()
        ingest(&tracker, [contact("a", name: "N1AA"), contact("demo", at: point(9, bearing: 0), isDemo: true)], at: 100)
        XCTAssertEqual(tracker.nextTimedChangeS(nowS: 100), 115, "the first change is the hollow step")
        XCTAssertEqual(tracker.nextTimedChangeS(nowS: 114.99), 115)
        XCTAssertEqual(tracker.nextTimedChangeS(nowS: 115), 120, "a change that has happened is not announced again")
        XCTAssertEqual(tracker.nextTimedChangeS(nowS: 117.3), 120)
        XCTAssertEqual(tracker.nextTimedChangeS(nowS: 155), 160, "after the last text step comes the removal")
        XCTAssertNil(tracker.nextTimedChangeS(nowS: 160), "nothing left that ages: the seeded contact never does")

        XCTAssertEqual(states(&tracker, at: 119.9)[0].labelText, "N1AA +10 old 15 s")
        XCTAssertEqual(states(&tracker, at: 120)[0].labelText, "N1AA +10 old 20 s")
        XCTAssertEqual(states(&tracker, at: 159.9)[0].labelText, "N1AA +10 old 55 s")

        // Two contacts: the earlier change wins.
        var two = Flight3DTrafficTracker()
        ingest(&two, [contact("a", reportAtS: 100), contact("b", at: point(7, bearing: 0), reportAtS: 92)], at: 100)
        XCTAssertEqual(two.nextTimedChangeS(nowS: 100), 107)
        XCTAssertEqual(two.nextTimedChangeS(nowS: 107), 112)
        XCTAssertEqual(two.nextTimedChangeS(nowS: 113), 115)

        // On the app's clock a report time is about 8e8 s with a fraction, where "now minus report" can come
        // out a rounding step short of 15. Waking at the returned time must always find the change.
        for reportAtS in [789_456_123.123, 812_000_000.7, 799_999_999.999_9, 0.1, 1.0e9 + 1.0 / 3.0] {
            var real = Flight3DTrafficTracker()
            ingest(&real, [contact("a", reportAtS: reportAtS, name: "N1AA")], at: reportAtS + 1)
            var nowS = reportAtS + 1
            var labels: [String] = [try only(&real, at: nowS).labelText]
            var wakes = 0
            while let nextS = real.nextTimedChangeS(nowS: nowS), wakes < 20 {
                XCTAssertGreaterThan(nextS, nowS, "a timed change is always ahead")
                nowS = nextS
                wakes += 1
                let drawn = states(&real, at: nowS)
                if let state = drawn.first {
                    XCTAssertTrue(state.isOld, "woken for the hollow step, the contact is hollow (report \(reportAtS))")
                    XCTAssertNotEqual(state.labelText, labels.last, "every wake finds a new age text")
                    labels.append(state.labelText)
                } else {
                    labels.append("gone")
                }
            }
            XCTAssertEqual(wakes, 10, "hollow at 15 s, a text step every 5 s to 55 s, removal at 60 s")
            XCTAssertEqual(labels.first, "N1AA +10")
            XCTAssertEqual(labels[1], "N1AA +10 old 15 s")
            XCTAssertEqual(labels[9], "N1AA +10 old 55 s")
            XCTAssertEqual(labels.last, "gone")
        }
    }

    func testLabelTextNotRebuiltBetweenAgeSteps() throws {
        var tracker = Flight3DTrafficTracker()
        let contacts = [
            contact("a", at: point(1, bearing: 0), name: "N1AA"),
            contact("b", at: point(2, bearing: 0), vertical: .unknown, tag: nil, name: "N2BB"),
            contact("demo", at: point(3, bearing: 0), name: "DEMO1", isDemo: true),
        ]
        ingest(&tracker, contacts, at: 100)
        XCTAssertEqual(tracker.labelTextBuilds, 0, "labels are built when they are first needed")
        _ = states(&tracker, at: 100)
        XCTAssertEqual(tracker.labelTextBuilds, 3)

        // Steady frames, and input samples that change nothing a label says: no string is built.
        for tick in 1 ... 140 {
            let nowS = 100 + 0.1 * Double(tick)
            if tick % 10 == 0 { ingest(&tracker, contacts, at: nowS, anchorM: 1_000 + Double(tick)) }
            _ = states(&tracker, at: nowS)
        }
        XCTAssertEqual(tracker.labelTextBuilds, 3)

        _ = states(&tracker, at: 115)
        XCTAssertEqual(tracker.labelTextBuilds, 5, "crossing the hollow step rebuilds the two that age, once")
        for tick in 1 ... 49 { _ = states(&tracker, at: 115 + 0.1 * Double(tick)) }
        XCTAssertEqual(tracker.labelTextBuilds, 5)
        _ = states(&tracker, at: 120)
        XCTAssertEqual(tracker.labelTextBuilds, 7)

        // A new report with a new tag rebuilds that one label; a changed climb rate with the same arrow does not.
        var changed = contacts
        changed[0] = contact("a", at: point(1, bearing: 0), tag: "+12", reportAtS: 121, rate: 100, name: "N1AA")
        ingest(&tracker, changed, at: 121)
        let after = states(&tracker, at: 121)
        XCTAssertEqual(tracker.labelTextBuilds, 8)
        XCTAssertEqual(after[0].labelText, "N1AA +12")
        changed[0].verticalRateFpm = 300
        ingest(&tracker, changed, at: 122)
        _ = states(&tracker, at: 122)
        XCTAssertEqual(tracker.labelTextBuilds, 8)
        changed[0].verticalRateFpm = -800
        ingest(&tracker, changed, at: 123)
        XCTAssertEqual(states(&tracker, at: 123)[0].labelText, "N1AA +12 ↓")
        XCTAssertEqual(tracker.labelTextBuilds, 9)
    }

    // MARK: Which contacts

    func testNearestSixtyFourKeptAndCounts() throws {
        var tracker = Flight3DTrafficTracker()
        var contacts: [Flight3DContactInput] = []
        // 100 in range at distinct distances, offered in a scrambled order, and 10 beyond the radius.
        for n in 0 ..< 100 {
            let k = (n * 37) % 100
            let vertical: Flight3DTrafficVertical = k % 5 == 0 ? .onGround : (k % 5 == 1 ? .unknown : .relative(differenceFt: 500))
            contacts.append(contact("c\(k)", at: point(1 + 0.35 * Double(k), bearing: Double(k * 17 % 360)), vertical: vertical))
        }
        for n in 0 ..< 10 { contacts.append(contact("far\(n)", at: point(40.5 + Double(n), bearing: 10))) }
        ingest(&tracker, contacts, at: 100)

        let drawn = states(&tracker, at: 100)
        XCTAssertEqual(drawn.map(\.id), (0 ..< 64).map { "c\($0)" }, "the nearest sixty-four, nearest first")
        let kept = (0 ..< 64)
        let airborne = kept.filter { $0 % 5 != 0 }.count, comparable = kept.filter { $0 % 5 > 1 }.count
        XCTAssertEqual(tracker.counts, Flight3DTrafficCounts(inRange: 100, shown: 64, airborne: airborne, comparable: comparable))

        var reused = drawn
        reused.reserveCapacity(Flight3DLimits.maxContacts)
        let capacity = reused.capacity
        tracker.states(nowS: 100.5, frame: flat.frame, surface: flat, into: &reused)
        XCTAssertEqual(reused.count, 64)
        XCTAssertEqual(reused.capacity, capacity, "the caller's array is refilled, not regrown")

        // With no ownship there is no distance: everything counts as in range and the first 64 offered are kept.
        var blind = Flight3DTrafficTracker()
        ingest(&blind, contacts, at: 100, ownship: nil)
        XCTAssertEqual(blind.counts.inRange, 110)
        XCTAssertEqual(states(&blind, at: 100).map(\.id), contacts.prefix(64).map(\.id))

        // The same id sent twice is one contact.
        var twice = Flight3DTrafficTracker()
        ingest(&twice, [contact("dup"), contact("dup", at: point(6, bearing: 0))], at: 100)
        XCTAssertEqual(states(&twice, at: 100).count, 1)
        XCTAssertEqual(twice.counts.inRange, 1)

        // Ranking follows the ownship: what was far is kept once it is near.
        let moved = point(30, bearing: 40)
        ingest(&tracker, contacts, at: 101, ownship: moved)
        let after = states(&tracker, at: 101)
        XCTAssertEqual(after.count, 64)
        let distances = after.map { state in contacts.first { $0.id == state.id }.map { Flight3DGeo.distanceNm(moved, $0.position) } ?? -1 }
        XCTAssertEqual(distances, distances.sorted())
        XCTAssertLessThanOrEqual(distances.last ?? 99, Flight3DLimits.trafficRadiusNm)
    }

    /// The pool holds twice what one sample keeps, so a sample whose sixty-four contacts are all new still
    /// finds room beside the sixty-four of the sample before, however often the whole set changes.
    func testWholeSetChangingEverySampleNeverRunsOutOfRoom() throws {
        var tracker = Flight3DTrafficTracker()
        let places = [home, point(300, bearing: 90), point(300, bearing: 180)]
        var crowd: [Flight3DContactInput] = []
        for (p, place) in places.enumerated() {
            for n in 0 ..< 70 { crowd.append(contact("p\(p)-\(n)", at: point(1 + 0.5 * Double(n), bearing: Double(n * 5), from: place))) }
        }
        for round in 0 ..< 9 {
            let p = round % places.count, nowS = 100 + Double(round)
            // Newest last this time, first the next: the order of the list must not matter.
            ingest(&tracker, round % 2 == 0 ? crowd : crowd.reversed(), at: nowS, ownship: places[p])
            let drawn = states(&tracker, at: nowS)
            XCTAssertEqual(drawn.map(\.id), (0 ..< 64).map { "p\(p)-\($0)" }, "round \(round): the nearest sixty-four of this place")
            XCTAssertEqual(tracker.counts, Flight3DTrafficCounts(inRange: 70, shown: 64, airborne: 64, comparable: 64))
            XCTAssertFalse(tracker.isEasing(nowS: nowS), "contacts new to the picture stand at their reports at once")
            let first = try XCTUnwrap(drawn.first)
            XCTAssertEqual(first.position, world(point(1, bearing: 0, from: places[p]), 1_000 + 304.8))
        }
    }

    // MARK: Own echo

    private let tail = "N123AB"

    /// A contact that is our own transponder as a feed reports it: our tail, a tenth of a mile behind, a
    /// hundred feet off, on our track at our speed.
    private func echo(callsign: String? = "N123AB", registration: String? = nil, nm: Double = 0.1, differenceFt: Double = 100,
                      track: Double? = 95, speed: Double? = 118, reportAtS: TimeInterval = 100) -> Flight3DContactInput {
        contact("own", at: point(nm, bearing: 270), vertical: .relative(differenceFt: differenceFt), tag: "+01",
                reportAtS: reportAtS, track: track, speed: speed, callsign: callsign, registration: registration)
    }

    func testIdentityAndKinematicsHidesOwnTransponder() throws {
        for (callsign, registration) in [("N123AB", nil), ("n123ab ", nil), (nil, "N-123AB"), ("UAL12", "N123AB")] as [(String?, String?)] {
            var tracker = Flight3DTrafficTracker()
            let other = contact("other", at: point(3, bearing: 10), callsign: "N999ZZ")
            ingest(&tracker, [echo(callsign: callsign, registration: registration), other], at: 100, tail: tail)
            XCTAssertEqual(states(&tracker, at: 100).map(\.id), ["other"], "own tail, position, track and speed: hidden")
            XCTAssertEqual(tracker.counts, Flight3DTrafficCounts(inRange: 2, shown: 1, airborne: 1, comparable: 1),
                           "the hidden contact stays in the in-range count, so the layer line says one is not drawn")
        }
        // The tail is compared without case, spaces or punctuation on our side too.
        var tracker = Flight3DTrafficTracker()
        ingest(&tracker, [echo()], at: 100, tail: " n-123ab")
        XCTAssertTrue(states(&tracker, at: 100).isEmpty)
        // Hidden is not forgotten: it is removed with its age like any contact.
        XCTAssertEqual(tracker.nextTimedChangeS(nowS: 100), 160)
        XCTAssertEqual(tracker.counts.inRange, 1)
        _ = states(&tracker, at: 160)
        XCTAssertEqual(tracker.counts.inRange, 0)
    }

    func testIdentityWithPositionButNoComparableTrackIsHollowOwnQuestion() throws {
        let cases: [(String, Flight3DContactInput, Double?, Double?)] = [
            ("contact reports no track", echo(track: nil), 90, 120),
            ("contact reports no speed", echo(speed: nil), 90, 120),
            ("ownship has no track", echo(), nil, 120),
            ("ownship has no vouched-for speed", echo(), 90, nil),
        ]
        for (what, contact, ownTrack, ownSpeed) in cases {
            var tracker = Flight3DTrafficTracker()
            ingest(&tracker, [contact], at: 100, ownTrack: ownTrack, ownSpeed: ownSpeed, tail: tail)
            let state = try only(&tracker, at: 100)
            XCTAssertEqual(state.form, .ownEcho, "\(what): drawn hollow, never hidden")
            XCTAssertEqual(state.labelText, Flight3DWording.ownEcho)
            XCTAssertEqual(state.position.z, 1_000 + 100 * 0.3048, "at its own place and height")
            XCTAssertEqual(tracker.counts.shown, 1)
        }
        // Parked with the transponder on: on the ground, no track on either side.
        var parked = Flight3DTrafficTracker()
        let onGround = contact("own", at: point(0.01, bearing: 0), vertical: .onGround, tag: nil, track: nil, speed: 0, callsign: "N123AB")
        ingest(&parked, [onGround], at: 100, ownTrack: nil, ownSpeed: 0, tail: tail)
        let state = try only(&parked, at: 100)
        XCTAssertEqual(state.form, .ownEcho)
        XCTAssertEqual(state.position.z, state.groundM, "with no comparable height it is marked on the ground, at no height")
    }

    func testIdentityWithOpposingTrackIsHollowOwnQuestion() throws {
        let marked: [(String, Flight3DContactInput)] = [
            ("opposite track", echo(track: 270)),
            ("track 21 degrees off", echo(track: 111)),
            ("speed 16 kt off", echo(speed: 136)),
            ("much faster", echo(speed: 300)),
        ]
        for (what, contact) in marked {
            var tracker = Flight3DTrafficTracker()
            ingest(&tracker, [contact], at: 100, tail: tail)
            XCTAssertEqual(try only(&tracker, at: 100).form, .ownEcho, "\(what): our tail but not our motion is shown, hollow")
        }
        let hidden: [(String, Flight3DContactInput)] = [
            ("track 19 degrees off", echo(track: 109)),
            ("track across north", echo(track: 100)),
            ("speed 14 kt off", echo(speed: 134)),
        ]
        for (what, contact) in hidden {
            var tracker = Flight3DTrafficTracker()
            ingest(&tracker, [contact], at: 100, tail: tail)
            XCTAssertTrue(states(&tracker, at: 100).isEmpty, "\(what): inside the limits it is our own transponder")
        }
        // The shortest arc is what counts: 355 and 005 are ten degrees apart.
        var north = Flight3DTrafficTracker()
        ingest(&north, [echo(track: 355)], at: 100, ownTrack: 5, tail: tail)
        XCTAssertTrue(states(&north, at: 100).isEmpty)
    }

    func testIdentityFarAwayIsNotHidden() throws {
        let cases: [(String, Flight3DContactInput)] = [
            ("half a mile away", echo(nm: 0.5)),
            ("400 ft above", echo(differenceFt: 400)),
            ("400 ft below", echo(differenceFt: -400)),
            ("ten miles away", echo(nm: 10)),
        ]
        for (what, contact) in cases {
            var tracker = Flight3DTrafficTracker()
            ingest(&tracker, [contact], at: 100, tail: tail)
            let state = try only(&tracker, at: 100)
            XCTAssertEqual(state.form, .symbol, "\(what): a tail alone hides nothing and marks nothing")
            XCTAssertTrue(state.labelText.hasPrefix("N123AB"))
        }
        // No ownship position: nothing can be near it.
        var blind = Flight3DTrafficTracker()
        ingest(&blind, [echo()], at: 100, ownship: nil, tail: tail)
        XCTAssertEqual(try only(&blind, at: 100).form, .symbol)
        // No tail on file: the same contact is traffic.
        var anonymous = Flight3DTrafficTracker()
        ingest(&anonymous, [echo()], at: 100, tail: nil)
        XCTAssertEqual(try only(&anonymous, at: 100).form, .symbol)
        var blank = Flight3DTrafficTracker()
        ingest(&blank, [echo(callsign: " - ")], at: 100, tail: "  ")
        XCTAssertEqual(try only(&blank, at: 100).form, .symbol, "two empty tails are not the same aircraft")
    }

    func testKinematicMatchIsHollowOwnQuestionNeverHidden() throws {
        var tracker = Flight3DTrafficTracker()
        // Our motion, very close, but no tail to know it by (another callsign; none on file either).
        func shadow(_ reportAtS: TimeInterval, nm: Double = 0.1, track: Double = 92) -> Flight3DContactInput {
            echo(callsign: "N777XY", nm: nm, track: track, reportAtS: reportAtS)
        }
        var forms: [Flight3DContactForm] = []
        for report in 0 ..< 10 {
            let reportAtS = 100 + 5 * Double(report)
            ingest(&tracker, [shadow(reportAtS)], at: reportAtS, tail: tail)
            // The ownship's own samples re-send the same report in between; they are not new reports.
            for second in 1 ... 4 { ingest(&tracker, [shadow(reportAtS)], at: reportAtS + Double(second), tail: tail) }
            forms.append(try only(&tracker, at: reportAtS + 4).form)
        }
        XCTAssertEqual(Array(forms.prefix(2)), [.symbol, .symbol], "one or two matching reports are traffic")
        XCTAssertEqual(Array(forms.dropFirst(2)), [Flight3DContactForm](repeating: .ownEcho, count: 8),
                       "from the third matching report in a row: hollow, and on the picture every time")

        // One report that does not match starts the count again.
        ingest(&tracker, [shadow(150, track: 200)], at: 150, tail: tail)
        XCTAssertEqual(try only(&tracker, at: 150).form, .symbol)
        ingest(&tracker, [shadow(155)], at: 155, tail: tail)
        ingest(&tracker, [shadow(160)], at: 160, tail: tail)
        XCTAssertEqual(try only(&tracker, at: 160).form, .symbol)
        ingest(&tracker, [shadow(165)], at: 165, tail: tail)
        XCTAssertEqual(try only(&tracker, at: 165).form, .ownEcho)

        // The tighter limits: 0.2 NM away matches our tail's radius but not this one, however often.
        var wide = Flight3DTrafficTracker()
        for report in 0 ..< 6 {
            ingest(&wide, [shadow(100 + 5 * Double(report), nm: 0.2)], at: 100 + 5 * Double(report), tail: nil)
            XCTAssertEqual(try only(&wide, at: 100 + 5 * Double(report)).form, .symbol)
        }
    }

    func testCloseTrafficWithoutMatchIsNeverSuppressed() throws {
        // Fifty yards away at our altitude: the contact a pilot most needs to see.
        let cases: [(String, Double?, Double?, Flight3DTrafficVertical, Flight3DContactForm)] = [
            ("head on", 270, 120, .relative(differenceFt: 0), .symbol),
            ("crossing", 180, 120, .relative(differenceFt: 0), .symbol),
            ("no track reported", nil, nil, .relative(differenceFt: 0), .symbol),
            ("overtaking fast", 90, 250, .relative(differenceFt: 50), .symbol),
            ("height not comparable", 270, 120, .uncomparable, .pole),
            ("no altitude", nil, 120, .unknown, .pole),
        ]
        for (what, track, speed, vertical, form) in cases {
            for ownTail in [nil, tail] as [String?] {
                var tracker = Flight3DTrafficTracker()
                for report in 0 ..< 12 {
                    let reportAtS = 100 + 5 * Double(report)
                    let close = contact("x", at: point(0.025, bearing: 90), vertical: vertical, tag: "+00", reportAtS: reportAtS,
                                        track: track, speed: speed, callsign: "N555CC")
                    ingest(&tracker, [close], at: reportAtS, tail: ownTail)
                    let state = try only(&tracker, at: reportAtS)
                    XCTAssertEqual(state.form, form, "\(what), report \(report): distance alone never hides or marks a contact")
                    XCTAssertEqual(tracker.counts.shown, 1)
                }
            }
        }
    }

    // MARK: No absolute altitude

    /// The declarations of this file that describe a contact, by name, as (name, body) pairs.
    private func contactDeclarations(in code: String) -> [(name: String, body: String)] {
        var found: [(String, String)] = []
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        while index < lines.count {
            let words = lines[index].split(separator: " ").map(String.init)
            if lines[index].first?.isWhitespace == false, words.count >= 2, ["struct", "enum"].contains(words[0]),
               words[1].hasPrefix("Flight3DContact") || words[1].hasPrefix("Flight3DTrafficVertical") {
                var body = ""
                index += 1
                while index < lines.count, lines[index] != "}" {
                    body += lines[index] + "\n"
                    index += 1
                }
                found.append((words[1].trimmingCharacters(in: CharacterSet(charactersIn: ":")), body))
            }
            index += 1
        }
        return found
    }

    func testNoAbsoluteAltitudeFieldExists() throws {
        let files = try Flight3DTestSupport.swiftFiles(in: Flight3DTestSupport.coreFolder)
        let source = try XCTUnwrap(files.first { $0.name == "Flight3DTraffic.swift" })
        let code = Flight3DTestSupport.strippedOfCommentsAndStrings(source.text)
        let banned = ["altbaro", "altgeom", "altitudeft", "altitudemsl"]

        let declarations = contactDeclarations(in: code)
        XCTAssertEqual(declarations.map(\.name).sorted(),
                       ["Flight3DContactForm", "Flight3DContactInput", "Flight3DContactState", "Flight3DTrafficVertical"],
                       "the scan must find the contact declarations it is about")
        for declaration in declarations {
            let body = declaration.body.lowercased()
            for word in banned {
                XCTAssertFalse(body.contains(word), "\(declaration.name) must not carry a contact's own altitude (\(word))")
            }
        }
        // Nowhere else in the file either: the tracker has no use for one.
        for word in banned { XCTAssertFalse(code.lowercased().contains(word), "Flight3DTraffic.swift names \(word)") }

        // The fields themselves, pinned: a new one has to be argued past this list.
        let input = contact("a")
        XCTAssertEqual(Mirror(reflecting: input).children.compactMap(\.label),
                       ["id", "name", "callsign", "registration", "position", "vertical", "altitudeTag", "trackDeg",
                        "groundSpeedKt", "verticalRateFpm", "reportAtS", "isDemo"])
        XCTAssertTrue(Mirror(reflecting: input).children.first { $0.label == "altitudeTag" }?.value is String?,
                      "the only altitude a contact carries is the 2D map's tag, as text")
        var tracker = Flight3DTrafficTracker()
        ingest(&tracker, [input], at: 100)
        XCTAssertEqual(Mirror(reflecting: try only(&tracker, at: 100)).children.compactMap(\.label),
                       ["id", "labelText", "position", "groundM", "form", "headingDeg", "isOld"])
        // The one vertical case with a number is a difference.
        if case .relative(let differenceFt) = input.vertical { XCTAssertEqual(differenceFt, 1_000) } else { XCTFail("fixture") }
    }
}
