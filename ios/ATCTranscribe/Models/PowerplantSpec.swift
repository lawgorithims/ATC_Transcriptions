import Foundation

/// What the engine-sound listener needs to know about the aircraft's engines and props.
///
/// The listener works in ENGINE ORDERS (multiples of crank speed E = RPM/60). A four-stroke engine
/// fires `cylinders / 2` times per revolution, and the prop's blade-pass tone sits at
/// `blades × gearRatio` per crank revolution. Those two numbers decide which spectral lines are the
/// healthy engine and prop, and which ones (the half-orders) mean a cylinder is not pulling its share.
/// With them wrong, the listener looks for the engine in the wrong place, so `problems()` rejects
/// anything out of range instead of guessing.
///
/// Every stored key decodes with `decodeIfPresent ?? default`, so adding a field later cannot strand
/// a saved profile (the same back-compat rule `AircraftProfile` follows).
struct PowerplantSpec: Codable, Equatable {
    enum Induction: String, Codable, CaseIterable, Identifiable {
        case carbureted
        case injected
        var id: String { rawValue }
        var title: String { self == .carbureted ? "Carbureted" : "Fuel injected" }
    }

    /// What makes the sparks. A mag check depends on it: an electronic ignition alone loses little RPM or none, and a diesel has nothing
    /// to check.
    enum Ignition: String, Codable, CaseIterable, Identifiable {
        case magnetos = "two mags", oneElectronic = "one mag, one electronic", electronic = "two electronic", diesel = "none (diesel)"
        var id: String { rawValue }
        var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    }

    /// With a fixed pitch, RPM tells of power that is missing. A governor hides it.
    enum Propeller: String, Codable, CaseIterable, Identifiable {
        case fixedPitch = "fixed pitch", constantSpeed = "constant speed"
        var id: String { rawValue }
        var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    }

    enum Problem: Equatable {
        case engineCount, cylinders, blades, gearRatio, rpmRange
    }

    static let allowedEngineCounts = [1, 2]
    /// Four-strokes only. An odd number is a radial.
    static let allowedCylinders = [4, 5, 6, 7, 8, 9]
    static let bladeRange = 2...4
    /// Prop RPM / crank RPM. 1.0 = direct drive (Lycoming, Continental); 0.667 = GTSIO-520;
    /// 0.412 = Rotax 912 (2.43:1).
    static let gearRatioRange = 0.35...1.0
    static let rpmLimits = 300...6_000

    var engineCount = 1
    var cylinders = 4
    var propBlades = 2
    var gearRatio = 1.0
    /// The RPM band the listener searches for the engine in: idle up to redline.
    var rpmMin = 500
    var rpmMax = 2_700
    /// Only for the words: carburetor heat is no advice for an engine without a carburetor.
    var induction = Induction.carbureted
    var ignition = Ignition.magnetos
    /// For listening in flight. A profile without an answer counts as fixed pitch. In simulated flights the wrong answer made no false notice
    /// as long as the pilot left the prop lever alone. With the lever moved again and again, or eased back in small steps, it did: RPM then
    /// drops by hand.
    var propeller = Propeller.fixedPitch

    init(engineCount: Int = 1, cylinders: Int = 4, propBlades: Int = 2, gearRatio: Double = 1.0,
         rpmMin: Int = 500, rpmMax: Int = 2_700, induction: Induction = .carbureted, ignition: Ignition = .magnetos,
         propeller: Propeller = .fixedPitch) {
        self.engineCount = engineCount
        self.cylinders = cylinders
        self.propBlades = propBlades
        self.gearRatio = gearRatio
        self.rpmMin = rpmMin
        self.rpmMax = rpmMax
        self.induction = induction
        self.ignition = ignition
        self.propeller = propeller
    }

    private enum CodingKeys: String, CodingKey {
        case engineCount, cylinders, propBlades, gearRatio, rpmMin, rpmMax, induction, ignition, propeller
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PowerplantSpec()
        engineCount = try c.decodeIfPresent(Int.self, forKey: .engineCount) ?? d.engineCount
        cylinders = try c.decodeIfPresent(Int.self, forKey: .cylinders) ?? d.cylinders
        propBlades = try c.decodeIfPresent(Int.self, forKey: .propBlades) ?? d.propBlades
        gearRatio = try c.decodeIfPresent(Double.self, forKey: .gearRatio) ?? d.gearRatio
        rpmMin = try c.decodeIfPresent(Int.self, forKey: .rpmMin) ?? d.rpmMin
        rpmMax = try c.decodeIfPresent(Int.self, forKey: .rpmMax) ?? d.rpmMax
        induction = try c.decodeIfPresent(Induction.self, forKey: .induction) ?? d.induction
        ignition = try c.decodeIfPresent(Ignition.self, forKey: .ignition) ?? d.ignition
        propeller = try c.decodeIfPresent(Propeller.self, forKey: .propeller) ?? d.propeller
    }

    /// Everything wrong with this spec; empty when the listener can use it.
    func problems() -> [Problem] {
        var out: [Problem] = []
        if !Self.allowedEngineCounts.contains(engineCount) { out.append(.engineCount) }
        if !Self.allowedCylinders.contains(cylinders) { out.append(.cylinders) }
        if !Self.bladeRange.contains(propBlades) { out.append(.blades) }
        if !gearRatio.isFinite || !Self.gearRatioRange.contains(gearRatio) { out.append(.gearRatio) }
        if !Self.rpmLimits.contains(rpmMin) || !Self.rpmLimits.contains(rpmMax) || rpmMin >= rpmMax {
            out.append(.rpmRange)
        }
        assert(out.count <= 5)
        return out
    }

    var isValid: Bool { problems().isEmpty }

    var hasMags: Bool { ignition != .diesel }
    var isRadial: Bool { cylinders % 2 == 1 }
    /// Not on a twin: the sound of two engines is one, and in it the watch found 1 in 20 simulated cylinders that had stopped.
    var canBeWatchedInFlight: Bool { isValid && engineCount == 1 }

    /// A gear ratio as a pilot may type it. Manuals print it both ways round, so "0.412", "2.43", "2.43:1"
    /// and "1:2.43" are all 0.412. Blank is direct drive; nil is not a ratio.
    static func gearRatio(from text: String) -> Double? {
        let typed = text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        if typed.isEmpty { return 1.0 }
        let parts = typed.split(separator: ":", omittingEmptySubsequences: false)
            .map { Double($0.trimmingCharacters(in: .whitespaces)) ?? .nan }
        guard parts.count <= 2, parts.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let a = parts[0], b = parts.count == 2 ? parts[1] : 1
        return a <= b ? a / b : b / a
    }

    /// Firing events per crank revolution (four-stroke): 2 for a 4-cylinder, 3 for a 6-cylinder.
    var firingOrder: Double { Double(cylinders) / 2 }
    /// Prop blade-pass tone per crank revolution.
    var bladePassOrder: Double { Double(propBlades) * gearRatio }
}
