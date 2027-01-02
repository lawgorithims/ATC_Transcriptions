import Foundation

// Flies simulated airplanes with the engine listener of this checkout, and prints a line of JSON for each flight. See README.md.

let options = Options(Array(CommandLine.arguments.dropFirst()))
if options.isCheck { exit(0) }

func fly(_ i: Int) -> AppRun.Result {
    let number = options.first + i, (fault, airplane) = options.plan(i)
    var result = AppRun.Result(flight: number, fault: fault, again: options.again(number, fault, airplane))
    func notFlown(_ why: String) -> AppRun.Result { result.notFlown = why; return result }
    guard let airplane else { return notFlown("none of the airplanes can have this fault") }
    result.airplane = airplane.name
    result.group = airplane.group
    guard let flight = Flight(number: number, airplane, fault, options) else { return notFlown("the scene does not fit this airplane or flight") }
    result.mission = flight.mission
    let spec = WrongDetail.entered(options.wrongDetails, for: flight.airplane, number: number)
    if !options.wrongDetails.isEmpty && spec == flight.airplane.spec { return notFlown("the wrong details are right for this airplane") }
    guard let run = AppRun(flight, number: number, spec, options, result) else { return notFlown("the app does not take these details") }
    run.fly()
    return run.result
}

setvbuf(stdout, nil, _IOLBF, 0)         // a process that is stopped has printed the flights before
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
for i in stride(from: options.part, to: options.flights, by: options.parts) {
    if options.showsLooks { LookTable.begin() }
    try autoreleasepool { print(String(decoding: try encoder.encode(fly(i)), as: UTF8.self)) }
}
