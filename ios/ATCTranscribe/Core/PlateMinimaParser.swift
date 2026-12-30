import Foundation

/// Reads the minima block out of a plate's positioned text.
///
/// The parser is deliberately brittle in one direction only: every step that cannot be resolved with
/// certainty drops the row instead of producing a value. A minima table with three of its four rows read
/// correctly and the fourth missing is a usable aid; one with four rows where the fourth is a guess is a
/// hazard. `refusals` records what was dropped and why, so the UI can say "this plate did not parse
/// cleanly — read it" rather than quietly showing a short table.
enum PlateMinimaParser {

    /// Rows are grouped with this vertical tolerance. Body glyphs on a minima line are ~4.2 pt tall and
    /// the line pitch is ~10 pt, so 3.0 pt keeps a fraction with its own row without swallowing the next.
    static let rowTolerance = 3.0
    /// A wrapped label (`LNAV/` over `VNAV`) sits within this many points of its value row.
    static let labelWrapWindow = 7.0
    /// How far off the middle of the table, in columns, a value for every category may sit. A value for all but
    /// one of the categories sits half a column off. On the 2613 plates the first kind reaches a quarter of a column
    /// and the second starts at three tenths, on iOS 26, iOS 27 and macOS alike.
    static let centredFraction = 0.28
    /// Row labels start under the word CATEGORY, or at most this far to its left.
    static let labelInset = 10.0
    /// `LNAV/` over a row that holds both `VNAV` and the numbers stands a whole label line above it.
    static let upperHalfWindow = 9.0
    /// A new value group starts on a gap wider than this fraction of the COLUMN pitch.
    ///
    /// The unit has to be the column spacing, not the character advance: what separates two printed
    /// cells is that they sit under different category columns, and the gap inside a cell — between the
    /// altitude/visibility pair and the height above touchdown that follows it — is only about twice a
    /// character wide. Measured on real plates the two are 8 pt and 28 pt against a 49 pt column.
    static let cellGapFraction = 0.22
    /// …with a character-advance floor for the rare table whose columns are unusually tight.
    static let cellGapAdvanceFactor = 2.5
    /// A space is written into a cell's text on a gap wider than this multiple of the character advance.
    static let spaceGapFactor = 0.35
    /// Rows this far below the CATEGORY header are still inside the band. FAA minima blocks run about
    /// 60 pt; 80 gives headroom without reaching the city/airport line.
    static let bandDepth = 80.0
    /// The deepest a printed line gets, two rows of numbers and the space around them.
    static let lineDepth = 20.0
    /// Hard row cap (rule 2).
    static let maxRows = 40

    /// Everything the parse produced, including what it refused.
    struct Result {
        var minima: PlateMinima?
        var refusals: [String] = []
    }

    // MARK: entry point

    static func parse(words: [PlateWord], notesText: String,
                      airport: String, approachName: String, cycle: String) -> Result {
        assert(!approachName.isEmpty, "PlateMinimaParser: unnamed approach")
        var refusals: [String] = []
        guard let header = findHeader(words) else {
            return Result(minima: nil, refusals: ["No CATEGORY header found — plate may be a scanned raster."])
        }
        guard header.centers.count >= 2 else {
            return Result(minima: nil, refusals: ["CATEGORY header found but fewer than two category columns."])
        }

        // Every civil table has columns A to D. A heading lost under other text is not a category left unpublished.
        let unreadCategories = header.centers.count >= 4 ? []
            : Set(PlateMinima.Category.allCases).subtracting(header.centers.map(\.0))
        if !unreadCategories.isEmpty { refusals.append("Not every category column could be read. Use the plate.") }

        // The band: everything below the header, inside the table's horizontal extent. The right edge
        // is deliberately tight — the timing table (`Knots 60 90 120 150 180`) begins only a few points
        // past the last category column, and letting it in turns every row it shares a line with into an
        // unreadable one.
        let leftEdge = header.categoryWord.x0 - 4
        let rightEdge = header.bandRight
        let band = words.filter {
            $0.yMid > header.categoryWord.yMid + 1
                && $0.yMid < header.categoryWord.yMid + bandDepth
                && $0.x1 > leftEdge && $0.x0 < rightEdge
        }
        let allRows = absorbWrappedLabels(PlateText.rows(band, tolerance: rowTolerance), header: header)

        var baseRows: [PlateMinima.Row] = []
        var conditionals: [PlateMinima.ConditionalBlock] = []
        var pendingHeading: String?
        var pendingRows: [PlateMinima.Row] = []
        var pendingLostARow = false

        var headingParts: [String] = []
        func closeConditional() {
            // A heading whose first line was unreadable is still a heading.
            guard let h = pendingHeading ?? (headingParts.isEmpty ? nil : headingParts.joined(separator: " ")) else { return }
            if pendingRows.isEmpty {
                // With no line under it at all, a caption that names no condition is the title below the table.
                guard pendingHeading != nil || namesACondition(h) else { headingParts = []; return }
                refusals.append("Conditional block “\(h)” had no readable rows.")
            }
            // Kept even with no rows: the plate has figures for this condition, and they can be higher than the main ones.
            conditionals.append(PlateMinima.ConditionalBlock(
                heading: h, question: question(from: h), rows: pendingRows, isIncomplete: pendingLostARow || pendingRows.isEmpty))
            pendingHeading = nil
            pendingRows = []
            pendingLostARow = false
            headingParts = []
        }

        let printed = printedNumbers(notesText)
        var captions = 0
        var sawTheEnd = false, sawCircling = false, lastLine = header.categoryWord.yMid
        for row in allRows.prefix(maxRows) {                      // bounded (rule 2)
            if row.isEmpty { continue }
            let text = PlateText.line(row)
            if isBandTerminator(text) { sawTheEnd = true; break }
            // Circling is the last line of every block that has it.
            if squash(text).uppercased().contains("CIRCLING") { sawCircling = true }

            // A centred all-caps line with no numeric cell may be a conditional heading. It can wrap over
            // two or three rows, so the first fragment has to STATE a condition and the rest merely
            // continue it — that is what keeps captions like `AUTHORIZATION REQUIRED` out.
            if let raw = captionFragment(row, header: header) {
                let fragment = respace(raw, using: notesText)
                // `TINKE FIX MINIMUMS` always starts a new block, even right under another heading.
                let sets = minimumsNamed(in: fragment)
                captions += sets
                if sets > 0 { sawCircling = false }
                if !headingParts.isEmpty, sets == 0 || !headingParts.contains(where: { minimumsNamed(in: $0) > 0 }) {
                    headingParts.append(fragment)
                    continue
                }
                if statesACondition(fragment) {
                    closeConditional()
                    headingParts.append(fragment)
                }
                continue
            }

            let refused = refusals.count
            let parsed = parseRow(row, header: header, prose: notesText, printed: printed, refusals: &refusals)
            if !headingParts.isEmpty, parsed != nil || refusals.count > refused {
                pendingHeading = headingParts.joined(separator: " ")
                headingParts = []
            }
            if parsed != nil || refusals.count > refused { lastLine = row[0].yMid }
            if let line = parsed, hasStrayNumbers(row, in: allRows, header: header) {
                refusals.append("“\(line.label)”: some of its figures could not be placed.")
                pendingLostARow = true
                continue
            }
            guard let parsed else {
                if refusals.count > refused { pendingLostARow = true }
                continue
            }
            if pendingHeading != nil { pendingRows.append(parsed) } else { baseRows.append(parsed) }
        }
        // Only so much of the page under the header is read, and a few tables run past it. Text under the last
        // line is the title, and shows that the table ended.
        sawTheEnd = sawTheEnd || sawCircling || allRows.contains { row in
            guard let first = row.first(where: { $0.x0 < header.bandRight - header.pitch }) else { return false }
            return first.yMid > lastLine + 5
        }
        if !sawTheEnd, lastLine > header.categoryWord.yMid + bandDepth - lineDepth {
            refusals.append("This table is long and its last lines may be missing — read them on the chart.")
            pendingLostARow = true
        }
        closeConditional()

        // The page names more sets of minimums than were found in the table, so some of these rows may need a fix
        // or DME that nothing here would mention.
        if minimumsNamed(in: notesText) > captions {
            refusals.append("This plate has minimums with a condition that could not be placed. Use the plate.")
            return Result(minima: nil, refusals: unique(refusals))
        }
        let seen = labelsSeen(allRows, header: header)
        baseRows = withoutTwins(withPrintedMarks(baseRows, seen: seen, prose: notesText, refusals: &refusals),
                                refusals: &refusals)
        conditionals = conditionals.map {
            var block = $0
            let kept = withoutTwins(withPrintedMarks($0.rows, seen: seen, prose: notesText, refusals: &refusals),
                                    refusals: &refusals)
            if kept.count < $0.rows.count {
                block = PlateMinima.ConditionalBlock(heading: $0.heading, question: $0.question, rows: kept, isIncomplete: true)
            }
            return block
        }
        refusals = unique(refusals)

        guard !baseRows.isEmpty else {
            refusals.append("CATEGORY header found but no minima row parsed.")
            return Result(minima: nil, refusals: refusals)
        }

        let notes = PlateNoteParser.notes(inText: notesText)
        // First, because they are about figures that ARE shown.
        refusals = PlateNoteParser.unread(inText: notesText, notes: notes,
                                          hasBaroVNAV: baseRows.contains { $0.kind == .baroVNAV }) + refusals
        let m = PlateMinima(airport: airport,
                            approachName: approachName,
                            rows: baseRows,
                            conditionals: conditionals,
                            notes: notes,
                            amendment: amendment(words).map { respace($0, using: notesText) },
                            cycle: cycle,
                            unreadCategories: unreadCategories)
        return Result(minima: m, refusals: refusals)
    }

    // MARK: whole-table checks

    /// Two lines with the same name in one table differ by something that was not read, so neither can be shown.
    static func withoutTwins(_ rows: [PlateMinima.Row], refusals: inout [String]) -> [PlateMinima.Row] {
        var count: [String: Int] = [:]
        for r in rows.prefix(maxRows) { count[squash(r.name), default: 0] += 1 }     // bounded (rule 2)
        return rows.filter { r in
            guard count[squash(r.name), default: 0] > 1 else { return true }
            refusals.append("“\(r.name)” is printed more than once — read it on the chart.")
            return false
        }
    }

    /// Do numbers stand just above or below this line, with no label of their own and no other line nearer? A cell
    /// printed over two rows, such as `521/24` for Category E alone, is read apart from its line. What is left on the
    /// line would then be shown for that category too.
    static func hasStrayNumbers(_ row: [PlateWord], in rows: [[PlateWord]], header: Header) -> Bool {
        func numbers(_ r: [PlateWord]) -> PlateWord? { r.first { isValueStart($0.text) } }
        func isLabelled(_ r: [PlateWord]) -> Bool {
            r.contains { $0.x0 >= header.categoryWord.x0 - labelInset && $0.xMid < header.valuesLeft && !isValueStart($0.text) }
        }
        guard let own = numbers(row)?.yMid else { return false }
        let labelled = rows.prefix(maxRows).filter(isLabelled).compactMap { (numbers($0) ?? $0.first)?.yMid }
        return rows.prefix(maxRows).contains { r in               // bounded (rule 2)
            guard !isLabelled(r), let stray = numbers(r), stray.x0 >= header.valuesLeft,
                  stray.xMid < header.bandRight else { return false }
            let away = abs(stray.yMid - own)
            return away > 0 && away <= labelWrapWindow && !labelled.contains { abs($0 - stray.yMid) < away }
        }
    }

    /// Every whole number on the page. The touchdown and airport elevations are always among them.
    static func printedNumbers(_ prose: String) -> Set<Int> {
        let digits = prose.prefix(20_000).split { !($0.isASCII && $0.isNumber) }
        return Set(digits.prefix(6_000).compactMap { $0.count <= 5 ? Int($0) : nil })   // bounded (rule 2)
    }

    /// Altitude minus height is an elevation the page prints, and the same one in every category of a line.
    /// A digit lost from either figure breaks it.
    static func elevationIsPrinted(_ values: [PlateMinima.Value], printed: Set<Int>) -> Bool {
        let elevations = values.compactMap { v -> Int? in
            guard let a = v.altitudeFtMSL, let h = v.heightAboveFt else { return nil }
            return a - h
        }
        guard let first = elevations.first else { return true }
        guard elevations.allSatisfy({ $0 == first }), first > -300 else { return false }
        return printed.isEmpty || printed.contains(abs(first))
    }

    /// One line of the table as printed, read or not: its label and the marks beside it.
    struct SeenLabel: Equatable { let label: String; let marks: String }

    /// The form in which two labels are the same line: no marks or spaces, and `LNAV/ DA VNAV` in its usual order.
    static func comparable(_ label: String) -> String {
        let bare = squash(label).filter { !isMark($0) }.uppercased()
        return namedLines(bare) == [.baroVNAV] ? "LNAV/VNAVDA" : bare
    }

    static func labelsSeen(_ rows: [[PlateWord]], header: Header) -> [SeenLabel] {
        rows.prefix(maxRows).compactMap { row in                  // bounded (rule 2)
            guard let split = row.firstIndex(where: { isValueStart($0.text) }) else { return nil }
            let words = row[..<split].filter { $0.x0 >= header.categoryWord.x0 - labelInset }
            guard !words.isEmpty else { return nil }
            return SeenLabel(label: comparable(labelText(words)),
                             marks: marks(label: words, values: Array(row[split...])))
        }
    }

    /// The reader can miss a small `*` beside a label. The page's own text has it, right after the same label.
    ///
    /// A plate can print the label twice, once with the mark for a lower figure and once without. A mark is given to
    /// a line only when it cannot belong to the other one, and a line that could be either is not shown.
    static func withPrintedMarks(_ rows: [PlateMinima.Row], seen: [SeenLabel], prose: String,
                                 refusals: inout [String]) -> [PlateMinima.Row] {
        var out: [PlateMinima.Row] = []
        for r in rows.prefix(maxRows) {                           // bounded (rule 2)
            switch printedMark(of: r, seen: seen, prose: prose) {
            case .none: out.append(r)
            case .mark(let m):
                out.append(PlateMinima.Row(label: r.label, kind: r.kind, values: r.values,
                                           hasInopAsterisk: m.contains("*"), pageY: r.pageY, marks: m))
            case .unknown:
                refusals.append("“\(r.label)” is printed with and without a mark, and which one this is could not be read. Use the plate.")
            }
        }
        return out
    }

    enum PrintedMark: Equatable { case none, mark(String), unknown }

    static func printedMark(of r: PlateMinima.Row, seen: [SeenLabel], prose: String) -> PrintedMark {
        let label = squash(r.label)
        guard !r.isMarked, label.count >= 4 else { return .none }
        let printed = marksPrinted(after: label, in: prose)
        // A mark already read on another line of this name is that line's.
        let taken = seen.filter { $0.label == comparable(r.label) }.map(\.marks)
        let free = printed.filter { !$0.isEmpty && !taken.contains($0) }
        guard let mark = free.first else { return .none }
        // This line's own altitude right after the label settles it. Up to three digits of a fraction can land between.
        let flat = squash(String(prose.prefix(20_000)))
        let own = Set(r.values.values.compactMap(\.altitudeFtMSL)).map(String.init).joined(separator: "|")
        let name = "(?<!/)" + NSRegularExpression.escapedPattern(for: label)
        let beside = name + "([*#]{0,4})[0-9]{0,3}(?:" + own + ")[-/]"
        let settled = own.isEmpty ? [] : firstGroups(beside, in: flat)
        if settled.count == 1 { return settled[0].isEmpty ? .none : .mark(settled[0]) }
        return free.count == 1 && !printed.contains("") ? .mark(mark) : .unknown
    }

    /// The marks the page prints after a label, each once. An empty one means the label also stands without a mark.
    static func marksPrinted(after label: String, in prose: String) -> [String] {
        let spaced = label.prefix(40).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s*")
        return firstGroups("(?<!/)" + spaced + "(?:\\s*([*#]{1,4})|(?![0-9A-Z]))", in: String(prose.prefix(20_000)))
    }

    /// What the first group of `pattern` holds at each match, each once, empty where it took no part.
    private static func firstGroups(_ pattern: String, in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let whole = NSRange(location: 0, length: (text as NSString).length)
        return unique(re.matches(in: text, range: whole).prefix(64).map { m in       // bounded (rule 2)
            Range(m.range(at: 1), in: text).map { String(text[$0]) } ?? ""
        })
    }

    /// How many times the text heads a set of minimums: `TINKE FIX MINIMUMS`, `DME MINIMA`, `NON-DME`. Notes about
    /// minimums and altimeter settings are printed in lower case.
    static func minimumsNamed(in text: String) -> Int {
        let heading = #"MINIMUMS|MINIMA(?![A-Z])|MINUMUMS|ALTIMETERSETTING(?!MIN)|NON-DME(?!MIN)"#
        guard let re = try? NSRegularExpression(pattern: heading) else { return .max }
        let flat = squash(String(text.prefix(20_000)))
        return re.numberOfMatches(in: flat, range: NSRange(location: 0, length: (flat as NSString).length))
    }

    static func unique(_ lines: [String]) -> [String] {
        var seen = Set<String>()
        return lines.filter { seen.insert($0).inserted }
    }

    // MARK: header

    struct Header {
        let categoryWord: PlateWord
        /// x-centre of each published category column, in order.
        let centers: [(PlateMinima.Category, Double)]
        /// Right edge of the table — beyond this lie the lighting box and the timing table.
        let bandRight: Double
        /// Left edge of the first value column; everything left of it is the row label.
        let valuesLeft: Double

        /// Nominal column pitch, used for the assignment tolerance.
        var pitch: Double {
            guard centers.count >= 2 else { return 48 }
            return (centers[centers.count - 1].1 - centers[0].1) / Double(centers.count - 1)
        }
    }

    /// Locate `CATEGORY` and the A…E letters that follow it on the same row.
    ///
    /// The header row also carries text from the panels to the right of the table — runway lists, lighting
    /// notes — and some of it is a bare capital letter. The letters are therefore accepted only in strict
    /// alphabetical order starting at A, and only while the spacing stays regular; the first letter that
    /// breaks either rule ends the header and fixes the table's right edge.
    static func findHeader(_ words: [PlateWord]) -> Header? {
        guard let cat = words.first(where: { $0.text.uppercased() == "CATEGORY" }) else { return nil }
        let sameRow = words
            .filter { abs($0.yMid - cat.yMid) <= rowTolerance && $0.x0 > cat.x1 }
            .sorted { $0.x0 < $1.x0 }

        var centers: [(PlateMinima.Category, Double)] = []
        var expected = 0
        let order = PlateMinima.Category.allCases
        var lastPitch: Double?
        for w in sameRow.prefix(64) {                             // bounded (rule 2)
            guard expected < order.count else { break }
            guard w.text.count == 1, w.text.uppercased() == order[expected].rawValue else { continue }
            let c = w.xMid
            if let prev = centers.last?.1 {
                let pitch = c - prev
                guard pitch > 8 else { continue }                 // same letter twice / stray glyph
                if let lp = lastPitch, pitch > lp * 1.8 { break } // column stopped being a column
                lastPitch = pitch
            }
            centers.append((order[expected], c))
            expected += 1
        }
        guard centers.count >= 2 else { return nil }
        let pitch = (centers[centers.count - 1].1 - centers[0].1) / Double(centers.count - 1)
        return Header(categoryWord: cat,
                      centers: centers,
                      bandRight: centers[centers.count - 1].1 + pitch * 0.55,
                      valuesLeft: centers[0].1 - pitch * 0.75)
    }

    // MARK: rows

    /// Where a printed minima cell begins: two-to-five digits followed by the altitude/visibility
    /// separator, or an explicit `NA`.
    ///
    /// The split between the row's LABEL and its VALUES is made on this rather than on an x threshold,
    /// because a wide category-A circling cell (`1300-1 641 (700-1)`) reaches further left than the label
    /// column ends, and a threshold that accommodated it would swallow `DA` out of `LPV DA`.
    static func isValueStart(_ text: String) -> Bool {
        let t = text.uppercased()
        if t == "NA" || t == "N/A" { return true }
        return t.range(of: #"^\d{2,5}\s*[/-]"#, options: .regularExpression) != nil
    }

    /// Put back a leading digit that the sweep set apart from its own altitude.
    ///
    /// On some plates the first digits of an altitude are spaced a shade wider than the sweep's word break, so
    /// `886-¾` arrives as `8` and `86-¾`. The `8` then went to the row LABEL and the line read as 86. A run is
    /// joined only when it is nothing but digits, the altitude starts within a character of it, and a gap as
    /// wide as the one between cells keeps it clear of the label. So the runway number of `S-LOC 12` can never
    /// be taken for part of an altitude.
    static func joinSplitAltitude(_ row: [PlateWord], header: Header) -> [PlateWord] {
        guard row.count >= 3 else { return row }
        let cellBreak = max(header.pitch * cellGapFraction, medianPitch(row) * cellGapAdvanceFactor)
        for i in 1..<(row.count - 1) {                            // bounded by the row (rule 2)
            if isValueStart(row[i].text) { break }                // the label side only
            let digits = row[i], rest = row[i + 1]
            guard digits.text.count <= 4, digits.text.allSatisfy({ $0.isASCII && $0.isNumber }),
                  rest.x0 - digits.x1 <= digits.pitch * 0.8,
                  digits.x0 - row[i - 1].x1 > cellBreak,
                  rest.text.range(of: #"^\d{1,4}\s*[/-]"#, options: .regularExpression) != nil,
                  isValueStart(digits.text + rest.text) else { continue }
            var out = row
            out[i] = PlateWord(text: digits.text + rest.text, x0: digits.x0, x1: rest.x1,
                               yTop: rest.yTop, yBottom: rest.yBottom, pitch: rest.pitch)
            out.remove(at: i + 1)
            return out
        }
        return row
    }

    /// Parse one physical row into a minima row, or nil when it is not one.
    static func parseRow(_ swept: [PlateWord], header: Header, prose: String, printed: Set<Int> = [],
                         refusals: inout [String]) -> PlateMinima.Row? {
        let row = joinSplitAltitude(swept, header: header)
        let unread = "A line of minima could not be read — read it on the chart."
        guard let split = row.firstIndex(where: { isValueStart($0.text) }) else {
            if looksLikeMinima(row, header: header) { refusals.append(unread) }
            return nil
        }
        // A course or a lighting note printed just left of the table can reach into the band. It is no part of
        // the label. A label that starts out there with it is lost too, and the line is then withheld.
        let labelWords = row[..<split].filter { $0.x0 >= header.categoryWord.x0 - labelInset }
        let valueWords = Array(row[split...])
        guard !labelWords.isEmpty, !valueWords.isEmpty else {
            // Numbers under the columns with no label beside them: their line was printed over two.
            let inColumns = row[split].x0 >= header.valuesLeft && row[split].xMid < header.bandRight - header.pitch * 0.25
            if inColumns || looksLikeMinima(row, header: header) { refusals.append(unread) }
            return nil
        }

        let label = respace(labelText(labelWords), using: prose)
        let cleaned = label.filter { !isMark($0) }.trimmingCharacters(in: .whitespaces)
        let groups = reconcile(valueGroups(valueWords, columnPitch: header.pitch), header: header)
        guard !groups.isEmpty else {
            if looksLikeMinima(row, header: header) { refusals.append(unread) }
            return nil
        }

        guard let kind = classify(cleaned) else {
            // A row carrying real minima whose LABEL could not be identified is the one failure that must
            // never be silent: the pilot would see a short table with no sign that a published line is
            // missing from it. Say what was found and send them to the chart.
            if groups.contains(where: { MinimaValueParser.parse($0.text) != nil }) {
                let printed = groups.compactMap { MinimaValueParser.parse($0.text)?.printedForm }
                refusals.append("A line reading “\(printed.joined(separator: "  |  "))” could not be identified — read it on the chart.")
            } else if !namedLines(squash(cleaned).uppercased()).isEmpty || looksLikeMinima(row, header: header) {
                refusals.append(unread)
            }
            return nil
        }

        var parsedGroups: [(range: ClosedRange<Double>, value: PlateMinima.Value)] = []
        for g in groups.prefix(8) {                               // bounded (rule 2)
            guard let v = MinimaValueParser.parse(g.text) else {
                refusals.append("“\(cleaned)”: could not read “\(g.text)”.")
                return nil                                        // refuse the row, never a partial row
            }
            guard MinimaValueParser.agreesWithItself(v) else {
                refusals.append("“\(cleaned)”: could not confirm “\(g.text)”.")
                return nil
            }
            parsedGroups.append((g.range, v))
        }

        // One value stands for every category only when it is printed across the middle of the table. Cat A's cell
        // left alone, because the others were set on another line, would give Cat D an altitude too low for it.
        // CAT II and III lines (`RA`) are set to one side and never differ by category.
        if parsedGroups.count == 1, !squash(cleaned).uppercased().hasSuffix("RA"),
           !isCentred(parsedGroups[0].range, in: header) {
            refusals.append("“\(cleaned)”: only one category could be read.")
            return nil
        }
        guard let values = assign(groups: parsedGroups, to: header) else {
            refusals.append("“\(cleaned)”: value columns did not line up with the category header.")
            return nil
        }
        guard elevationIsPrinted(parsedGroups.map(\.value), printed: printed) else {
            refusals.append("“\(cleaned)”: its altitude and height do not agree.")
            return nil
        }
        let marks = marks(label: labelWords, values: valueWords)
        return PlateMinima.Row(label: displayLabel(cleaned, kind: kind, prose: prose),
                               kind: kind,
                               values: values,
                               hasInopAsterisk: marks.contains("*"),
                               pageY: row[0].yMid,
                               marks: marks)
    }

    static func isMark(_ c: Character) -> Bool { "*#@†‡∆^$".contains(c) }

    /// The note marks printed on a line, beside its label or beside a number.
    static func marks(label: [PlateWord], values: [PlateWord]) -> String {
        let beside = label.map(\.text).joined().filter(isMark)
        let onValues = values.map { $0.text.filter(isMark) }.first { !$0.isEmpty } ?? ""
        return beside.contains(onValues) ? beside : beside + onValues
    }

    /// Does a row that could not be read still look like a printed line of minima? If so the pilot is told.
    static func looksLikeMinima(_ row: [PlateWord], header: Header) -> Bool {
        let inside = row.filter { $0.x0 >= header.categoryWord.x0 - labelInset && $0.x0 < header.bandRight }
        let u = squash(inside.map(\.text).joined()).uppercased()
        let named = #"^(?:S-|LPV|LP|LNAV|L[LVPN]{2,}|VNAV|CIRCLING|SIDESTEP|RNP\d|GLSDA)"#
        if u.range(of: named, options: .regularExpression) != nil { return true }
        // `429(500-1)`, or two lines read into each other: `568235--113548`.
        return u.range(of: #"\d\(+\d|\d--\d"#, options: .regularExpression) != nil
    }

    /// Fold label-only rows back into the value row they belong to.
    ///
    /// `LNAV/VNAV DA` wraps onto a second line, and the wrap lands far enough below the value row to
    /// become a row of its own. Left alone it takes `VNAV` with it, leaving the value row labelled
    /// `LNAV/ DA`. A candidate for absorption must lie ENTIRELY inside the label column, which is what
    /// keeps a conditional heading — always a wide, centred caption — from being swallowed.
    static func absorbWrappedLabels(_ rows: [[PlateWord]], header: Header) -> [[PlateWord]] {
        let labelRight = header.centers[0].1 - header.pitch * 0.5
        var out: [[PlateWord]] = []
        var pending: [[PlateWord]] = []                           // wraps waiting for their value row

        func isWrap(_ row: [PlateWord]) -> Bool {
            guard !row.isEmpty, row.count <= 3 else { return false }
            guard !row.contains(where: { isValueStart($0.text) }) else { return false }
            return row.allSatisfy { $0.x1 <= labelRight }
        }
        func hasValues(_ row: [PlateWord]) -> Bool { row.contains { isValueStart($0.text) } }
        // Measured from the numbers. A row that has already taken in `LNAV/` starts with that word, which sits
        // above the numbers, and measuring from it put `VNAV` out of reach.
        func yMid(_ row: [PlateWord]) -> Double { (row.first { isValueStart($0.text) } ?? row.first)?.yMid ?? 0 }
        func gap(_ a: [PlateWord], _ b: [PlateWord]) -> Double { abs(yMid(a) - yMid(b)) }
        // `LNAV/` can only be the upper half of the line BELOW it, however near the line above is.
        func isUpperHalf(_ row: [PlateWord]) -> Bool {
            let u = squash(row.map(\.text).joined()).uppercased()
            return u.hasPrefix("LNAV/") && !u.contains("VNAV")
        }
        func window(_ row: [PlateWord]) -> Double { isUpperHalf(row) ? upperHalfWindow : labelWrapWindow }

        let bounded = Array(rows.prefix(maxRows))
        for (i, row) in bounded.enumerated() {                    // bounded (rule 2)
            if isWrap(row) {
                // Attach backwards if the previous row is a value row within the wrap window, unless the next
                // value row is nearer.
                let next = bounded.dropFirst(i + 1).first(where: hasValues).map { gap(row, $0) }
                if let last = out.last, !isUpperHalf(row), hasValues(last), gap(row, last) <= labelWrapWindow,
                   gap(row, last) <= next ?? .greatestFiniteMagnitude {
                    out[out.count - 1] = (last + row).sorted { $0.x0 < $1.x0 }
                } else {
                    pending.append(row)
                }
                continue
            }
            var merged = row
            if hasValues(row) {
                for p in pending.prefix(4) where gap(p, row) <= window(p) {
                    merged += p                                   // forward wrap: label line above its values
                }
                merged.sort { $0.x0 < $1.x0 }
            } else {
                out.append(contentsOf: pending)                   // not a value row — hand the fragments back
            }
            pending = []
            out.append(merged)
        }
        out.append(contentsOf: pending)
        return out
    }

    /// The label to show beside a number.
    ///
    /// The swept text is used whenever the page's own prose confirms it reads that way. When it does not
    /// — a wrapped label the sweep could not re-flow — a canonical name for the kind is shown instead,
    /// because `LNAV/DAVNAV` beside a decision altitude invites the pilot to distrust a figure that is
    /// in fact correct, and distrust of the right number is its own hazard.
    static func displayLabel(_ swept: String, kind: PlateMinima.Kind, prose: String) -> String {
        // Always whole: the plate's own text has it in halves, and `LNAV/ DA` reads as an LNAV line.
        if kind == .baroVNAV { return "LNAV/VNAV DA" }
        if respaced(swept, in: prose) != nil, !swept.isEmpty { return respaced(swept, in: prose) ?? swept }
        let runway = swept.range(of: #"(?<!\d)\d{1,2}[LRC]?(?!\d)"#, options: .regularExpression).map { String(swept[$0]) }
        switch kind {
        case .lpv:      return "LPV DA"
        case .lp:       return "LP MDA"
        case .lnav:     return "LNAV MDA"
        case .circling: return "CIRCLING"
        case .ils:      return runway.map { "S-ILS \($0)" } ?? "S-ILS"
        case .localizer: return runway.map { "S-LOC \($0)" } ?? "S-LOC"
        default:        return swept
        }
    }

    /// Reassemble a row label from its runs, re-flowing the wraps.
    ///
    /// `LNAV/VNAV DA` is set as `LNAV/` over `VNAV`, with `DA` beside the first line — so reading the
    /// lines in order gives `LNAV/ DA VNAV`, and a label that merely *contains* `LNAV` classifies as an
    /// LNAV line. Presenting a Baro-VNAV decision altitude as an LNAV minimum descent altitude would put
    /// a number 34 ft lower than the MDA on screen under the wrong name, so the wrap is undone here: a
    /// continuation line begins at the SAME left margin as the word it continues, and is spliced back in
    /// after it rather than appended at the end.
    static func labelText(_ words: [PlateWord]) -> String {
        guard !words.isEmpty else { return "" }
        let lines = PlateText.rows(words, tolerance: rowTolerance)
        guard let first = lines.first else { return "" }
        var ordered: [(word: PlateWord, joinsPrevious: Bool)] = first.map { (word: $0, joinsPrevious: false) }

        for line in lines.dropFirst().prefix(4) {                 // bounded (rule 2)
            for w in line.prefix(8) {                             // bounded (rule 2)
                if let at = ordered.lastIndex(where: { abs($0.word.x0 - w.x0) < 3.0 }) {
                    ordered.insert((word: w, joinsPrevious: true), at: at + 1)
                } else {
                    ordered.append((word: w, joinsPrevious: false))
                }
            }
        }

        var out = ""
        var cursor = -Double.greatestFiniteMagnitude
        for t in ordered.prefix(24) {                             // bounded (rule 2)
            if !out.isEmpty && !t.joinsPrevious && t.word.x0 - cursor > t.word.pitch * spaceGapFactor {
                out += " "
            }
            out += t.word.text
            cursor = max(cursor, t.word.x1)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Repair the cell split using the grammar itself, and drop what is not a cell at all.
    ///
    /// Two failure modes, both of which a gap threshold alone cannot resolve. A cell can be split in the
    /// middle — the gap inside `440/24  422 (500-½)` is real and on a tight table exceeds the threshold —
    /// so adjacent fragments are rejoined whenever the join PARSES and the pieces separately do not. And
    /// text from the panels beside the table can drift in — the lighting box, the `Min:Sec` timing row —
    /// so a fragment that parses as nothing and sits under no category column is discarded rather than
    /// being allowed to refuse the whole row.
    static func reconcile(_ groups: [(text: String, range: ClosedRange<Double>)],
                          header: Header) -> [(text: String, range: ClosedRange<Double>)] {
        guard !groups.isEmpty else { return [] }
        // Join neighbours that only parse together.
        var merged: [(text: String, range: ClosedRange<Double>)] = []
        var i = 0
        while i < groups.count && i < 16 {                         // bounded (rule 2)
            let g = groups[i]
            if MinimaValueParser.parse(g.text) == nil, i + 1 < groups.count {
                let n = groups[i + 1]
                let joined = g.text + n.text
                if MinimaValueParser.parse(joined) != nil {
                    merged.append((joined, g.range.lowerBound...n.range.upperBound))
                    i += 2
                    continue
                }
            }
            if let last = merged.last, MinimaValueParser.parse(g.text) == nil {
                let joined = last.text + g.text
                if MinimaValueParser.parse(joined) != nil {
                    merged[merged.count - 1] = (joined, last.range.lowerBound...g.range.upperBound)
                    i += 1
                    continue
                }
            }
            merged.append(g)
            i += 1
        }
        // Drop unreadable fragments that lie under no category column. The tolerance here is tighter
        // than the one `assign` uses: a fragment only earns the right to refuse a row if it genuinely
        // sits in the table, and half a column of slack lets the timing panel just past the last column
        // claim to be a cell.
        let tolerance = header.pitch * 0.25
        return merged.filter { g in
            if MinimaValueParser.parse(g.text) != nil { return true }
            return header.centers.contains { c in
                c.1 >= g.range.lowerBound - tolerance && c.1 <= g.range.upperBound + tolerance
            }
        }
    }

    /// Break a row's value text into groups on the wide gaps between printed cells.
    ///
    /// Fractions are folded FIRST: a half-height `1` over `2` has to become `½` before any gap arithmetic
    /// runs, or the two glyphs get spaced apart into the number twelve.
    static func valueGroups(_ words: [PlateWord], columnPitch: Double) -> [(text: String, range: ClosedRange<Double>)] {
        guard !words.isEmpty else { return [] }
        let sorted = words.sorted { $0.x0 < $1.x0 }
        let advance = medianPitch(sorted)
        let cellBreak = max(columnPitch * cellGapFraction, advance * cellGapAdvanceFactor)
        var out: [(String, ClosedRange<Double>)] = []
        var text = ""
        var lo = sorted[0].x0
        var hi = sorted[0].x0
        for w in sorted.prefix(128) {                             // bounded (rule 2)
            let gap = w.x0 - hi
            if !text.isEmpty && gap > cellBreak {
                out.append((text, lo...hi))
                text = ""; lo = w.x0
            }
            if !text.isEmpty && gap > advance * spaceGapFactor { text += " " }
            text += w.text
            hi = max(hi, w.x1)
        }
        if !text.isEmpty { out.append((text, lo...hi)) }
        return out.map { (text: $0.0, range: $0.1) }
    }

    /// Representative character advance for a set of runs.
    static func medianPitch(_ words: [PlateWord]) -> Double {
        PlateText.median(words.map(\.pitch), fallback: 3.5)
    }

    static func isCentred(_ range: ClosedRange<Double>, in header: Header) -> Bool {
        guard let first = header.centers.first?.1, let last = header.centers.last?.1 else { return false }
        return abs((range.lowerBound + range.upperBound) / 2 - (first + last) / 2) <= header.pitch * centredFraction
    }

    /// Map value groups onto category columns.
    ///
    /// A single group is centred across the whole table and applies to EVERY category — this is the
    /// commonest layout on the plate (`S-ILS 4R  218/18  200 (200-½)` under A B C D) and the one case
    /// where horizontal overlap gives the wrong answer, because the centred cell only physically covers
    /// the middle columns. With more than one group each is matched to the columns its printed extent
    /// covers, and the result is accepted only if **every** category received exactly one value. A gap or
    /// an overlap means the geometry was not understood, and the row is refused.
    static func assign(groups: [(range: ClosedRange<Double>, value: PlateMinima.Value)],
                       to header: Header) -> [PlateMinima.Category: PlateMinima.Value]? {
        guard !groups.isEmpty else { return nil }
        if groups.count == 1 {
            var out: [PlateMinima.Category: PlateMinima.Value] = [:]
            for (cat, _) in header.centers { out[cat] = groups[0].value }
            return out
        }
        guard groups.count <= header.centers.count else { return nil }

        let tolerance = header.pitch * 0.5
        var out: [PlateMinima.Category: PlateMinima.Value] = [:]
        for (cat, centre) in header.centers.prefix(8) {           // bounded (rule 2)
            var hits = 0
            for g in groups.prefix(8) {                           // bounded (rule 2)
                if centre >= g.range.lowerBound - tolerance && centre <= g.range.upperBound + tolerance {
                    out[cat] = g.value
                    hits += 1
                }
            }
            guard hits == 1 else { return nil }                   // unclaimed or contested → refuse
        }
        return out
    }

    // MARK: classification

    /// Which kind of minimum a printed row label denotes. nil for a line that is not a minima row at all, and
    /// nil when the label names two lines or contradicts itself: the caller then sends the pilot to the plate.
    static func classify(_ label: String) -> PlateMinima.Kind? {
        let u = squash(label).uppercased()
        guard u.rangeOfCharacter(from: .letters) != nil else { return nil }
        guard isWholeLabel(u) else { return nil }
        if u.contains("SIDESTEP") { return .sidestep }
        // With a glideslope an LDA is flown to a DA, not leveled at an MDA.
        if u.range(of: #"^S-LDA(?:/DME)?/GS"#, options: .regularExpression) != nil { return .ldaGS }
        let named = namedLines(u)
        guard named.count == 1, let kind = named.first else { return nil }
        // Only these print a DA, and only these an MDA. `LNAV/ MDA` or `LNAV DA` lost half of its label, and
        // which half cannot be known.
        let descent = u.contains("MDA")
        let decision = u.replacingOccurrences(of: "MDA", with: "").contains("DA")
        switch kind {
        case .baroVNAV, .lpv: return descent ? nil : kind
        case .lnav, .lp:      return decision ? nil : kind
        default:              return kind
        }
    }

    /// Is this nothing but a printed label? A cell the sweep garbled does not look like a number, so it is left
    /// on the label side, and the next category's number would then be shown for every category.
    static func isWholeLabel(_ u: String) -> Bool {
        let mark = #"[*#@†‡∆+^$]+"#, runway = #"-?\d{1,2}[LRC]?(?:/\d{0,2}[LRC])*"#
        let bare = u.replacingOccurrences(of: mark, with: "", options: .regularExpression)
        let stacked = #"(?:LNAV/|VNAV|DA|[LVNA]{8}/?|/)+"#
        let forms = [#"CIRCLING"#, "SIDESTEP(?:RWY)?" + runway, #"(?:LPV|GLS)(?:DA)?"#, #"(?:LP|LNAV)(?:MDA)?"#, stacked,
                     #"RNP0?\.\d{1,2}(?:DA)?"#,
                     #"S-(?:ILS|LOC|LDA|SDF)(?:/(?:DME|GS))?(?:"# + runway + #")?(?:(?:SA)?CATI{1,3}[ABC]?)?(?:RA)?"#,
                     #"(?:S-)?(?:VOR|NDB|GPS|TACAN|/|OR|DME)+(?:"# + runway + #")?(?:MDA)?"#]
        return bare.range(of: "^(?:" + forms.joined(separator: "|") + ")$", options: .regularExpression) != nil
    }

    /// Every line of minima a squashed, upper-case label names.
    static func namedLines(_ u: String) -> [PlateMinima.Kind] {
        var out: [PlateMinima.Kind] = []
        var rest = u
        if u.contains("CIRCLING") { out.append(.circling) }
        if u.contains("RNP") { out.append(.rnpAR) }
        // `LNAV/VNAV DA` is typeset as `LNAV/` over `VNAV` with `DA` beside them. The slash alone settles it:
        // no other line prints one after LNAV, so a lost `VNAV` can never turn this DA into an LNAV MDA.
        if u.contains("LNAV/") {
            out.append(.baroVNAV)
            rest = rest.replacingOccurrences(of: "LNAV/", with: "").replacingOccurrences(of: "VNAV", with: "")
        } else if u.contains("/"), containsSubsequence(u, "LNAV"), containsSubsequence(u, "VNAV") {
            // When the two stacked lines share one swept band their characters come back INTERLEAVED:
            // `LVNNAAVV/`. An ordinary `LNAV MDA` has a single V and cannot spell VNAV.
            out.append(.baroVNAV)
            rest = rest.replacingOccurrences(of: "LNAV", with: "")
        }
        if rest.contains("LNAV") { out.append(.lnav) }
        if rest.contains("LPV") { out.append(.lpv) }
        if rest.hasPrefix("LPDA") || rest.hasPrefix("LPMDA") || rest == "LP" { out.append(.lp) }
        if rest.contains("GLS") { out.append(.gls) }
        if rest.contains("ILS") { out.append(.ils) }
        if rest.contains("LOC") || rest.contains("LDA") || rest.contains("SDF") { out.append(.localizer) }
        // The old non-precision lines share one row on overlay plates (`S-VOR/GPS 18`). All are MDAs.
        if out.isEmpty {
            if rest.contains("VOR") { return [.vor] }
            if rest.contains("NDB") { return [.ndb] }
            if rest.contains("GPS") { return [.gps] }
        }
        return out
    }

    /// Are `needle`'s characters present in `haystack`, in order but not necessarily together?
    static func containsSubsequence(_ haystack: String, _ needle: String) -> Bool {
        var it = haystack.makeIterator()
        for want in needle.prefix(32) {                           // bounded (rule 2)
            var found = false
            while let c = it.next() {                             // bounded by haystack (rule 2)
                if c == want { found = true; break }
            }
            if !found { return false }
        }
        return true
    }

    // MARK: conditional headings

    /// A caption is a wholly non-numeric all-caps line inside the band — a candidate heading fragment.
    static func captionFragment(_ row: [PlateWord], header: Header) -> String? {
        guard !row.contains(where: { isValueStart($0.text) }) else { return nil }     // `CIRCLING NA` is a line
        let text = PlateText.line(row).trimmingCharacters(in: .whitespaces)
        guard text.count >= 4 else { return nil }
        // Text beside the table can share the heading's line, digits and all. A short one starts well to the right.
        if minimumsNamed(in: text) > 0, let first = row.first, first.x0 < header.bandRight - header.pitch {
            return caption(row, header: header)
        }
        guard text.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789")) == nil else { return nil }
        let letters = text.filter { $0.isLetter }
        guard !letters.isEmpty, letters.allSatisfy({ $0.isUppercase }) else { return nil }
        // Must actually be inside the table, not a caption drifting in from the right-hand panels.
        guard let first = row.first, first.x0 < header.centers[0].1 + header.pitch else { return nil }
        return caption(row, header: header)
    }

    private static func caption(_ row: [PlateWord], header: Header) -> String {
        let inside = row.filter { $0.x0 < header.bandRight - header.pitch * 0.25 }
        return PlateText.line(inside).replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// Only a caption that states a CONDITION may open a conditional block. Without this, standing
    /// annotations — `AUTHORIZATION REQUIRED` over an RNP AR line, `INOPERATIVE TABLE DOES NOT APPLY` —
    /// would capture every row beneath them and hide the base minima behind a meaningless toggle.
    /// Matched against the SPACE-STRIPPED caption, because the sweep cannot always tell a typeset space
    /// from a wide letter and `APPROACH MINIMA WHEN…` can come back as one word.
    static func statesACondition(_ fragment: String) -> Bool {
        if namesACondition(fragment) { return true }
        let u = squash(fragment).uppercased()
        // Any other long caption between the rows is taken for a condition, unless it is one of these.
        let standing = ["AUTHORIZATION", "CERTIFICATION", "AIRCREW", "INOP", "IRL", "REIL", "TDZL", "RCLS", "RLLS", "RWY"]
        return u.filter(\.isLetter).count >= 8 && namedLines(u).isEmpty && !standing.contains { u.contains($0) }
    }

    static func namesACondition(_ fragment: String) -> Bool {
        let u = squash(fragment).uppercased()
        return minimumsNamed(in: u) > 0 || ["WHEN", "UNLESS", "WHILE", "DURING", "WITHOUT", "ALTIMETER"].contains { u.contains($0) }
    }

    /// Text with every space removed — the form in which swept and printed text can be compared.
    static func squash(_ s: String) -> String { s.filter { !$0.isWhitespace } }

    /// Recover a caption's real word spacing from the page's own prose.
    ///
    /// The character sweep reads the table in visual order but cannot reliably tell a typeset space from
    /// a wide letter, so a heading can arrive as `MINIMAWHENCONTROLTOWER`. The same words appear in the
    /// page's laid-out text with their spaces intact, so the squashed form is matched there and the
    /// spaced original returned. Falls back to the swept text, which is legible if ugly.
    static func respace(_ swept: String, using prose: String) -> String {
        respaced(swept, in: prose) ?? swept
    }

    /// The spaced form, or nil when the swept text does not appear in the prose at all.
    static func respaced(_ swept: String, in prose: String) -> String? {
        let needle = squash(swept)
        guard needle.count >= 4 else { return nil }
        var flat = ""
        var map: [String.Index] = []
        for i in prose.indices.prefix(20_000) {                   // bounded (rule 2)
            guard !prose[i].isWhitespace else { continue }
            flat.append(prose[i]); map.append(i)
        }
        guard let r = flat.range(of: needle) else { return nil }
        let lo = flat.distance(from: flat.startIndex, to: r.lowerBound)
        let hi = flat.distance(from: flat.startIndex, to: r.upperBound) - 1
        guard lo >= 0, hi < map.count, lo <= hi else { return nil }
        return String(prose[map[lo]...map[hi]]).trimmingCharacters(in: .whitespaces)
    }

    /// Turn `APPROACH MINIMA WHEN CONTROL TOWER REPORTS TALL VESSELS IN APPROACH AREA` into a question a
    /// pilot can answer with a button. This is item 25: the buried note becomes a control.
    static func question(from heading: String) -> String {
        let h = heading.trimmingCharacters(in: .whitespaces)
        if let r = h.range(of: "WHEN ", options: [.caseInsensitive]) {
            let cond = String(h[r.upperBound...]).lowercased()
            return sentence(cond) + "?"
        }
        return sentence(h.lowercased()) + "?"
    }

    private static func sentence(_ s: String) -> String {
        guard let f = s.first else { return s }
        return f.uppercased() + s.dropFirst()
    }

    /// The band ends at the city/airport identification line or the amendment stamp.
    static func isBandTerminator(_ text: String) -> Bool {
        let u = text.uppercased()
        if u.hasPrefix("AMDT") || u.hasPrefix("ORIG") { return true }
        // "BOSTON, MASSACHUSETTS" — a comma-separated place line, all caps, no digits.
        if u.contains(","), !u.contains("("), u.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789")) == nil,
           u.count > 8, u.filter({ $0.isLetter }).allSatisfy({ $0.isUppercase }) { return true }
        return false
    }

    /// `Amdt 3A 13JUN24` / `Orig-B 05SEP19` — the provenance line under the minima block.
    static func amendment(_ words: [PlateWord]) -> String? {
        let rows = PlateText.rows(words, tolerance: rowTolerance)
        for row in rows.prefix(400) {                             // bounded (rule 2)
            let text = PlateText.line(row)
            guard let r = text.range(of: #"\b(Amdt|AMDT|Orig|ORIG)[^A-Za-z]?[-\w]*\s+\d{2}[A-Z]{3}\d{2}"#,
                                     options: .regularExpression) else { continue }
            return String(text[r])
        }
        return nil
    }
}
