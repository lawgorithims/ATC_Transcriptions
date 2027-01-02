import Foundation

/// What to fly, from the command line.
struct Options {
    static let usage = """
    usage: sim.sh [options]
      --flights 100         so many flights
      --first 900000        number of the first one: everything in a flight follows from its number, and with several
                            faults the fault and the airplane from its place in the run
      --faults A,B          what goes wrong, in turn. all: each of the faults. Without it: nothing
      --fleet new           the airplanes that no limit was tuned on, instead of the known ones. known+new: all
      --airplanes "A, B"    only these, in turn
      --scene A+B           odd ways of flying, all of them in each flight
      --strength 1          how far the scenes go. Nothing changes in
                            \(Options.fixedScenes)
      --odd A+B             odd sounds, all of them in each flight
      --wrong A+B           what the pilot entered wrong
      --lop 0.4             share of the leanings that end lean of peak, on engines with fuel injection
      --no-motion-sensor    the app does not notice that the device is moved
      --looks               with --flights 1: everything that the app measured
      --jobs 8              flights at a time. Without it: two fewer than this Mac has cores
      --lines FOLDER        keep the lines of the flights there
      --help

    known fleet:    \(Airplane.known.map { $0.name }.joined(separator: ", "))
    new fleet:      \(Airplane.new.map { $0.name }.joined(separator: ", "))
    faults:         \(Fault.allCases.map { $0.rawValue }.joined(separator: " "))
    scenes:         \(Scene.all.map { $0.name }.joined(separator: " "))
    odd sounds:     \(OddSound.all.map { $0.name }.joined(separator: " "))
    wrong details:  \(WrongDetail.allCases.map { $0.rawValue }.joined(separator: " "))
    """

    /// In two lines.
    private static var fixedScenes: String {
        let names = Scene.all.map { $0.name }.filter(Scene.withoutStrength.contains), half = names.count / 2
        return names[..<half].joined(separator: " ") + "\n" + String(repeating: " ", count: 24) + names[half...].joined(separator: " ")
    }

    private(set) var flights = 100, first = 900_000
    private(set) var faults = [Fault.none], airplanes = Airplane.known
    private(set) var scenes: [(name: String, type: Scene.Type)] = [], strength = 1.0
    private(set) var oddSounds: [String] = [], wrongDetails: [WrongDetail] = []
    private(set) var leanOfPeakShare = 0.4, hasMotionSensor = true, showsLooks = false
    /// `sim.sh` sets these: this process flies every `parts`-th flight from `part` on, or none, because the options are only checked.
    private(set) var part = 0, parts = 1, isCheck = false

    init(_ arguments: [String]) {
        var words = Words(arguments)
        while let option = words.next() {
            switch option {
            case "--flights": flights = words.number(from: 1)
            case "--first": first = words.number(from: 0)
            case "--faults":
                faults = words.names(",").flatMap { $0 == "all" ? Array(Fault.allCases.dropFirst()) : [words.known(Fault(rawValue: $0), $0)] }
            case "--fleet": airplanes = words.names("+").flatMap { words.known(["known": Airplane.known, "new": Airplane.new][$0], $0) }
            case "--airplanes":
                let names = words.names(",").map { name in words.known(Airplane.all.first { $0.name == name }, name).name }
                airplanes = Airplane.all.filter { names.contains($0.name) }
            case "--scene": scenes = words.names("+").map { name in words.known(Scene.all.first { $0.name == name }, name) }
            case "--strength": strength = words.number(from: 0)
            case "--odd": oddSounds = words.names("+").map { name in words.known(OddSound.all.first { $0.name == name }, name).name }
            case "--wrong": wrongDetails = words.names("+").map { words.known(WrongDetail(rawValue: $0), $0) }
            case "--lop": leanOfPeakShare = words.number(from: 0)
            case "--no-motion-sensor": hasMotionSensor = false
            case "--looks": showsLooks = true
            case "--part": part = words.number(from: 0)
            case "--parts": parts = words.number(from: 1)
            case "--check": isCheck = true
            case "--help": print(Options.usage); exit(0)
            default: Words.fail("there is no option \(option)")
            }
        }
        if showsLooks && flights > 1 { Words.fail("--looks is for one flight: add --flights 1") }
        if strength != 1 && scenes.allSatisfy({ Scene.withoutStrength.contains($0.name) }) { Words.fail("--strength changes nothing in these flights") }
    }

    /// Fault and airplane of the i-th flight. No airplane: none of them can have this fault.
    func plan(_ i: Int) -> (fault: Fault, airplane: Airplane?) {
        let fault = faults[i % faults.count], able = airplanes.filter(fault.suits)
        return (fault, able.isEmpty ? nil : able[(first + i / faults.count) % able.count])
    }

    /// The options that fly only this flight again.
    func again(_ number: Int, _ fault: Fault, _ airplane: Airplane?) -> String {
        var words = ["--flights 1 --first \(number)"]
        if fault != .none { words.append("--faults \(fault.rawValue)") }
        if let airplane { words.append("--airplanes \"\(airplane.name)\"") }
        if !scenes.isEmpty { words.append("--scene " + scenes.map { $0.name }.joined(separator: "+")) }
        if strength != 1 { words.append("--strength \(strength)") }
        if !oddSounds.isEmpty { words.append("--odd " + oddSounds.joined(separator: "+")) }
        if !wrongDetails.isEmpty { words.append("--wrong " + wrongDetails.map { $0.rawValue }.joined(separator: "+")) }
        if leanOfPeakShare != 0.4 { words.append("--lop \(leanOfPeakShare)") }
        if !hasMotionSensor { words.append("--no-motion-sensor") }
        return words.joined(separator: " ")
    }
}

/// The words of the command line, one after the other. When one makes no sense, the program says so and ends.
private struct Words {
    private var rest: ArraySlice<String>, option = ""

    init(_ words: [String]) { rest = words[...] }

    mutating func next() -> String? {
        option = rest.popFirst() ?? ""
        return option.isEmpty ? nil : option
    }

    private mutating func value() -> String { known(rest.popFirst(), "value behind it") }

    mutating func number<T: LosslessStringConvertible & Comparable>(from least: T) -> T {
        let text = value()
        guard let v = T(text), v >= least else { Words.fail("\(option) needs a number from \(least) on, not \(text)") }
        return v
    }

    mutating func names(_ separator: Character) -> [String] {
        let names = value().split(separator: separator).map { $0.trimmingCharacters(in: .whitespaces) }
        return known(names.isEmpty ? nil : names, "name behind it")
    }

    func known<T>(_ found: T?, _ name: String) -> T {
        guard let found else { Words.fail("\(option): there is no \(name)") }
        return found
    }

    static func fail(_ why: String) -> Never {
        FileHandle.standardError.write(Data((why + ". --help shows all options and names.\n").utf8))
        exit(2)
    }
}
