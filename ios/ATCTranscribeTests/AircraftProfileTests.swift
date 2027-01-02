import XCTest
@testable import ATCTranscribe

/// `AircraftProfile` + `AircraftStore` — the flight-plan strip's saved-aircraft hangar.
final class AircraftProfileTests: XCTestCase {

    override func tearDown() {
        AircraftStore.clear()   // don't leak saved profiles into other tests / the running app
        super.tearDown()
    }

    private func seneca() -> AircraftProfile {
        AircraftProfile(callsign: "N8925T", type: "Piper Seneca", cruiseKts: 165, burnGPH: 16.5)
    }

    func testDisplayLine() {
        XCTAssertEqual(seneca().displayLine, "N8925T · Piper Seneca")
        XCTAssertEqual(AircraftProfile(callsign: "N8925T", type: "").displayLine, "N8925T")
        XCTAssertEqual(AircraftProfile().displayLine, "Aircraft", "empty profile falls back to the label")
    }

    func testStoreRoundTrip() {
        let hangar = [seneca(), AircraftProfile(callsign: "N345AB", type: "Cessna 172")]
        AircraftStore.save(hangar)
        let back = AircraftStore.load()
        XCTAssertEqual(back, hangar)
        XCTAssertEqual(back.first?.cruiseKts, 165)
        XCTAssertEqual(back.first?.burnGPH, 16.5)
    }

    func testStoreDropsEmptyAndClears() {
        AircraftStore.save([AircraftProfile()])                 // only an empty profile
        XCTAssertTrue(AircraftStore.load().isEmpty, "empty profiles are not worth persisting")
        AircraftStore.save([seneca()])
        AircraftStore.save([])                                  // empty list clears storage
        XCTAssertTrue(AircraftStore.load().isEmpty)
    }

    func testStoreBounded() {
        let many = (0..<50).map { AircraftProfile(callsign: "N\($0)X", type: "T") }
        AircraftStore.save(many)
        XCTAssertLessThanOrEqual(AircraftStore.load().count, AircraftStore.maxProfiles)
    }

    func testUndecodableStorageDegradesToEmpty() {
        UserDefaults.standard.set(Data("not json".utf8), forKey: AircraftStore.storageKey)
        XCTAssertTrue(AircraftStore.load().isEmpty)
    }

    // MARK: powerplant (engine-sound listener)

    func testProfileSavedBeforePowerplantStillDecodes() throws {
        let legacy = Data(#"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","callsign":"N1","type":"C172"}]"#.utf8)
        let decoded = try JSONDecoder().decode([AircraftProfile].self, from: legacy)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertNil(decoded[0].powerplant, "no engine description means the listener stays off")
    }

    func testPowerplantRoundTrip() {
        var bonanza = seneca()
        bonanza.powerplant = PowerplantSpec(engineCount: 2, cylinders: 6, propBlades: 3,
                                            gearRatio: 1.0, rpmMin: 600, rpmMax: 2_700, induction: .injected, ignition: .oneElectronic)
        AircraftStore.save([bonanza])
        XCTAssertEqual(AircraftStore.load().first?.powerplant, bonanza.powerplant)
    }

    func testPartialPowerplantDecodesDefaults() throws {
        let partial = Data(#"{"cylinders":6}"#.utf8)
        let spec = try JSONDecoder().decode(PowerplantSpec.self, from: partial)
        XCTAssertEqual(spec.cylinders, 6)
        XCTAssertEqual(spec.propBlades, 2)
        XCTAssertEqual(spec.gearRatio, 1.0)
        XCTAssertEqual(spec.induction, .carbureted)
        XCTAssertEqual(spec.ignition, .magnetos)
        XCTAssertEqual(spec.propeller, .fixedPitch)
    }

    func testPowerplantValidation() {
        XCTAssertTrue(PowerplantSpec().isValid)
        XCTAssertTrue(PowerplantSpec(cylinders: 6, propBlades: 3, gearRatio: 0.667, rpmMax: 3_400).isValid,
                      "GTSIO-520")
        XCTAssertTrue(PowerplantSpec(gearRatio: 1 / 2.43, rpmMin: 1_400, rpmMax: 5_800).isValid, "Rotax 912")
        XCTAssertTrue(PowerplantSpec(cylinders: 9, rpmMax: 2_300).isValid, "R-985")
        for n in [2, 3, 10, 12] { XCTAssertEqual(PowerplantSpec(cylinders: n).problems(), [.cylinders]) }
        XCTAssertEqual(PowerplantSpec(propBlades: 6).problems(), [.blades])
        XCTAssertEqual(PowerplantSpec(gearRatio: 2.43).problems(), [.gearRatio], "ratio is prop/crank, not crank/prop")
        XCTAssertEqual(PowerplantSpec(gearRatio: .nan).problems(), [.gearRatio])
        XCTAssertEqual(PowerplantSpec(rpmMin: 2_700, rpmMax: 2_700).problems(), [.rpmRange])
        XCTAssertEqual(PowerplantSpec(engineCount: 3).problems(), [.engineCount])
    }

    /// Typed "2.43:1", as the Rotax manual prints it, used to be saved as direct drive without a word.
    func testGearRatioAsTyped() throws {
        XCTAssertEqual(PowerplantSpec.gearRatio(from: "  "), 1.0, "blank is direct drive")
        for typed in ["2.43:1", "1:2.43", "2.43", " 2,43 : 1 ", "0.41152263"] {
            XCTAssertEqual(try XCTUnwrap(PowerplantSpec.gearRatio(from: typed), typed), 1 / 2.43, accuracy: 1e-6, typed)
        }
        XCTAssertEqual(PowerplantSpec.gearRatio(from: "0.667 "), 0.667)
        for typed in ["geared", "2.43:", ":1", "1:2:3", "0", "-2", "2.43:0"] {
            XCTAssertNil(PowerplantSpec.gearRatio(from: typed), typed)
        }
    }

    func testPowerplantOrders() {
        XCTAssertEqual(PowerplantSpec().firingOrder, 2)
        XCTAssertEqual(PowerplantSpec(cylinders: 6).firingOrder, 3)
        XCTAssertEqual(PowerplantSpec(propBlades: 3, gearRatio: 0.667).bladePassOrder, 2.001, accuracy: 1e-9)
    }
}
