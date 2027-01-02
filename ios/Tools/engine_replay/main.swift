import Foundation

// Plays recordings from a test build of Obelisk through the engine listener of this checkout, and prints what the app
// made of each, what this code makes of it, and what the pilot noted. README.md says how to read it.

let usage = """
usage: replay.sh [options] <recording folder, folder of recordings, or zip file> ...
  --windows          every reading, not only one line for each tap; of a flight, every look at the sound
  --taps "both 5, left 14, both 23, right 32, both 41"
                     play it as a mag check with these taps, in seconds from the start of the sound
  --engine "cylinders 4, blades 2, gear 1, engines 1, mags 2"
                     correct what the pilot entered (gear: 0.412 or 2.43; mags: 1 with one electronic ignition, 0 with two)
"""

struct Options {
    var showsWindows = false, paths: [String] = []
    var taps: [(at: Double, position: MagCheckAssist.Position)] = []
    var engine: [String: Double] = [:]

    /// nil when they make no sense.
    init?(_ arguments: [String]) {
        var rest = arguments[...]
        while let a = rest.popFirst() {
            switch a {
            case "--windows": showsWindows = true
            case "--taps":
                for (name, at) in Options.pairs(rest.popFirst()) {
                    guard let p = MagCheckAssist.Position.allCases.first(where: { "\($0)" == name }), at >= taps.last?.at ?? 0 else { return nil }
                    taps.append((at, p))
                }
                if taps.isEmpty { return nil }
            case "--engine":
                engine = Dictionary(Options.pairs(rest.popFirst())) { $1 }
                guard !engine.isEmpty, Set(engine.keys).isSubset(of: ["cylinders", "blades", "gear", "engines", "mags"]),
                      [0, 1, 2].contains(engine["mags"] ?? 2) else { return nil }
            case _ where a.hasPrefix("--"): return nil
            default: paths.append(a)
            }
        }
        if paths.isEmpty { return nil }
    }

    /// "both 5, left 14"; empty when any of it is something else.
    private static func pairs(_ text: String?) -> [(String, Double)] {
        let parts = (text ?? "").split(separator: ",").map { $0.split(separator: " ").map(String.init) }
        let all = parts.compactMap { p in p.count == 2 ? Double(p[1]).map { (p[0].lowercased(), $0) } : nil }
        return all.count == parts.count ? all : []
    }

    func corrected(_ h: EngineRecording.Header) -> EngineRecording.Header {
        var h = h
        if let v = engine["cylinders"] { h.powerplant.cylinders = Int(exactly: v) ?? 0 }
        if let v = engine["blades"] { h.powerplant.propBlades = Int(exactly: v) ?? 0 }
        if let v = engine["gear"] { h.powerplant.gearRatio = v > 1 ? 1 / v : v }        // manuals print it both ways round
        if let v = engine["engines"] { h.powerplant.engineCount = Int(exactly: v) ?? 0 }
        if let v = engine["mags"] { h.powerplant.ignition = v == 2 ? .magnetos : v == 1 ? .oneElectronic : .electronic }
        if !taps.isEmpty { h.kind = .magCheck }
        return h
    }
}

guard let options = Options(Array(CommandLine.arguments.dropFirst())) else {
    print(usage)
    exit(2)
}

let work = FileManager.default.temporaryDirectory.appendingPathComponent("engine-replay-\(UUID().uuidString)", isDirectory: true)

/// Every folder with a log in it, at this place or below.
func recordings(at path: String) throws -> [URL] {
    var place = URL(fileURLWithPath: path)
    if place.pathExtension.lowercased() == "zip" {
        let out = work.appendingPathComponent("unzipped-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", place.path, out.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
        place = out
    }
    let all = FileManager.default.enumerator(at: place, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
    let logs = ([place.appendingPathComponent(EngineRecording.logName)] + all.filter { $0.lastPathComponent == EngineRecording.logName })
        .filter { FileManager.default.fileExists(atPath: $0.path) && !$0.path.contains("__MACOSX") }
    return Set(logs.map { $0.deletingLastPathComponent().standardizedFileURL }).sorted { $0.lastPathComponent < $1.lastPathComponent }
}

func text(_ v: Double?, _ digits: Int = 0) -> String { v.map { String(format: "%.\(digits)f", $0) } ?? "—" }
func text(_ v: Int?) -> String { v.map(String.init) ?? "—" }
func pad(_ s: String, _ width: Int) -> String { s.count >= width ? s : s + String(repeating: " ", count: width - s.count) }
func row(_ cells: [String], _ widths: [Int]) -> String { zip(cells, widths).map { pad($0, $1) }.joined(separator: " ") }
func middle(_ v: [Double]) -> Double? { v.isEmpty ? nil : v.sorted()[v.count / 2] }
func decibels(_ share: Double) -> String { share > 0 ? String(format: "%.1f", 20 * log10(share)) : "silent" }

/// From one tap to the next.
struct Visit {
    var name = "no tap", start = 0.0, windows: [EngineRecording.Event] = [], read: Int?
}

func visits(_ log: [EngineRecording.Event]) -> [Visit] {
    var all = [Visit()]
    for e in log {
        switch e.event {
        case .tap: all.append(Visit(name: e.position?.uppercased() ?? "?", start: e.t))
        case .startOver: all.append(Visit(name: "started over", start: e.t))
        case .window: all[all.count - 1].windows.append(e)
        case .state:
            let i = ["both": 0, "left": 1, "right": 2][e.position ?? ""]
            if e.isRead == true, let i, let r = e.readings, r.indices.contains(i) { all[all.count - 1].read = r[i] }
        default: break
        }
    }
    return all.filter { !$0.windows.isEmpty }
}

/// The loudest sample and the average level of the sound file, as shares of full scale, and how many samples are at full scale.
func level(_ sound: URL) -> (peak: Double, average: Double, full: Int)? {
    guard let data = try? Data(contentsOf: sound, options: .mappedIfSafe), data.count > EngineRecording.soundHeaderBytes else { return nil }
    var peak = 0, sum = 0.0, full = 0, n = 0
    data.dropFirst(EngineRecording.soundHeaderBytes).withUnsafeBytes { bytes in
        for i in stride(from: 0, to: bytes.count - 1, by: 2) {
            let v = Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: Int16.self)))
            peak = max(peak, abs(v)); sum += Double(v * v); n += 1
            if abs(v) >= 32_734 { full += 1 }
        }
    }
    return n == 0 ? nil : (Double(peak) / 32_768, (sum / Double(n)).squareRoot() / 32_768, full)
}

func table(_ title: String, _ log: [EngineRecording.Event]) {
    let widths = [13, 8, 8, 8, 8, 8, 11, 9, 8]
    print("  \(title)")
    print("  " + row(["tapped", "at", "windows", "read", "RPM", "+/-", "confidence", "between", "clipped"], widths))
    for v in visits(log) {
        // The last windows of a visit: the engine has settled.
        let rpm = v.windows.compactMap(\.rpm), settled = Array(rpm.suffix(max(4, rpm.count / 2))), m = middle(settled)
        let spread = m.flatMap { m in middle(settled.map { abs($0 - m) }).map { 1.48 * $0 } }
        print("  " + row([v.name, text(v.start, 1), "\(v.windows.count)", text(v.read), text(m), text(spread, 1), text(middle(v.windows.compactMap(\.confidence)), 2),
                           text(middle(v.windows.compactMap(\.between)), 1), "\(v.windows.filter { $0.clipped == true }.count)"], widths))
    }
}

/// What was found, without the numbers in it: they are never twice the same. Not how the check ended, because a recording that begins a little
/// later can be over before the last BOTH is confirmed.
func kinds(_ s: MagCheckAssist.Summary) -> [String] {
    let found = s.findings.map { f -> String in
        switch f {
        case .dropExceeds(let p, _): return "drop on \(p)"
        case .differenceExceeds: return "difference"
        case .noDrop(let p): return "no drop on \(p)"
        case .rougherOn(let p, _): return "\(p) rougher"
        case .bothRougher: return "both rougher"
        }
    }
    if case .differs = s.closing { return found + ["differs"] }
    return found
}

/// How far each number of the result is from its limit, and by how much it changes when the listener looks at other moments:
/// iOS decides when the app gets to run, so no limit can be set finer than that.
@MainActor
func margins(_ o: EngineReplay.Outcome, _ others: [EngineReplay.Outcome]) {
    guard let s = o.summary, let c = o.comb else { return }
    let all = [o] + others
    func line(_ name: String, _ limit: String, _ digits: Int, _ value: (EngineReplay.Outcome) -> Double?) {
        let v = all.compactMap(value).filter(\.isFinite)
        guard let own = value(o), own.isFinite, let low = v.min(), let high = v.max() else { return print("  \(pad(name, 12)) —") }
        print("  \(pad(name, 12)) \(pad(text(own, digits), 7)) at other moments \(text(low, digits)) to \(text(high, digits)), \(limit)")
    }
    let least = MagCheckAssist.judgesNoDrop(s.engine) ? text(MagCheckAssist.minDrop(s.engine)) : nil
    let drops = s.limits.map { "limits \(least ?? "—") and \(text($0.maxDropRPM))" } ?? (least.map { "limit \($0), the most is in the POH" } ?? "not judged: electronic ignition")
    line("LEFT drop", drops, 0) { $0.summary?.left.drop }
    line("RIGHT drop", drops, 0) { $0.summary?.right.drop }
    line("difference", s.limits.map { "limit \(text($0.maxDifferenceRPM))" } ?? "the limit is in the POH", 0) { $0.summary?.difference }
    let rough = !MagCheckAssist.comparesSound(s.engine) ? "not judged on a twin" : c.isBothRougher ? "limit \(MagCheckAssist.bothRiseDB) dB against BOTH alone" : "limit \(MagCheckAssist.roughnessRiseDB) dB"
    line("LEFT rise", rough, 1) { $0.comb?.riseDB[1] }
    line("RIGHT rise", rough, 1) { $0.comb?.riseDB[2] }
    let same = others.filter { $0.summary.map(kinds) == kinds(s) }.count
    print("  \(same) of \(others.count) other moments give the same findings.")
}

func notes(_ r: EngineRecording) {
    let n = r.notes, both = r.askedBoth
    guard !n.isEmpty else { return print("  no notes") }
    let tach = both.map { b in n.tachAgrees.map { "tach agrees with \(b) on BOTH: \($0 ? "yes" : "NO, it showed \(text(n.tachBoth))")" } }
        ?? n.tachAgrees.map { "the app followed the tach: \($0 ? "yes" : "NO")" }
    let said = [tach,
                n.engine.map { "engine: \($0.rawValue)" }, n.place.map { "device: \($0.rawValue)" }, n.switchFollowed.map { "switch followed every tap: \($0.rawValue)" },
                n.rough.map { "felt rough: \($0.rawValue)" }, n.text.isEmpty ? nil : n.text].compactMap { $0 }
    print("  notes: " + said.joined(separator: ". "))
}

func about(_ h: EngineRecording.Header) {
    print("  \(h.callsign.isEmpty ? h.type : h.callsign): \(h.powerplant.engineCount == 2 ? "2 engines, each " : "")\(h.powerplant.cylinders) cylinders, "
          + "\(h.powerplant.propBlades) blades, gear ratio \(text(h.powerplant.gearRatio, 3)), \(h.powerplant.ignition.rawValue)"
          + h.about.sorted { $0.key < $1.key }.map { ", \($0.key): \($0.value)" }.joined())
    print("  \(h.app) on \(h.device)")
}

/// A flight has no sound: its numbers go to the watch again.
@MainActor
func flight(_ folder: URL, _ r: EngineRecording, _ log: [EngineRecording.Event]) throws {
    let h = options.corrected(r.header)
    guard h.powerplant.isValid else { throw EngineReplay.Problem.engineOutOfRange(h.powerplant.problems()) }
    print("== \(folder.lastPathComponent)")
    about(h)
    if !options.taps.isEmpty { print("  A flight has no sound, so it cannot be played as a mag check.") }
    if (h.powerplant.cylinders, h.powerplant.gearRatio) != (r.header.powerplant.cylinders, r.header.powerplant.gearRatio) {
        print("  RPM and the tones were measured in the air with the details that the pilot had entered, so this does not show what the app would have noticed with these.")
    }
    guard let f = EngineReplay.fly(log, h.powerplant) else { return print("  This engine is not watched in flight.\n") }
    let heard = f.looks.filter(\.isHeard), last = f.looks.last?.time ?? 0
    print("  \(f.looks.count) looks at the sound in \(text(last / 60)) minutes, engine heard in \(heard.count), device moved \(log.filter { $0.isMoved == true }.count) times")
    notes(r)
    func line(_ at: Double, _ kind: EngineNotice.Kind, _ isSure: Bool) -> String { "    \(pad(text(at / 60, 1), 6)) min  \(pad(kind.rawValue, 14)) \(isSure ? "told in flight" : "for the list")" }
    let was = f.before.map { line($0.at, $0.kind, $0.isSure) }, now = f.after.map { line($0.time, $0.kind, $0.isSure) }
    print("  noticed in the app:" + (was.isEmpty ? " nothing" : "\n" + was.joined(separator: "\n")))
    print("  noticed by this code:" + (f.isSame ? " the same" : now.isEmpty ? " nothing" : "\n" + now.joined(separator: "\n")))
    if options.showsWindows {
        let widths = [9, 9, 9, 9, 9]
        print("\n  " + row(["min", "RPM", "level", "between", "jumps"], widths))
        for l in f.looks {
            print("  " + row([text(l.time / 60, 1)] + (l.isHeard ? [text(l.rpm), text(l.levelDB, 1), text(l.between, 1), text(l.unevenness, 1)] : ["not heard"]), widths))
        }
    }
    print("")
}

@MainActor
func report(_ folder: URL) throws {
    guard let r = EngineRecording(folder), let log = EngineRecording.readLog(folder) else { throw EngineReplay.Problem.notARecording(folder) }
    if r.header.kind == .flight { return try flight(folder, r, log.events) }
    let sound = folder.appendingPathComponent(EngineRecording.soundName), played = try ReplaySound(sound), h = options.corrected(r.header)
    guard h.powerplant.isValid else { throw EngineReplay.Problem.engineOutOfRange(h.powerplant.problems()) }
    let steps = options.taps.isEmpty ? EngineReplay.steps(log.events, rate: h.rate) : EngineReplay.steps(taps: options.taps, in: played)
    func play(_ late: Int) -> EngineReplay.Outcome {
        EngineReplay.play(played, h, EngineReplay.late(steps, by: late), before: log.events, keepsListening: options.taps.isEmpty,
                          scratch: work.appendingPathComponent("played", isDirectory: true))
    }
    let o = play(0), others = o.summary == nil ? [] : [400, 800, 1_200, 1_600].map(play), isAsItWas = options.taps.isEmpty && options.engine.isEmpty

    print("== \(folder.lastPathComponent)")
    about(h)
    print("  " + h.microphone.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
    if let l = level(sound) {
        print("  \(text(r.seconds, 1)) s at \(h.rate) a second, loudest \(decibels(l.peak)) dBFS, average \(decibels(l.average)) dBFS, \(l.full) samples at full scale")
    }
    if let q = r.quality { print("  \(q.windows) readings, too loud in \(q.tooLoud), engine heard in \(q.heard): \(q.verdict)") } else { print("  the app was ended in the middle of it") }
    notes(r)
    for e in o.before where [.lost, .gap, .end, .device].contains(e.event) {
        let what = [e.samples.map { "\($0) samples \(e.event == .gap ? "never came" : "lost")" }, e.why, e.blocks.map { "blocks of \($0[0]) to \($0[1])" },
                    e.battery.map { "battery \($0)%" }, e.heat.map { "heat \($0)" }].compactMap { $0 }
        print("  \(text(e.t, 1)) s: \(what.joined(separator: ", "))")
    }
    let windows = o.windows(o.before).count, areSame = o.same == windows && o.windows(o.after).count == windows
    table("in the app", o.before)
    // A changed rule can take another reading from the same windows.
    if isAsItWas && areSame && visits(o.before).map(\.read) == visits(o.after).map(\.read) {
        print("  This code reads all \(windows) windows the same.")
    } else {
        if isAsItWas { print("  This code reads \(o.same) of \(windows) windows the same" + (areSame ? ", but it takes other readings from them." : ".")) }
        table(isAsItWas ? "this code" : "this code, with other taps or engine details", o.after)
    }
    func line(_ r: EngineRecording.Event?) -> String {
        guard let r else { return "no result" }
        func drop(_ v: [Int]?) -> String { v.map { "\($0[0]) to \($0[1]), drop \($0[0] - $0[1])" } ?? "—" }
        return "\(r.verdict ?? "?") (LEFT \(drop(r.left)); RIGHT \(drop(r.right)); closing \(r.closing ?? "?"); findings: \((r.findings ?? []).isEmpty ? "none" : (r.findings ?? []).joined(separator: ", ")))"
    }
    let was = o.result(o.before), now = o.result(o.after)
    if was != nil || now != nil { print("  result in the app:   \(line(was))\n  result of this code: \(line(now))") }
    margins(o, others)
    if options.showsWindows { everyWindow(o) }
    print("")
}

@MainActor
func everyWindow(_ o: EngineReplay.Outcome) {
    let widths = [9, 9, 11, 9, 9, 9, 8], after = o.windows(o.after)
    print("\n  " + row(["at", "RPM", "confidence", "between", "floor", "firing", "clipped"], widths) + "  | this code")
    func cells(_ e: EngineRecording.Event) -> String {
        row([text(e.t, 2), text(e.rpm, 1), text(e.confidence, 2), text(e.between, 1), text(e.floor, 1), text(e.fire, 1), e.clipped == true ? "yes" : ""], widths)
    }
    let before = o.windows(o.before)
    for i in 0..<max(before.count, after.count) {
        let a = i < before.count ? before[i] : nil, b = i < after.count ? after[i] : nil
        let isSame = a.flatMap { a in b.map { EngineReplay.isSame(a, $0) } } ?? false
        print("  " + (a.map(cells) ?? row([""], [64])) + "  | " + (isSame ? "same" : b.map(cells) ?? "none"))
    }
}

var failures = 0
for path in options.paths {
    do {
        let all = try recordings(at: path)
        if all.isEmpty { print("No recording in \(path)"); failures += 1 }
        for folder in all {
            do { try MainActor.assumeIsolated { try report(folder) } } catch { print("== \(folder.lastPathComponent)\n  cannot be played: \(error)\n"); failures += 1 }
        }
    } catch { print("\(path) cannot be opened: \(error)"); failures += 1 }
}
try? FileManager.default.removeItem(at: work)       // the unzipped recordings, and the replay's own
exit(failures == 0 ? 0 : 1)
