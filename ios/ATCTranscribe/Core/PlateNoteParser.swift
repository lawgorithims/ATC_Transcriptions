import Foundation

/// Reads the plate's NOTES for the things that change the numbers.
///
/// Three of the adjustments a pilot has to apply by hand are printed as prose in the notes box, not as
/// rows in the table: the penalty for a remote altimeter setting, the temperature window outside which
/// Baro-VNAV is not authorised, and the night restrictions. All three are PARSED rather than assumed —
/// the temperature limit in particular is computed per procedure by the FAA and differs plate to plate,
/// so a hardcoded −15 °C would be quietly wrong wherever the chart says otherwise.
///
/// Notes wrap freely across the box, so matching runs over the page's text joined into one string. That
/// is safe here because each pattern is anchored on a long, specific phrase the FAA uses verbatim.
enum PlateNoteParser {

    /// Cap on rows joined for note matching (rule 2).
    static let maxRows = 400
    /// Cap on the notes of one plate: four single ones, six conditional limits and eight night restrictions (rule 2).
    static let maxNotes = 18

    static func notes(words: [PlateWord]) -> [PlateNote] {
        let rows = PlateText.rows(words, tolerance: PlateMinimaParser.rowTolerance)
        var joined = ""
        for row in rows.prefix(maxRows) { joined += PlateText.line(row) + " " }   // bounded (rule 2)
        return notes(inText: joined)
    }

    /// Pure over the joined page text — the unit under test.
    static func notes(inText raw: String) -> [PlateNote] {
        let text = cleaned(raw)
        var out: [PlateNote] = []
        if let n = altimeterPenalty(text) { out.append(n) }
        if let n = inoperativeNote(text) { out.append(n) }
        if let n = baroVNAVAltimeterLimit(text) { out.append(n) }
        if let n = baroVNAVTemperature(text) { out.append(n) }
        // `When VGSI inop, procedure NA at night` is one sentence: the night part is not shown again without its condition.
        let conditional = conditionalLimits(text)
        out.append(contentsOf: conditional)
        out.append(contentsOf: nightRestrictions(conditional.reduce(text) { $0.replacingOccurrences(of: $1.text, with: " ") }))
        return out
    }

    /// The page's text with one form for each dash, for a missing space and for `N/A`, which a few plates print for `NA`.
    static func cleaned(_ raw: String) -> String {
        withSpacesPutBack(raw)
            .replacingOccurrences(of: "\u{2010}", with: "-")
            .replacingOccurrences(of: "\u{2013}", with: "-")
            .replacingOccurrences(of: "\u{2212}", with: "-")      // MINUS SIGN — the FAA typesets −15°C with it
            .replacingOccurrences(of: #"\bN/A\b"#, with: "NA", options: .regularExpression)
            .replacingOccurrences(of: "  ", with: " ")
    }

    /// iOS 27 can leave out the space between two words of a note, most often after a digit: `4increase all MDAs 60
    /// feet`, `1 8LPV all Cats visibility`. A line named that way would go unseen, and with it what the note does to it.
    static func withSpacesPutBack(_ raw: String) -> String {
        let word = "LPV|LNAV|VNAV|LP|GLS|Cats?|Circling|S-|all|and|visibilit|DAs?|MDAs?|feet|increase|SM|miles?"
        let joints = [#"(\d)("# + word + ")",
                      #"\b(increase|visibility|feet|and|all|received|DAs?|MDAs?|Cats|below|above|to)([-\x{2010}\x{2013}\x{2212}]?\d)"#,
                      #"([a-z]{2})([A-Z]{2}|Circling|Baro-VNAV|Cats? )"#,
                      #"\b(NA)(when|during|if|unless|at)\b"#]
        return joints.reduce(raw) { $0.replacingOccurrences(of: $1, with: "$1 $2", options: .regularExpression) }
    }

    // MARK: notes that are printed and were not read

    /// The page's text can come back with another box read into the middle of a note, or with its spaces gone, and the
    /// note then matches nothing. The words that open it are still there, and what it says is not known: that is told.
    static func unread(inText raw: String, notes: [PlateNote], hasBaroVNAV: Bool) -> [String] {
        let flat = raw.filter { !$0.isWhitespace }.lowercased()
        var out: [String] = []
        if hasBaroVNAV, flat.contains("uncomp"), !readsWholeTemperatureLimit(notes, in: raw) {
            out.append("The temperature limits for LNAV/VNAV could not all be read. Use the plate.")
        }
        let altimeterRead = notes.contains { !isInoperativeNote($0) && !isBaroVNAVLimit($0) && AltimeterRule($0.text) != nil }
        if !altimeterRead, flat.contains("settingnotreceived") || AltimeterRule.isPrinted(in: raw) {
            out.append("The note for when the local altimeter setting is not received could not be read. Use the plate.")
        }
        let text = cleaned(raw)
        if hasUnreadLimit(text) {
            out.append("A condition under which part of this approach is NA could not be read. Use the plate.")
        }
        if nightRestrictions(text).isEmpty, firstMatch(nightPattern(reach: 140), in: text) != nil {
            out.append("A note about this approach at night could not be read. Use the plate.")
        }
        return out
    }

    /// Both ends were read, or the sentence stops after the first one.
    private static func readsWholeTemperatureLimit(_ notes: [PlateNote], in text: String) -> Bool {
        for n in notes.prefix(maxNotes) {        // bounded (rule 2)
            guard case .baroVNAVTemperatureLimit(_, let maxC) = n.effect else { continue }
            if maxC != nil { return true }
            let stop = NSRegularExpression.escapedPattern(for: n.text) + #"\s*(?:\(\s*[-\x{2010}\x{2013}\x{2212}]?\d{1,3}\s*°?\s*F\s*\))?\s*\."#
            return firstMatch(stop, in: text.replacingOccurrences(of: "\u{2212}", with: "-")
                .replacingOccurrences(of: "\u{2010}", with: "-").replacingOccurrences(of: "\u{2013}", with: "-")
                .replacingOccurrences(of: "  ", with: " ")) != nil
        }
        return false
    }

    // MARK: altimeter

    /// `When local altimeter setting not received, use Providence altimeter setting and increase all
    /// MDA 80 feet.` The solver re-reads `text` with `AltimeterRule`, because one figure cannot carry the
    /// separate DA and MDA increases most plates print. A note the rule cannot reduce to a plain increase is
    /// kept as an advisory, so the panel can ask for it and then say to use the plate.
    static func altimeterPenalty(_ text: String) -> PlateNote? {
        guard let sentence = AltimeterRule.excerpt(text), let rule = AltimeterRule(sentence) else { return nil }
        let adds = rule.changes.compactMap { change -> Int? in
            if case .add(let feet) = change.amount { return feet } else { return nil }
        }
        guard let largest = adds.max(), adds.count == rule.changes.count else {
            return PlateNote(text: sentence, effect: .advisory)
        }
        return PlateNote(text: sentence, effect: .altimeterPenalty(addFt: largest, source: rule.source))
    }

    // MARK: inoperative components

    /// The plate's own words about inoperative lights. The FAA table yields to them, and their fractions do
    /// not survive text extraction, so they are shown, never computed. `VGSI inop` is about night circling.
    static func inoperativeNote(_ text: String) -> PlateNote? {
        guard let at = text.range(of: inoperativePattern, options: .regularExpression) else { return nil }
        return PlateNote(text: MinimaNoteText.excerpt(text, from: at.lowerBound), effect: .advisory)
    }

    static func isInoperativeNote(_ note: PlateNote) -> Bool {
        note.effect == .advisory
            && note.text.range(of: inoperativePattern, options: .regularExpression)?.lowerBound == note.text.startIndex
    }
    static func isBaroVNAVLimit(_ note: PlateNote) -> Bool { note.effect == .advisory && note.text.hasPrefix("Baro") }

    static let inoperativePattern = #"(?i)(?:\b(?:for|when)\s+)?(?:\b(?:ALS|ALSF(?:-\d)?|SSALR|MALSR|MALSF|MALS|SSALF|SSALS|SALS|ODALS|TDZL|RCLS|TDZ/CL|HIRL|RVR|approach\s+lights?)\s+)?(?<!VGSI\s)(?<!PAPI\s)(?<!VASI\s)\binop"#

    /// Could this inoperative note concern `kind`? Only a sentence that names other lines, and not this one,
    /// says no. A sentence that names none is taken to mean every line.
    ///
    /// The excerpt runs on into the notes that follow, so the inoperative sentence is judged on its own first.
    /// `For inop ALS, increase Cat C visibility to 2 SM. Circling NA south of Rwy 6.` is about every line.
    static func inoperativeNote(_ text: String, mayConcern kind: PlateMinima.Kind) -> Bool {
        if isScrambled(text) { return true }
        let parts = MinimaNoteText.split(text, on: #"(?i)\binop"#)
        for part in parts.dropFirst().prefix(12) {                // bounded (rule 2)
            let sentence = MinimaNoteText.split(part, on: #"\.\s|;"#).first ?? part
            if MinimaNoteText.lines(in: sentence).isEmpty { return true }
            let named = MinimaNoteText.lines(in: part)
            if named.contains(where: { $0.covers(kind) }) { return true }
        }
        return parts.count < 2
    }

    /// Has the name of a line been lost from this note? `increase A 4 1 SM, and LNAV` has a figure where the name goes, and
    /// `RVR 4000 A COLUM and hold. Cats C and D visibility` has categories with no line.
    private static func isScrambled(_ text: String) -> Bool {
        let own = MinimaNoteText.split(text, on: #"(?i)\b(?:VDP|DME/DME|uncomp\w*|When local|Procedure NA)\b"#).first ?? text
        return own.range(of: #"(?i:\binop\b[^.;]{0,40}?\bincrease)\s+(?:A\d?\s+)?(?:\d+\s+){0,3}(?:SM|miles?)\b|(?:\bRVR \d{4}|\bSM|\bmiles?)\b(?:(?!\bCat|"#
                         + MinimaNoteText.linePattern + #")[^.;]){1,60}\.\s+Cats?\s+[A-E]\b"#,
                         options: .regularExpression) != nil
    }

    /// `Baro-VNAV and VDP NA when using Platteville altimeter setting.` Also printed `Baro/VNAV`, `Baro VNAV` and `alitmeter`.
    /// Small digits of the next line, and a line of the missed-approach box, can be read in between any two words.
    static func baroVNAVAltimeterLimit(_ text: String) -> PlateNote? {
        let between = #"(?:(?!\b(?:NA|VDP|uncomp\w*|increase)\b|Baro)[^;]){0,70}?"#
        let pattern = #"(?:Baro\s?[-/]?\s*VNAV\b|(?<!/)(?<!/ )\bVNAV\s+and\s+(?=VDP\s+NA\s+when))"# + between + #"(?:\bNA\s+and\b"# + between + #")?(?:\bVDP\b"# + between + #")?(?<![A-Za-z])NA\b"#
            + #"(?:(?:\s+(?:[1-8A]|NA))*\s+with|"# + between + #"\bwhen\b"# + between + #"\busing)\s+"#
            + #"(?:(?!\b(?:[Ww]hen|For|increase|received)\b)[^;]){2,160}?(?:(?i:"# + PrintedWord.altimeter + #")(?:(?:\s+[1-8A])*\s+setting)?|setting)\b"#
        guard let m = firstMatch(pattern, in: text), let sentence = m.first else { return nil }
        // The missed-approach box can part `Baro-` from its `VNAV`.
        return PlateNote(text: (sentence.hasPrefix("Baro") ? "" : "Baro-") + sentence + ".", effect: .advisory)
    }

    // MARK: Baro-VNAV temperature window

    /// `For uncompensated Baro-VNAV systems, LNAV/VNAV NA below -15°C (5°F) or above 47°C (117°F).`
    ///
    /// This is item 24. The limit is a real airworthiness restriction on the *aircraft's* uncompensated
    /// Baro-VNAV, not on the procedure, and it exists because a cold day makes the true altitude of a
    /// barometric path lower than the indicated one — exactly the direction that matters near the ground.
    static func baroVNAVTemperature(_ text: String) -> PlateNote? {
        let pattern = #"(?i)(?:uncompensated\s+)?Baro-?VNAV[^.]{0,80}?NA\s+below\s*(-?\d{1,2})\s*°?\s*C(?:[^.]{0,60}?above\s*(\d{1,2})\s*°?\s*C)?"#
        if let m = firstMatch(pattern, in: text), m.count >= 2, let lo = Int(m[1]) {
            let hi = m.count >= 3 ? Int(m[2]) : nil
            return PlateNote(text: m[0].trimmingCharacters(in: .whitespaces),
                             effect: .baroVNAVTemperatureLimit(minC: lo, maxC: hi))
        }
        // Some plates word it the other way round: "LNAV/VNAV NA below -20°C (-4°F)."
        let alt = #"(?i)LNAV/\s?VNAV\s+NA\s+below\s*(-?\d{1,2})\s*°?\s*C"#
        if let m = firstMatch(alt, in: text), m.count >= 2, let lo = Int(m[1]) {
            return PlateNote(text: m[0].trimmingCharacters(in: .whitespaces),
                             effect: .baroVNAVTemperatureLimit(minC: lo, maxC: nil))
        }
        return nil
    }

    // MARK: night

    /// Small digits of the next line, or a few words of the missed-approach box, can be read in after `NA`:
    /// `Procedure NA and hold. at night.` The words between are never a restriction of their own.
    private static func nightPattern(reach: Int) -> String {
        #"(?i)\b(Circling|Procedure|Straight-in)\s+NA\s+(?:(?!\b(?:NA|when|if|for|during|except|Rwys?|Circling|Procedure|Straight-in)\b)[^;]){0,"#
            + "\(reach)" + #"}?\bat\s+night(\s+(?:to|for)\s+[A-Za-z0-9 ,]{1,40})?"#
    }

    static func nightRestrictions(_ text: String) -> [PlateNote] {
        guard let re = try? NSRegularExpression(pattern: nightPattern(reach: 40)) else { return [] }
        let ns = text as NSString
        var out: [PlateNote] = []
        var seen = Set<String>()
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).prefix(8) {
            let to = m.range(at: 2)
            let s = (ns.substring(with: m.range(at: 1)) + " NA at night" + (to.location == NSNotFound ? "" : ns.substring(with: to)))
                .trimmingCharacters(in: .whitespaces)
            guard seen.insert(s.uppercased()).inserted else { continue }
            out.append(PlateNote(text: s, effect: .nightRestriction(s)))
        }
        return out
    }

    // MARK: NA under a condition

    /// `Procedure NA when control tower closed.` `When vessels taller than 144 feet present, LPV and LNAV/VNAV NA.`
    /// `LNAV and Circling minimums NA when using Hill City altimeter setting.`
    ///
    /// The app cannot know whether the condition holds, so the sentence is shown as printed on the lines it names. The
    /// limits on Baro-VNAV and the VDP, and the altimeter note, have readers of their own.
    static func conditionalLimits(_ text: String) -> [PlateNote] {
        let ns = text as NSString
        var out: [PlateNote] = [], end = 0
        for r in MinimaNoteText.ranges(of: ConditionalLimit.pattern, in: text) {      // bounded by `ranges` (rule 2)
            guard r.location >= end, out.count < ConditionalLimit.most else { continue }
            let s = ConditionalLimit.sentence(ns.substring(from: r.location), atLeast: r.length)
            end = r.location + (s as NSString).length
            guard !out.contains(where: { $0.text == s }) else { continue }
            out.append(PlateNote(text: s, effect: .conditionalLimit))
        }
        return out
    }

    /// Is a line of minimums, or the procedure, NA under a condition that was not read? The words before `NA` are gone or
    /// broken, so what is limited is not known.
    static func hasUnreadLimit(_ text: String) -> Bool {
        let ns = text as NSString
        let read = MinimaNoteText.ranges(of: ConditionalLimit.pattern, in: text)
        for r in MinimaNoteText.ranges(of: ConditionalLimit.anyNA, in: text) {        // bounded by `ranges` (rule 2)
            if read.contains(where: { NSIntersectionRange($0, r).length > 0 }) { continue }
            let from = max(0, r.location - 70)
            let words = ns.substring(with: NSRange(location: from, length: r.location - from))
            let before = MinimaNoteText.split(words, on: #"\.\s"#).last ?? words
            guard before.range(of: ConditionalLimit.ownReader, options: .regularExpression) == nil else { continue }
            // The plan view says `NA when R-6903 active` beside a transition. That is no limit on the minimums.
            if ns.substring(from: r.location).prefix(16).contains("using")
                || before.range(of: ConditionalLimit.aboutMinimums, options: .regularExpression) != nil { return true }
        }
        return false
    }

    // MARK: helper

    /// Capture groups of the first match, index 0 being the whole match. Empty groups become "".
    static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var out: [String] = []
        for i in 0..<m.numberOfRanges {                           // bounded by the pattern (rule 2)
            let r = m.range(at: i)
            out.append(r.location == NSNotFound ? "" : ns.substring(with: r))
        }
        return out
    }
}

/// Words the altimeter notes turn on, as plates print them. Cycle 2613 has `recieved`, `recevied`, `alitmeter`, `alimeter`,
/// `altimiter`, `incease`, `increse` and `Procedue`. A note must not go unread for its spelling.
enum PrintedWord {
    static let received = "rec(?!omm)[a-z]{4,6}"
    static let altimeter = "al?[ti]{1,4}m[ei]ter"
    static let increase = "inc[rea]{2,3}se"
    /// `procedure NA`, `procedure not authorized`. A small digit of the next line can land before either word.
    static let procedureNA = #"pro[cd]e[a-z]{2,5}\s+(?:[1-8]\s+){0,2}(?:NA\b|not\s+auth[a-z]+)(?!\s+(?:at\s+night|for\s|when\s))"#
}

/// `<line or procedure> NA when <condition>` and `When <condition>, <line or procedure> NA`.
enum ConditionalLimit {
    /// Cap on the sentences kept for one plate (rule 2).
    static let most = 6

    private static let line = "(?:" + MinimaNoteText.linePattern + #"|\b[Ss]traight-[Ii]n)(?:\s?\d{1,2}[LRC]?)?\s?[*#]*(?:\s+NA\s+for(?=\s+Cat))?"#
        + #"(?:\s+(?:to\s+)?Rwys?\s+\d[\dLRC, and]*|\s+(?:all\s+)?Cats?(?:\s+[A-E])?(?:(?:\s*[/,]\s*|\s+and\s+)[A-E]\b)*)?(?:\s+(?i:procedures?|minimums|minima))?"#
    /// `Baro-VNAV` is also printed `Baro VNAV` and `Baro/VNAV`, and is not a line. `not received, procedure NA, except for
    /// operators with …` belongs to the altimeter note.
    private static let subject = #"(?<!Baro[-/ ])(?<!Baro- )(?<!uncompensated )(?:"# + line + #"(?:\s*(?:,\s*and\b|,|/|\band\b|\bor\b)\s*"# + line
        + #")*|(?<!received )(?<!received, )\b(?i:procedures?))"#
    /// What can be read in between two words: small digits, the symbols beside the notes, the low-temperature box.
    private static let loose = #"(?:\s+(?:[1-9]|A\d?|T|-\d{1,2}°C|MALSR?|MALSF|SSALR|ALSF-\d|ODALS))*"#
    private static let na = loose + #"\s+(?:NA|not\s+auth[a-z]*)\b"#
    /// `if not received` belongs to the altimeter note.
    private static let when = loose + #",?\s+(?:when|if|unless|except|while|during|until)\b(?!\s+(?:local\b|not\s+(?:rec|avail)))"#

    static let pattern = "(?:" + subject + na + when
        + #"|\b(?:When|If)\s+(?:(?!\b(?i:when|if|uncomp\w*|"# + PrintedWord.received + #"|increase|For)\b)[^.;]){3,120}?,"#
        + loose + #"\s*"# + subject + na + ")"

    /// `NA when`, whatever stands before it, and `procedure NA FD or AP required during`, where a line of another note came between.
    static let anyNA = "(?:(?:NA|not\\s+auth[a-z]*)" + when + #"|(?<=[Pp]rocedure )NA\s+(?!for\b|at\b)[^.;]{1,60}?\b(?:when|during|unless)\b)"#
    /// Before `NA`, the words of a limit that is no line of minimums or is read elsewhere.
    static let ownReader = #"(?i)baro|VDP|HUD|\bAP\b|\bFD\b|autopilot|helicopter|transition|hold|entry|route|arrival|simultaneous\s+app|\($|received,?(?:\s+\S+)?\s+procedure\s*$"#
    static let aboutMinimums = #"(?i)\bprocedure|\bminim|\bLPV\b|\bLNAV\b|\bLP\b|\bILS\b|\bLOC\b|\bcircling\b"#

    private static let broken = #"(?:\s+(?:and|to|\d+|A\d?))*\s+(?:direct|hold|[Cc]limb\w*|MISSED|For inop|SM NA)\b"#

    /// To the full stop, `St.` and the like aside. A sentence with no end in reach is cut, and shows it.
    static func sentence(_ text: String, atLeast least: Int) -> String {
        let reach = String(text.prefix(max(least, 220)))
        let ns = reach as NSString
        let stop = MinimaNoteText.ranges(of: #"(?<!\b(?:St|Mt|Ft))\.(?=\s|$|[A-Z][a-z])"#, in: reach).first { $0.location >= least }
        // The missed approach or the next note, read in where the condition should be: the condition is not known.
        if let junk = MinimaNoteText.ranges(of: broken, in: reach).first(where: { $0.location + $0.length > least }),
           junk.location < stop?.location ?? ns.length {
            return ns.substring(to: max(junk.location, least)).trimmingCharacters(in: .whitespaces) + AltimeterRule.cutMark
        }
        if let stop { return ns.substring(to: stop.location) + "." }
        return reach.trimmingCharacters(in: .whitespaces) + AltimeterRule.cutMark
    }

    /// A sentence that names no line is about all of them.
    static func concerns(_ text: String, _ kind: PlateMinima.Kind) -> Bool {
        let named = MinimaNoteText.lines(in: text)
        let straightIn = text.range(of: "straight-in", options: .caseInsensitive) != nil
        if straightIn, kind != .circling { return true }
        return (named.isEmpty && !straightIn) || named.contains { $0.covers(kind) }
    }
}

/// Splits a plate note into the lines of minima it names.
enum MinimaNoteText {

    /// A line of minima as notes name it. Runway numbers and categories are not kept: the panel withholds a
    /// figure for the whole line rather than trust a category list that text extraction may have cut.
    enum Line: Equatable {
        case kinds([PlateMinima.Kind])
        /// `S-4`: the straight-in line of a VOR, NDB or localizer plate.
        case straightIn

        func covers(_ kind: PlateMinima.Kind) -> Bool {
            switch self {
            case .kinds(let k): return k.contains(kind)
            case .straightIn: return kind != .circling && kind != .sidestep
            }
        }
    }

    static let linePattern = #"LNAV\s?/\s?VNAV|(?<!Baro-)(?<!BARO-)\bVNAV|\bLPV|\bLNAV|\bLP\b|\bGLS\b|\bRNP\s?\d\.\d+|\bS-?\s?ILS|\bILS(?=\s+(?:all\s+|Cat|DA))|\bS-?\s?(?:LOC|LDA|SDF)|\bLOC(?=\s+(?:all\s+|Cat|MDA|procedure))|\b[Cc]ircling|\bCIRCLING|\b[Ss]ide-?step|\bS-\d{1,2}[LRC]?\b"#

    static func line(named token: String) -> Line {
        let u = token.uppercased().filter { !$0.isWhitespace }
        if u.contains("VNAV") { return .kinds([.baroVNAV]) }
        if u.hasPrefix("LPV") { return .kinds([.lpv]) }
        if u.hasPrefix("LNAV") { return .kinds([.lnav, .gps]) }
        if u == "LP" { return .kinds([.lp]) }
        if u == "GLS" { return .kinds([.gls]) }
        if u.hasPrefix("RNP") { return .kinds([.rnpAR]) }
        if u.contains("ILS") { return .kinds([.ils]) }
        if u.contains("LDA") { return .kinds([.localizer, .ldaGS]) }
        if u.contains("LOC") || u.contains("SDF") { return .kinds([.localizer]) }
        if u.hasPrefix("CIRCLING") { return .kinds([.circling]) }
        if u.hasPrefix("SIDE") { return .kinds([.sidestep]) }
        return .straightIn
    }

    static func lines(in text: String) -> [Line] {
        ranges(of: linePattern, in: text).map { line(named: (text as NSString).substring(with: $0)) }
    }

    static func ranges(of pattern: String, in text: String) -> [NSRange] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let whole = NSRange(location: 0, length: (text as NSString).length)
        return re.matches(in: text, range: whole).prefix(64).map(\.range)       // bounded (rule 2)
    }

    static func split(_ text: String, on pattern: String) -> [String] {
        let ns = text as NSString
        var out: [String] = [], from = 0
        for r in ranges(of: pattern, in: text) {                  // bounded by `ranges` (rule 2)
            out.append(ns.substring(with: NSRange(location: from, length: r.location - from)))
            from = r.location + r.length
        }
        return out + [ns.substring(from: from)]
    }

    /// From `start` to the frequency boxes, which every plate prints under its notes.
    static func excerpt(_ text: String, from start: String.Index) -> String {
        var s = String(text[start...].prefix(900))
        if let end = s.range(of: #"\b(?:D-)?ATIS\b|\bA[WS]OS-?\w*\s+1[123]\d\.|\bAPP CON\b|\bUNICOM\b|\bCTAF\b|\b[A-Z]{3,} CENTER\b|\b[NSE][WEC]-\d, \d\d [A-Z]{3}"#,
                             options: .regularExpression) { s = String(s[..<end.lowerBound]) }
        return s.trimmingCharacters(in: .whitespaces)
    }
}

/// The remote-altimeter note, read into the change each line of minima needs.
///
/// Plates print it in many forms: `all DA 64 feet and all MDA 80 feet`, `LPV DA to 1473 feet`,
/// `S-ILS 33 DA to 266 feet; increase all MDAs 60 feet`. A figure counts only when its whole phrase is read
/// without a break. Anything else leaves that kind of altitude unread, and the panel then shows no number.
struct AltimeterRule: Equatable {
    enum Amount: Equatable { case add(Int), to(Int) }
    enum Reading: Equatable { case change(Amount), notStated, unreadable }

    struct Change: Equatable {
        /// Empty means every DA line, or every MDA line, or both.
        let lines: [MinimaNoteText.Line]
        let decision: Bool, descent: Bool
        let amount: Amount

        func covers(_ kind: PlateMinima.Kind) -> Bool {
            guard kind.usesDecisionAltitude ? decision : descent else { return false }
            return lines.isEmpty || lines.contains { $0.covers(kind) }
        }
    }

    let source: String
    let changes: [Change]
    /// `When local altimeter setting not received, procedure NA.`
    let procedureNA: Bool
    /// The note names a DA or an MDA whose figure could not be read.
    let decisionUnread: Bool, descentUnread: Bool
    /// The note goes on where it could not be followed.
    let isCut: Bool
    /// The words left once the altitude phrases are taken out, `¤` standing for each, cut at every `increase`.
    private let clauses: [(text: String, targets: [Change])]

    static func == (l: AltimeterRule, r: AltimeterRule) -> Bool {
        l.source == r.source && l.changes == r.changes && l.procedureNA == r.procedureNA
            && l.decisionUnread == r.decisionUnread && l.descentUnread == r.descentUnread && l.isCut == r.isCut
            && l.clauses.map(\.text) == r.clauses.map(\.text)
    }

    /// Sentences that follow the altimeter note and are not part of it.
    private static let nextNote = #"(?:\.\s+|\s)(?=(?:VDP(?: and Baro-VNAV)? NA|Baro-VNAV(?: and VDP)? NA|For uncomp|For (?:[1-8] )*inop|For [A-Z]+ inop|When (?:ALS|VGSI)|Inop|Night [Ll]anding|DME/DME|Simultaneous|[*#] ?RVR|RVR 1800 auth)\b)|\.\s+(?=(?:Circling (?:to )?(?:NA|R|n)|Procedure NA|Straight-in|Visibility reduction)\b)"#
    private static let helicopter = #"(?i)(?:\brwy \w+,? )?\bhelicopter visibilit\w+(?: reduction)? below [^.;]{0,24}?\bNA\b|\bVisibility reduction by helicopters NA\b"#

    /// The two sentences above that only limit Baro-VNAV and the VDP. Printed over the altimeter note or beside it, they
    /// can be read into the middle of it.
    private static let limits = #"(?:\.\s+|\s)(?=(?:VDP(?: and Baro-VNAV)? NA|Baro-VNAV(?: and VDP)? NA)\b)"#
    private static let forbids = "(?i)(?:" + PrintedWord.received + #"|available)\s*,?\s*(?:(?:[1-8]|A|T|NA)\s+){0,3}"# + PrintedWord.procedureNA
    private static let raisesAnAltitude = #"(?i)\b"# + PrintedWord.increase + #"\b[^.;]{0,90}?\bM?DAs?\b"#

    /// Ends a note that goes on where it could not be followed.
    static let cutMark = " …"

    /// The note as printed, from its first words to the start of the next note.
    static func excerpt(_ text: String) -> String? {
        // Tempered so it starts at the nearest `when`, `when using` aside. The reach is long because the missed-approach
        // box can be read into the middle of the sentence.
        let trigger = #"(?i)\b(?:when|if)\b(?!\s+using)(?:(?!\b(?:when(?!\s+using)|if)\b).){0,160}?(?:\bnot\b.{0,60}?\b(?:"#
            + PrintedWord.received + #"|available)|\btower closed,? use)"#
        for r in MinimaNoteText.ranges(of: trigger, in: text).prefix(8) {        // bounded (rule 2)
            guard let at = Range(r, in: text) else { continue }
            let whole = MinimaNoteText.excerpt(text, from: at.lowerBound)
            let head = String(text[..<at.lowerBound].suffix(80)) + whole.prefix(160)
            guard matches(PrintedWord.altimeter, head) else { continue }
            var s = whole
            if let end = s.range(of: nextNote, options: .regularExpression) { s = String(s[..<end.lowerBound]) }
            if !matches(#"\b"# + PrintedWord.increase, s), !matches(forbids, s) {
                // Nothing yet says what to do. It may stand after a limit that was read into the middle.
                let next = MinimaNoteText.ranges(of: nextNote, in: whole)
                let inside = Set(MinimaNoteText.ranges(of: limits, in: whole).map(\.location))
                let end = next.first { !inside.contains($0.location) }?.location ?? (whole as NSString).length
                s = (whole as NSString).substring(to: end)
                guard matches(raisesAnAltitude, s) else { continue }
            }
            return s + (goesOn(s, at: at.lowerBound, in: text) ? cutMark : "")
        }
        return nil
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Is this note on the page at all? It says what to do when a setting is not received, and either raises a DA or an MDA,
    /// which a note about lights never does, or forbids the procedure.
    static func isPrinted(in raw: String) -> Bool {
        let text = PlateNoteParser.withSpacesPutBack(raw)
        guard matches(#"\bnot\s*(?:"# + PrintedWord.received + "|available)", text) else { return false }
        // `, procedure NA`, never `Procedure NA for arrivals`: the capital starts a note of its own.
        let forbidden = #"(?i:"# + PrintedWord.altimeter + #").{0,120}?\bnot\s*(?i:"# + PrintedWord.received + #"|available)(?:(?!uncomp|systems)[^;]){0,160}?\bproc[a-z]{5,6}\s+(?:NA\b|not\s+auth)(?!\s+during)"#
        return matches(raisesAnAltitude, text) || text.range(of: forbidden, options: .regularExpression) != nil
    }

    // MARK: a note that goes on

    /// The page can come back with the end of a note after another box: `Circling visibility Cats C/D 1 4 * RVR 1800
    /// authorized … SM. and visibility S-LOC 35 Cats C/D to RVR 4500`. What the kept part does not say could be the
    /// higher visibility of any line, so the note is marked, and no visibility is taken from it.
    private static func goesOn(_ kept: String, at start: String.Index, in text: String) -> Bool {
        guard matches(#"\b"# + PrintedWord.increase, kept) else { return false }
        let after = String(text[start...].dropFirst(kept.count))
        return stopsShort(kept, before: after) || hasStrayVisibility(String(text[..<start])) || hasStrayVisibility(after)
    }

    /// The last words are about a visibility that has no unit to end it, neither here nor alone further on.
    private static func stopsShort(_ kept: String, before after: String) -> Bool {
        guard !matches(#"^\s*\."#, after) else { return false }
        let units = MinimaNoteText.ranges(of: #"\b(?:SM|miles?|feet|NA)\b(?:[\s1-8.,]|\ball Cats\b)*|\bRVR \d{4}"#, in: kept)
        let last = (kept as NSString).substring(from: units.last.map { $0.location + $0.length } ?? 0)
        return matches(#"visib|\bCats?\b"#, last)
            && !matches(#"^.{0,400}?(?<![0-9] )(?<!below )\b(?:SM|miles?)\."#, after)
    }

    /// Does this text raise the visibility of a line outside the notes on lights, helicopters and authorizations?
    private static func hasStrayVisibility(_ text: String) -> Bool {
        let other = #"\binop|\bALS\b|helicopter|reduction|\bVGSI\b|\bauthorized\b"#
        let line = "(?:Cats?|" + MinimaNoteText.linePattern + ")"
        let raised = line + #".{0,40}visib|visib\w*\s.{0,20}\b"# + line
        var lights = false
        // `St.` and `James M.` do not end a sentence.
        for s in MinimaNoteText.split(text, on: #"(?<!\b[A-Z][a-z]?)\.\s+(?=[A-Z])"#).prefix(65) {      // bounded (rule 2)
            // The plan view can follow without a full stop, so only the words about the visibility are looked at.
            let end = s.range(of: "(?i)visib.{0,60}", options: .regularExpression)?.upperBound ?? s.endIndex
            // A note on lights goes on with sentences that do not name them: `Increase SHOGI fix minimums S-LOC 19 …`
            if matches(other, String(s[..<end])) { lights = matches(#"\binop"#, s); continue }
            if lights, matches(PrintedWord.increase, s) { continue }
            lights = false
            if matches(raised, s) { return true }
        }
        return false
    }

    init?(_ note: String) {
        let text = note.replacingOccurrences(of: Self.helicopter, with: " ", options: .regularExpression)
        let used = PlateNoteParser.firstMatch(#"(?i)\buse\s+([^,;:]{2,80}?)\s+"# + PrintedWord.altimeter + #"\s+setting"#, in: text)
        source = used.map { $0.count > 1 ? $0[1] : "" } ?? ""
        let increases = Self.matches(#"\b"# + PrintedWord.increase, text)
        procedureNA = !increases && Self.matches(Self.forbids, text)
        isCut = text.hasSuffix(Self.cutMark)
        guard increases || procedureNA else { return nil }

        var found: [Change] = [], rest: [(String, [Change])] = []
        for part in MinimaNoteText.split(text, on: #"(?i)\b"# + PrintedWord.increase + #"\b|;"#).prefix(32) {   // bounded (rule 2)
            let (left, changes) = Self.readAltitudes(part)
            found += changes
            rest.append((left, changes))
        }
        changes = found
        clauses = rest
        // `except` turns a plain list into something this cannot follow.
        let exception = text.range(of: #"(?i)\bexcept"#, options: .regularExpression) != nil
        let left = rest.map(\.0).joined(separator: " ; ")
            .replacingOccurrences(of: #"(?:HUD|AP|FD) to DA\b"#, with: " ", options: .regularExpression)
        decisionUnread = exception || left.range(of: #"\bDAs?\b|\bDA\("#, options: .regularExpression) != nil
        descentUnread = exception || left.range(of: #"\bMDAs?\b|\bMDA\("#, options: .regularExpression) != nil
    }

    /// Takes each complete altitude phrase out of `clause`, leaving `¤` where it stood.
    private static func readAltitudes(_ clause: String) -> (String, [Change]) {
        let name = "(?:" + MinimaNoteText.linePattern + #")(?:\s+\d{1,2}[LRC]?(?=[\s,*#])[*#]*)?"#
        let names = "((?:" + name + #"(?:\s*,\s*and\s+|\s*,\s*|\s+and\s+|\s*/\s*|\s+))*)"#
        // A half-height fraction from the next line of the note can land between two words, never inside one.
        // One that lands just before a figure (`1 20 feet`) leaves the figure unread.
        let loose = #"(?:[1-8]\s+(?=[A-Za-z])){0,3}"#
        let what = #"(all\s+)?"# + loose + #"\b(DAs?\s?(?:/|and)\s?MDAs?|MDAs?\s?(?:/|and)\s?DAs?|MDA(?:['’]?s)?|DAs?|MINIMA|MINIMUMS|minimums)"#
        let amount = #"\s+"# + loose + #"(to\s+)?(\d{1,5})(?:\s*(?:feet|ft)\b|(?<=\d\d)\s+[1-8]\s+feet\b|(?<=\d\d\d)(?=\s*[;,.]|\s*$))"#
        var left = clause, out: [Change] = []
        for _ in 0..<12 {                                         // bounded (rule 2)
            guard let m = PlateNoteParser.firstMatch(names + what + amount, in: left), m.count >= 6,
                  let at = left.range(of: m[0]), let feet = Int(m[5]), feet > 0 else { break }
            let lines = MinimaNoteText.lines(in: m[1])
            let absolute = !m[4].isEmpty
            // With neither `all` nor a line name, junk may have pushed the name away: trust it only where a
            // phrase can begin.
            let begins = left[..<at.lowerBound].range(of: #"(?:^|¤)[\s,]*(?:and\s+)?$"#, options: .regularExpression) != nil
            guard (!lines.isEmpty || !m[2].isEmpty || begins), absolute || feet <= 1_000 else { break }
            let u = m[3].uppercased(), both = u.hasPrefix("MINI")
            let descent = both || u.contains("MDA")
            let decision = both || u.replacingOccurrences(of: "MDA", with: "").contains("DA")
            out.append(Change(lines: lines, decision: decision, descent: descent, amount: absolute ? .to(feet) : .add(feet)))
            left.replaceSubrange(at, with: "¤ ")
        }
        return (left, out)
    }

    /// What this note does to the altitude of one line.
    func altitude(for kind: PlateMinima.Kind) -> Reading {
        guard !(kind.usesDecisionAltitude ? decisionUnread : descentUnread) else { return .unreadable }
        var amount: Amount?
        for c in changes.prefix(32) where c.covers(kind) {        // bounded (rule 2)
            if let a = amount, a != c.amount { return .unreadable }
            amount = c.amount
        }
        return amount.map { .change($0) } ?? .notStated
    }

    /// Could this note raise the visibility of `kind`? Yes unless every visibility phrase belongs to other
    /// lines. The amount is never read: a typeset fraction comes out of the PDF as loose digits.
    func mayRaiseVisibility(of kind: PlateMinima.Kind) -> Bool {
        if isCut { return true }
        let visibility = #"(?i)visibilit|\bRVR\b|\bSM\b|\bmiles?\b"#
        // An altitude this could not place leaves its visibility unplaced too.
        guard case .change = altitude(for: kind) else {
            return clauses.contains { $0.text.range(of: visibility, options: .regularExpression) != nil }
        }
        for clause in clauses.dropFirst().prefix(32) {            // bounded (rule 2)
            // A name left over here is not part of an altitude phrase, so it is about visibility.
            if MinimaNoteText.lines(in: clause.text).contains(where: { $0.covers(kind) }) { return true }
            guard let at = clause.text.range(of: visibility, options: .regularExpression) else { continue }
            let tail = clause.text[..<at.lowerBound].components(separatedBy: "¤").last ?? ""
            guard MinimaNoteText.lines(in: tail).isEmpty else { continue }
            // No line named before the word: it belongs to the altitudes just given, or to every line.
            if clause.targets.isEmpty {
                if MinimaNoteText.lines(in: clause.text).isEmpty { return true }
            } else if clause.targets.contains(where: { $0.covers(kind) }) { return true }
        }
        return false
    }
}
