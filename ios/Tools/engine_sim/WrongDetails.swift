import Foundation

/// What a pilot enters wrong about the engine. The app then listens for an engine that is not there. Several can be combined.
enum WrongDetail: String, CaseIterable {
    case fourCylinders = "4-cylinders", sixCylinders = "6-cylinders", twoBlades = "2-blades", threeBlades = "3-blades"
    /// Direct drive instead of a gearbox.
    case noGear = "no-gear"
    /// The redline of another engine, the top of the green arc instead of it, or the redline of the prop instead of that of the crank.
    case redline2700 = "redline-2700", greenArc = "green-arc", propRedline = "prop-redline"
    /// A fixed pitch instead of constant speed, or the other way round.
    case pitch
    case nothingEntered = "nothing-entered", anotherAirplane = "another-airplane"

    /// The engine as the app knows it.
    static func entered(_ wrong: [WrongDetail], for airplane: Airplane, number: Int) -> PowerplantSpec {
        wrong.reduce(into: airplane.spec) { $1.change(&$0, airplane, number: number) }
    }

    private func change(_ spec: inout PowerplantSpec, _ airplane: Airplane, number: Int) {
        let right = airplane.spec
        switch self {
        case .fourCylinders: if right.cylinders == 6 { spec.cylinders = 4 }
        case .sixCylinders: if right.cylinders == 4 { spec.cylinders = 6 }
        case .twoBlades: if right.propBlades == 3 { spec.propBlades = 2 }
        case .threeBlades: if right.propBlades == 2 { spec.propBlades = 3 }
        case .noGear: spec.gearRatio = 1
        case .redline2700: spec.rpmMax = 2_700
        case .greenArc: if right.rpmMax > 2_500 && right.rpmMax < 2_800 { spec.rpmMax = 2_500 }
        case .propRedline where right.gearRatio == 1: break         // it is the same one
        case .propRedline:
            spec.rpmMax = Int((Double(right.rpmMax) * right.gearRatio / 50).rounded()) * 50
            spec.rpmMin = min(spec.rpmMin, 500)
        case .pitch: spec.propeller = right.propeller == .fixedPitch ? .constantSpeed : .fixedPitch
        case .nothingEntered: spec = PowerplantSpec()
        case .anotherAirplane: spec = WrongDetail.another(airplane, number: number).spec
        }
    }

    /// One that stands 5 to 15 places further in the hangar.
    private static func another(_ airplane: Airplane, number: Int) -> Airplane {
        var hangar = Airplane.known
        // In the first checks a two-stroke stood here, and the O-320 took its place. So that their flights can be flown again, it still does.
        hangar.insert(hangar[3], at: 24)
        let own = hangar.firstIndex { $0.name == airplane.name } ?? 0
        return hangar[(own + 5 + number % 11) % hangar.count]
    }
}
