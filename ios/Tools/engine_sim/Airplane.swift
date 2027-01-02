import Foundation

/// An airplane with its engine and its prop, and how it is flown. The numbers are typical ones, rounded, from no handbook.
struct Airplane {
    enum Fuel { case carburetor, injection, diesel }

    let name: String
    let cylinders: Int, blades: Int
    let propeller: PowerplantSpec.Propeller
    /// Of the crank.
    let idle: Double, climb: Double, cruise: Double, redline: Double
    let climbKt: Double, cruiseKt: Double
    var fuel: Fuel
    /// The exhaust goes through a turbine first, which makes its pulses weaker.
    let isTurbo: Bool
    /// Turns of the prop for one of the crank.
    let gear: Double
    /// Into which of two exhaust stacks each cylinder blows, in firing order.
    let stacks: [Int]
    /// The pipes differ in length by up to so many milliseconds of the exhaust's way. A collector ring makes it much.
    let pipeSpread: Double

    init(_ name: String, cylinders: Int, blades: Int, _ propeller: PowerplantSpec.Propeller,
         rpm: (idle: Double, climb: Double, cruise: Double, redline: Double), knots: (climb: Double, cruise: Double),
         _ fuel: Fuel = .carburetor, isTurbo: Bool = false, gear: Double = 1, stacks: [Int]? = nil, pipeSpread: Double = 0.5) {
        self.name = name
        self.cylinders = cylinders
        self.blades = blades
        self.propeller = propeller
        (idle, climb, cruise, redline) = rpm
        (climbKt, cruiseKt) = knots
        self.fuel = fuel
        self.isTurbo = isTurbo
        self.gear = gear
        let usual = [4: [0, 0, 1, 1], 6: [0, 1, 0, 1, 0, 1], 8: [0, 0, 1, 0, 1, 1, 0, 1]]
        self.stacks = stacks ?? usual[cylinders] ?? [Int](repeating: 0, count: cylinders)
        self.pipeSpread = pipeSpread
    }

    /// The limits of the watch were found with these.
    static let known = [
        Airplane("A-65 Cub", cylinders: 4, blades: 2, .fixedPitch, rpm: (600, 2_100, 2_100, 2_300), knots: (48, 65)),
        Airplane("O-200 C150", cylinders: 4, blades: 2, .fixedPitch, rpm: (700, 2_450, 2_500, 2_750), knots: (68, 95)),
        Airplane("O-235 C152", cylinders: 4, blades: 2, .fixedPitch, rpm: (650, 2_350, 2_350, 2_550), knots: (67, 98)),
        Airplane("O-320 C172", cylinders: 4, blades: 2, .fixedPitch, rpm: (650, 2_400, 2_400, 2_700), knots: (75, 108)),
        Airplane("O-360 PA-28", cylinders: 4, blades: 2, .fixedPitch, rpm: (650, 2_450, 2_450, 2_700), knots: (78, 118)),
        Airplane("IO-360 2-blade", cylinders: 4, blades: 2, .constantSpeed, rpm: (650, 2_600, 2_400, 2_700), knots: (90, 135), .injection),
        Airplane("IO-360 3-blade", cylinders: 4, blades: 3, .constantSpeed, rpm: (650, 2_600, 2_450, 2_700), knots: (95, 150), .injection),
        Airplane("O-300 C172", cylinders: 6, blades: 2, .fixedPitch, rpm: (600, 2_400, 2_450, 2_700), knots: (74, 105)),
        Airplane("O-470 C182", cylinders: 6, blades: 2, .constantSpeed, rpm: (600, 2_400, 2_300, 2_600), knots: (85, 135)),
        Airplane("IO-540", cylinders: 6, blades: 2, .constantSpeed, rpm: (650, 2_500, 2_400, 2_700), knots: (95, 145), .injection),
        Airplane("IO-550", cylinders: 6, blades: 3, .constantSpeed, rpm: (700, 2_600, 2_500, 2_700), knots: (110, 170), .injection),
        Airplane("TSIO-360", cylinders: 6, blades: 2, .constantSpeed, rpm: (700, 2_550, 2_450, 2_800), knots: (97, 160), .injection, isTurbo: true),
        Airplane("IO-720", cylinders: 8, blades: 3, .constantSpeed, rpm: (650, 2_500, 2_400, 2_650), knots: (110, 175), .injection),
        Airplane("GTSIO-520", cylinders: 6, blades: 3, .constantSpeed, rpm: (900, 3_100, 2_850, 3_400), knots: (120, 190), .injection, isTurbo: true, gear: 0.667),
        Airplane("Rotax 912", cylinders: 4, blades: 3, .fixedPitch, rpm: (1_800, 5_200, 5_000, 5_800), knots: (65, 105), gear: 1 / 2.43, stacks: [0, 1, 1, 0]),
        Airplane("Rotax 914", cylinders: 4, blades: 3, .constantSpeed, rpm: (1_800, 5_500, 5_000, 5_800), knots: (65, 115), isTurbo: true, gear: 1 / 2.43, stacks: [0, 1, 1, 0]),
        Airplane("Jabiru 2200", cylinders: 4, blades: 2, .fixedPitch, rpm: (900, 2_800, 2_850, 3_300), knots: (65, 95)),
        Airplane("Jabiru 3300", cylinders: 6, blades: 2, .fixedPitch, rpm: (900, 2_750, 2_800, 3_300), knots: (72, 115)),
        Airplane("Kinner", cylinders: 5, blades: 2, .fixedPitch, rpm: (500, 1_700, 1_700, 1_900), knots: (58, 80), pipeSpread: 1.2),
        Airplane("W-670", cylinders: 7, blades: 2, .fixedPitch, rpm: (500, 1_900, 1_850, 2_075), knots: (60, 85), pipeSpread: 1.5),
        Airplane("R-985", cylinders: 9, blades: 2, .constantSpeed, rpm: (500, 2_200, 1_900, 2_300), knots: (80, 110), pipeSpread: 1.8),
        Airplane("M-14P 2-blade", cylinders: 9, blades: 2, .constantSpeed, rpm: (750, 2_400, 2_050, 2_900), knots: (90, 130), gear: 0.658, pipeSpread: 1.8),
        Airplane("AE300 diesel", cylinders: 4, blades: 3, .constantSpeed, rpm: (1_200, 3_880, 3_550, 3_900), knots: (80, 140), .diesel, isTurbo: true, gear: 1 / 1.69, stacks: [0, 0, 0, 0]),
        Airplane("SMA diesel", cylinders: 4, blades: 3, .constantSpeed, rpm: (800, 2_200, 2_150, 2_250), knots: (80, 130), .diesel, isTurbo: true),
        Airplane("IO-360 crossover", cylinders: 4, blades: 2, .constantSpeed, rpm: (650, 2_600, 2_400, 2_700), knots: (95, 150), .injection, stacks: [0, 1, 0, 1]),
        Airplane("TSIO-550", cylinders: 6, blades: 4, .constantSpeed, rpm: (700, 2_500, 2_450, 2_600), knots: (115, 185), .injection, isTurbo: true),
        Airplane("Rotax 912 2-blade", cylinders: 4, blades: 2, .fixedPitch, rpm: (1_800, 5_100, 4_900, 5_800), knots: (62, 100), gear: 1 / 2.43, stacks: [0, 1, 1, 0]),
        Airplane("M-14P 3-blade", cylinders: 9, blades: 3, .constantSpeed, rpm: (750, 2_400, 2_050, 2_900), knots: (90, 130), gear: 0.658, pipeSpread: 1.8),
    ]

    /// No limit was ever tuned on these. They show whether the rules also fit engines that nobody had in mind.
    static let new = [
        Airplane("C-85 C120", cylinders: 4, blades: 2, .fixedPitch, rpm: (600, 2_250, 2_350, 2_575), knots: (63, 88)),
        Airplane("O-540 Dakota", cylinders: 6, blades: 2, .constantSpeed, rpm: (600, 2_400, 2_200, 2_400), knots: (85, 140)),
        Airplane("IO-390", cylinders: 4, blades: 2, .constantSpeed, rpm: (700, 2_650, 2_450, 2_700), knots: (110, 165), .injection, stacks: [0, 0, 0, 0]),
        Airplane("Franklin", cylinders: 6, blades: 2, .fixedPitch, rpm: (600, 2_300, 2_350, 2_600), knots: (70, 102)),
        Airplane("GO-300 C175", cylinders: 6, blades: 2, .fixedPitch, rpm: (750, 2_850, 2_900, 3_200), knots: (78, 115), gear: 0.75),
        Airplane("GO-480 Helio", cylinders: 6, blades: 3, .constantSpeed, rpm: (850, 3_000, 2_650, 3_400), knots: (78, 130), .injection, gear: 0.642),
        Airplane("Rotax 915", cylinders: 4, blades: 3, .constantSpeed, rpm: (1_800, 5_500, 5_200, 5_800), knots: (75, 140), .injection, isTurbo: true, gear: 1 / 2.54, stacks: [0, 1, 1, 0]),
        Airplane("Gipsy Major", cylinders: 4, blades: 2, .fixedPitch, rpm: (600, 2_050, 2_100, 2_550), knots: (62, 90), stacks: [0, 0, 0, 0]),
        Airplane("Ranger", cylinders: 6, blades: 2, .fixedPitch, rpm: (550, 2_150, 2_200, 2_450), knots: (70, 105), stacks: [0, 0, 0, 0, 0, 0]),
        Airplane("R-1340 T-6", cylinders: 9, blades: 2, .constantSpeed, rpm: (500, 2_000, 1_850, 2_250), knots: (95, 140), pipeSpread: 1.8),
        Airplane("AeroVee", cylinders: 4, blades: 2, .fixedPitch, rpm: (900, 3_000, 3_050, 3_400), knots: (74, 112)),
        Airplane("TIO-540 T206", cylinders: 6, blades: 3, .constantSpeed, rpm: (650, 2_450, 2_350, 2_500), knots: (95, 155), .injection, isTurbo: true),
        Airplane("UL520", cylinders: 6, blades: 3, .fixedPitch, rpm: (800, 2_450, 2_550, 2_800), knots: (90, 150), .injection),
        Airplane("IO-360 4-blade", cylinders: 4, blades: 4, .constantSpeed, rpm: (650, 2_650, 2_450, 2_700), knots: (95, 145), .injection),
    ]

    static let all = known + new

    var isFixedPitch: Bool { propeller == .fixedPitch }
    var isCarbureted: Bool { fuel == .carburetor }
    var isRadial: Bool { cylinders % 2 == 1 }
    var isRotax: Bool { name.hasPrefix("Rotax") }
    /// For the summary.
    var group: String { isRadial ? "radial" : isRotax ? "Rotax" : cylinders > 4 ? "six or eight cylinders" : "four cylinders" }

    /// Each cylinder fires in every second turn.
    var firingsPerTurn: Double { Double(cylinders) * 0.5 }
    /// Seconds in which the crank is back at its speed after a push: what turns with it, against its power. One firing that fails costs
    /// 1 / (3 x this x firings a second) of RPM.
    var inertia: Double { gear < 0.5 ? 0.13 : gear < 1 ? 0.2 : cylinders >= 7 ? 0.32 : 0.27 }

    var fullThrottleRPM: Double { isFixedPitch ? climb : redline }
    /// With a fixed pitch RPM goes down with the power, to this share of cruise RPM. A governor holds it at the other one.
    func rpm(_ share: Double, governed: Double = 1) -> Double { cruise * (isFixedPitch ? share : governed) }

    /// What a pilot who knows the engine enters.
    var spec: PowerplantSpec {
        PowerplantSpec(cylinders: cylinders, propBlades: blades, gearRatio: gear, rpmMin: Int((idle * 0.8 / 50).rounded()) * 50, rpmMax: Int(redline),
                       induction: isCarbureted ? .carbureted : .injected, propeller: propeller)
    }
}
