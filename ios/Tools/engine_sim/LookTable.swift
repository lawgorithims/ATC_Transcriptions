import Foundation

/// Every look of one flight, and what happened between them (`--looks`). It goes to the error output, beside the line of the flight.
enum LookTable {
    private static let columns = [("time", 6), ("phase", 9), ("RPM", 6), ("true", 6), ("spread", 7), ("jumps", 6), ("between", 8), ("murk", 6),
                                  ("app", 11), ("what goes on", 0)]

    static func begin() { print(columns.map { $0.0 }) }

    static func row(_ heard: EngineFlightWatch.Heard, at time: Double, trueRPM: Double, _ stage: EngineFlightWatch.Stage, _ flight: Flight) {
        let look = heard.look
        var notes = flight.conditions
        if heard.isMoved { notes.append("the app knows that it was moved") }
        if let n = heard.notice { notes.append("\(n.isSure ? "NOTICE" : "HINT") \(n.kind.rawValue)") }
        print([format(time, 0), flight.leg.phase.rawValue, format(look.rpm, 0), format(trueRPM, 0), format(100 * look.spread, 2),
               format(look.unevenness, 1), format(look.between, 1), format(look.murk, 2), "\(stage)", notes.joined(separator: ", ")])
    }

    static func event(_ event: String, at time: Double) { print([format(time, 0), "- " + event]) }

    private static func format(_ x: Double, _ digits: Int) -> String { x.isFinite ? String(format: "%.\(digits)f", x) : "-" }

    private static func print(_ cells: [String]) {
        let line = zip(cells, columns).map { $0.padding(toLength: max($0.count, $1.1), withPad: " ", startingAt: 0) }.joined(separator: " ")
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
