import XCTest
@testable import ATCTranscribe

/// The hangar editor: correcting a saved aircraft without re-filing the flight plan.
///
/// ⚠️ WHAT THESE PIN, AND WHY IT IS NOT MERELY TIDINESS. Editing a saved aircraft was reachable
/// only through the flight-plan strip's "Edit …", which appears for the FILED airplane alone — so
/// reaching any other one meant selecting it first, and selecting rewrites the plan's callsign and
/// aircraft type. A pilot correcting a landing distance had to change their flight plan to do it.
/// `AppModel.updateAircraft` is the path that does not, and the whole value of it is a negative
/// claim — that the plan did NOT move — which is exactly the kind of thing that silently regresses.
final class AircraftHangarTests: XCTestCase {

    override func tearDown() {
        AircraftStore.clear()      // never leak a hangar into another test or the running app
        FlightPlan.clear()
        super.tearDown()
    }

    private func seneca() -> AircraftProfile {
        AircraftProfile(callsign: "N8925T", type: "Piper Seneca", cruiseKts: 165, burnGPH: 16.5)
    }
    private func skyhawk() -> AircraftProfile {
        AircraftProfile(callsign: "N345AB", type: "Cessna 172", cruiseKts: 110, burnGPH: 8.5)
    }

    /// Two airplanes on file, the first one flying. Returns the model with the plan already filed.
    @MainActor private func hangar(filing filed: AircraftProfile,
                                  _ others: AircraftProfile...) -> AppModel {
        let model = AppModel()
        model.aircraftProfiles = [filed] + others
        model.selectAircraft(filed)
        XCTAssertEqual(model.flightPlan?.callsign, filed.callsign, "setup: the plan must be filed")
        XCTAssertEqual(model.selectedAircraft?.id, filed.id, "setup: and matched back to the profile")
        return model
    }

    /// The engine card is hidden while nothing listens, and saving must not drop what it cannot show.
    @MainActor
    func testAHiddenEngineCardLeavesTheStoredEngineAlone() {
        var stored = PowerplantSpec()
        stored.cylinders = 6
        XCTAssertEqual(AircraftSheet.powerplantToSave(stored: stored, form: nil, cardShown: false), stored)
        XCTAssertNil(AircraftSheet.powerplantToSave(stored: stored, form: nil, cardShown: true),
                     "with the card on screen, switching it off removes the description")
    }

    /// A rotor is no prop, so the listener finds no RPM on a helicopter. One that had engine details got "Mag check" all the same.
    @MainActor
    func testAHelicopterHasNoMagCheck() {
        var robinson = AircraftProfile(callsign: "N44RH", type: "R44", powerplant: PowerplantSpec()), cessna = skyhawk()
        XCTAssertTrue(robinson.canListenToEngine)
        robinson.isRotorcraft = true
        XCTAssertFalse(robinson.canListenToEngine)
        XCTAssertFalse(cessna.canListenToEngine, "nobody described its engine")
        cessna.powerplant = PowerplantSpec()
        XCTAssertTrue(cessna.canListenToEngine)
        let model = AppModel()
        model.aircraftProfiles = [robinson, cessna]
        XCTAssertEqual(model.engineListenerAircraft?.callsign, cessna.callsign, "the only one left")
        XCTAssertNil(hangar(filing: robinson, cessna).engineListenerAircraft, "never another one than the filed one")
        // An airplane that is deleted from the hangar stays in the flight plan.
        let sold = skyhawk(), after = hangar(filing: sold, AircraftProfile(callsign: "N1", type: "C182", powerplant: PowerplantSpec()))
        after.deleteAircraft(sold)
        XCTAssertEqual(after.engineListenerOnly?.callsign, "N1")
        XCTAssertNil(after.engineListenerAircraft, "the plan names another one")
        XCTAssertEqual(after.engineListenerFiled?.callsign, sold.callsign)
        XCTAssertEqual(after.engineListenerFiled?.id, after.engineListenerFiled?.id, "the same airplane each time")
    }

    /// In flight a cleared plan changes nothing for the listener, and another filed airplane does, also one that it cannot listen to.
    @MainActor
    func testTheListenerKnowsThatAnAirplaneIsFiled() {
        let robinson = AircraftProfile(callsign: "N44RH", type: "R44", isRotorcraft: true, powerplant: PowerplantSpec()), cessna = skyhawk()
        for filed in [robinson, cessna] {
            let model = hangar(filing: filed)
            XCTAssertNil(model.engineListenerAircraft, filed.callsign)
            XCTAssertEqual(model.engineListenerFiled?.id, filed.id, filed.callsign)
        }
        FlightPlan.clear()
        XCTAssertNil(AppModel().engineListenerFiled)
    }

    /// An airplane can be saved with a type alone. Filing it counted as filing nothing, and the listener took the engine details of another one.
    @MainActor
    func testTheListenerKnowsAnAirplaneWithoutACallsign() {
        let own = AircraftProfile(callsign: "N1", type: "Aquila A210", powerplant: PowerplantSpec()), rented = AircraftProfile(type: "C172")
        let model = hangar(filing: own, rented)
        XCTAssertEqual(model.engineListenerAircraft?.id, own.id)
        model.selectAircraft(rented)
        XCTAssertEqual(model.flightPlan?.callsign, "", "setup")
        XCTAssertEqual(model.engineListenerFiled?.id, rented.id)
        XCTAssertNil(model.engineListenerAircraft, "nobody described its engine, and it is not the other one")
        model.aircraftProfiles[1].powerplant = PowerplantSpec()
        XCTAssertEqual(model.engineListenerAircraft?.id, rented.id)
    }

    /// It gets another type, and then its callsign. The plan has to follow, or nobody knows any more which airplane is filed.
    @MainActor
    func testThePlanFollowsAnAirplaneThatWasFiledWithoutACallsign() {
        var mine = AircraftProfile(type: "Cessna 172", powerplant: PowerplantSpec())
        let model = AppModel()
        model.aircraftProfiles = [mine, seneca()]
        model.selectAircraft(mine)
        mine.type = "Cessna 172S"
        model.updateAircraft(mine)
        XCTAssertEqual(model.flightPlan?.aircraftType, "Cessna 172S")
        XCTAssertEqual(model.engineListenerAircraft?.id, mine.id)
        mine.callsign = "N345AB"
        model.updateAircraft(mine)
        XCTAssertEqual(model.flightPlan?.callsign, "N345AB")
        XCTAssertEqual(model.selectedAircraft?.id, mine.id)
        XCTAssertEqual(model.engineListenerAircraft?.id, mine.id)
        // The other one is not filed, and its edit leaves the plan alone.
        var other = model.aircraftProfiles[1]
        other.type = "Seneca II"
        model.updateAircraft(other)
        XCTAssertEqual(model.flightPlan?.aircraftType, "Cessna 172S")
    }

    /// OK on "cannot listen to this airplane" counts for that one for good. Two that are not in the hangar any more are still two.
    @MainActor
    func testEachAirplaneThatIsMissingHasItsOwnId() {
        var seen: Set<UUID> = []
        for (callsign, type) in [("N1", "C172"), ("N2", "C172"), ("", "C172"), ("", "C182"), ("N345AB", "Cessna 172"), ("N345AC", "Cessna 172")] {
            let sold = AircraftProfile(callsign: callsign, type: type), model = AppModel()
            model.aircraftProfiles = [sold]
            model.selectAircraft(sold)
            model.deleteAircraft(sold)
            let filed = model.engineListenerFiled
            XCTAssertEqual(filed?.displayLine, sold.displayLine)
            XCTAssertNil(model.engineListenerAircraft)
            XCTAssertEqual(filed?.id, model.engineListenerFiled?.id, "the same airplane each time")
            if let filed { XCTAssertTrue(seen.insert(filed.id).inserted, sold.displayLine) }
            FlightPlan.clear()
        }
        XCTAssertEqual(seen.count, 6)
    }

    /// THE REPORTED BUG. Correcting the airplane you are not flying must leave the plan alone.
    @MainActor
    func testEditingAnUnfiledAircraftDoesNotTouchTheFlightPlan() {
        let flying = seneca(), other = skyhawk()
        let model = hangar(filing: flying, other)

        var corrected = other
        corrected.landingOver50Ft = 1_335
        corrected.type = "Cessna 172S"
        model.updateAircraft(corrected)

        XCTAssertEqual(model.flightPlan?.callsign, "N8925T", "the filed callsign must not move")
        XCTAssertEqual(model.flightPlan?.aircraftType, "Piper Seneca", "nor the filed type")
        XCTAssertEqual(model.selectedAircraft?.id, flying.id, "still flying the same airplane")
        XCTAssertEqual(model.aircraftProfiles.first(where: { $0.id == other.id })?.landingOver50Ft,
                       1_335, "and the correction was actually saved")
    }

    /// ⚠️ THE ONE EXCEPTION. `selectedAircraft` matches the plan to a profile BY CALLSIGN, so a
    /// corrected tail number on the airplane already filed has to follow onto the plan — otherwise
    /// the plan points at a callsign no profile has, the strip's checkmark disappears, and the trip
    /// stats drop back to "–" with nothing on screen to explain why.
    @MainActor
    func testCorrectingTheFiledAircraftsTailNumberFollowsOntoThePlan() {
        let flying = seneca()
        let model = hangar(filing: flying, skyhawk())

        var corrected = flying
        corrected.callsign = "N8925Q"          // one transposed character, the usual slip
        model.updateAircraft(corrected)

        XCTAssertEqual(model.flightPlan?.callsign, "N8925Q", "the plan follows the corrected tail")
        XCTAssertEqual(model.selectedAircraft?.id, flying.id,
                       "so the profile is still matched, rather than orphaned by its own rename")
    }

    /// A performance edit to the airplane being flown keeps it filed and keeps feeding the stats.
    @MainActor
    func testEditingTheFiledAircraftsPerformanceKeepsItFiled() {
        let flying = seneca()
        let model = hangar(filing: flying, skyhawk())

        var corrected = flying
        corrected.cruiseKts = 172
        corrected.glideRatio = 10.5
        model.updateAircraft(corrected)

        XCTAssertEqual(model.flightPlan?.callsign, "N8925T")
        XCTAssertEqual(model.selectedAircraft?.cruiseKts, 172, "the stats read the corrected number")
        XCTAssertEqual(model.selectedAircraft?.glideRatio, 10.5)
    }

    /// An id the hangar has never seen is an ADD, and an add does file — the pilot who adds an
    /// airplane added it to fly it. The hangar's own Add button goes through this path.
    @MainActor
    func testAddingThroughTheHangarStillFilesTheNewAircraft() {
        let model = AppModel()
        model.aircraftProfiles = []
        model.flightPlan = nil

        model.updateAircraft(skyhawk())

        XCTAssertEqual(model.aircraftProfiles.count, 1)
        XCTAssertEqual(model.flightPlan?.callsign, "N345AB", "an add files, unlike an edit")
    }

    @MainActor
    func testAnEmptyProfileIsNotSaved() {
        let model = AppModel()
        model.aircraftProfiles = []
        model.updateAircraft(AircraftProfile())
        XCTAssertTrue(model.aircraftProfiles.isEmpty, "nothing worth keeping, nothing kept")
    }

    /// Deleting is left where it already was — inside the editor — and must not disturb the plan,
    /// because the plan, not the hangar, is the source of truth for the current flight.
    @MainActor
    func testDeletingAnUnfiledAircraftLeavesThePlanAlone() {
        let flying = seneca(), other = skyhawk()
        let model = hangar(filing: flying, other)
        model.deleteAircraft(other)
        XCTAssertEqual(model.aircraftProfiles.map(\.id), [flying.id])
        XCTAssertEqual(model.flightPlan?.callsign, "N8925T")
    }

    // MARK: - What the list says about each airplane

    /// The row's warning names what is still a default. A blank field is not neutral: each one
    /// substitutes a conservative value the pilot did not choose, and this line is the only place
    /// that says so before the number matters.
    func testGapsNameWhatIsStillADefault() {
        let bare = AircraftProfile(callsign: "N1", type: "Thing")
        let g = AircraftHangarView.gaps(bare)
        XCTAssertEqual(g, ["trip stats", "glide ratio", "landing distance", "turn-back height"])

        var full = bare
        full.cruiseKts = 110; full.burnGPH = 8.5; full.glideRatio = 9
        full.landingOver50Ft = 1_335; full.turnbackMinimumFtAGL = 800
        XCTAssertTrue(AircraftHangarView.gaps(full).isEmpty, "nothing left to a default")
    }

    /// ⚠️ Half-filled trip stats are still a gap: the strip needs BOTH cruise and burn before it can
    /// show an ETE and a fuel figure, so reporting "done" on one of them would be a lie.
    func testHalfFilledTripStatsAreStillAGap() {
        var half = AircraftProfile(callsign: "N1", type: "Thing", cruiseKts: 110)
        half.glideRatio = 9; half.landingOver50Ft = 1_335; half.turnbackMinimumFtAGL = 800
        XCTAssertEqual(AircraftHangarView.gaps(half), ["trip stats"])
    }

    /// ⚠️ A helicopter must not be nagged for two numbers the app deliberately refuses to use: there
    /// is no fixed-wing landing distance for an autorotation (`AircraftSheet.save` nils it) and no
    /// impossible turn to brief. Asking for them would be asking the pilot to fix a non-problem.
    func testGapsDoNotNagARotorcraftAboutFixedWingNumbers() {
        var heli = AircraftProfile(callsign: "N99HL", type: "R44")
        heli.isRotorcraft = true
        heli.cruiseKts = 100; heli.burnGPH = 15; heli.glideRatio = 4
        XCTAssertTrue(AircraftHangarView.gaps(heli).isEmpty,
                      "no landing distance and no turn-back is the CORRECT state for a rotorcraft")
    }

    func testDetailLineShowsOnlyWhatIsSet() {
        XCTAssertEqual(AircraftHangarView.detailLine(skyhawk()), "Cessna 172 · 110 kt · 8.5 gph")
        XCTAssertEqual(AircraftHangarView.detailLine(AircraftProfile(callsign: "N1")), "No details yet",
                       "a profile with nothing but a tail says so rather than showing an empty line")
        var floats = skyhawk()
        floats.waterOps = .floatOnly
        XCTAssertTrue(AircraftHangarView.detailLine(floats).hasSuffix("floats"),
                      "the water configuration is worth seeing without opening the editor")
    }
}
