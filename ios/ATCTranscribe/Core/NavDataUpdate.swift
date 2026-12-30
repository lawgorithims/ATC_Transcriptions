import Foundation
import SQLite3

/// Where a bundled navigation database is read from, so a new AIRAC cycle can be installed without an
/// App Store build.
///
/// `cifp.sqlite` expires every 28 days and was frozen in the app bundle, which meant a pilot's only
/// route to current procedures was waiting for a release. Charts and plates already download; this
/// gives the coded procedures — the data the approach-activation sheet actually flies — the same path.
///
/// The contract is deliberately conservative, because the failure mode is a pilot holding NO procedure
/// data at all:
///
///   * The bundled copy is never removed. A downloaded database is an OVERRIDE, and any doubt about it
///     falls back to the bundle rather than to nothing.
///   * A download is verified BEFORE it is installed — it must open, carry a meta table with a readable
///     cycle, and satisfy the same corpus invariants the builder enforces. A truncated or corrupt file
///     never becomes the active database.
///   * Installation is atomic: the verified file is written under a new name and only then does the
///     slot's pointer move to it, so a crash mid-write cannot leave a half-written database in the
///     active slot — and the file being served is never replaced under a reader (see `installedURL`).
///   * An installed database that is OLDER than the bundled one is rejected. Shipping a newer bundle in
///     a later app release must not be silently undone by a stale download sitting in Application
///     Support.
enum NavDataUpdate {
    /// Datasets that can be overridden by a download.
    enum Dataset: String, CaseIterable {
        case cifp, apt, procedures, airspace

        var displayName: String {
            switch self {
            case .cifp:       return "Procedures"
            case .apt:        return "Airports"
            case .procedures: return "Approach plates"
            case .airspace:   return "Airspace"
            }
        }

        /// `procedures` and `airspace` are JSON, the others SQLite. `procedures` It is in here anyway because it is the
        /// dataset whose staleness BROKE A FEATURE OUTRIGHT: `Procedures.plateURL` interpolates the
        /// bundled cycle into https://aeronav.faa.gov/d-tpp/<cycle>/<pdf>, the FAA ages old cycles
        /// off, and so every approach plate in the app 404'd for 74 days with nothing reporting it.
        var fileExtension: String { self == .procedures || self == .airspace ? "json" : "sqlite" }

        /// The bundled fallback, always present.
        var bundledURL: URL? {
            Bundle.main.url(forResource: rawValue, withExtension: fileExtension, subdirectory: "nav")
                ?? Bundle.main.url(forResource: rawValue, withExtension: fileExtension)
        }
    }

    /// Application Support/NavData — outside Documents so it is not user-visible, and excluded from
    /// backup because it is reproducible from the network.
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("NavData", isDirectory: true)
    }

    // MARK: The installed slot — one file per install, named by a pointer

    // ⚠️ NEVER REPLACE OR DELETE A DATABASE A READER MAY HAVE OPEN. Apple's libsqlite3 does not keep
    // reading a file that changed under an open connection, the way POSIX would. On that connection's
    // next lock it notices that its path now names a different file, or that its own file is gone —
    // "vnode renamed / unlinked while in use" — and INVALIDATES the descriptor, so every later query
    // fails. `CIFP`, `Airways` and `AirportData` read a failed query as no rows. This file used to
    // install over one fixed `cifp.sqlite`, so taking an update, or reverting, while a downloaded cycle
    // was being served emptied every approach, SID, STAR and airway (and, for `apt`, every airport)
    // until the next launch — measured 2026-10-24, see
    // `NavDataUpdateTests.testAnUpdateTakenMidSessionLeavesTheOpenCycleReadable`. Renaming the old file
    // aside first does not help: the NEW file then sits at the path the connection holds.
    //
    // So every install gets a file of its own (`cifp-2611-1A2B3C4D.sqlite`), and `<dataset>.active` — a
    // one-line pointer, replaced atomically — names the one to serve. A superseded file stays on disk,
    // still readable by whoever has it open, until `pruneSuperseded` removes it at the next launch,
    // before any reader opens.

    /// The pointer naming the installed file to serve, or `bundled` after a revert.
    static func pointerURL(_ d: Dataset) -> URL { directory.appendingPathComponent("\(d.rawValue).active") }

    /// The fixed name every build before the pointer installed to. Still served when no pointer exists,
    /// so a cycle downloaded on an older build keeps working; pruned once a pointer supersedes it.
    static func legacyInstalledURL(_ d: Dataset) -> URL {
        directory.appendingPathComponent("\(d.rawValue).\(d.fileExtension)")
    }

    private static let bundledPointer = "bundled"

    private enum Pointer: Equatable { case unset, bundled, file(String) }

    private static func readPointer(_ d: Dataset) -> Pointer {
        guard let raw = try? String(contentsOf: pointerURL(d), encoding: .utf8) else { return .unset }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name == bundledPointer { return .bundled }
        // A bare name of this dataset's own shape, inside this directory: a pointer must never be able
        // to aim a reader anywhere else.
        guard isVersionedName(name, of: d) else { return .unset }
        return .file(name)
    }

    /// Aim the pointer. `Data.write(.atomic)` writes beside it and renames over it, and the pointer is
    /// read at resolve time, never held open — replacing it cannot disturb a connection.
    private static func writePointer(_ d: Dataset, _ value: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data((value + "\n").utf8).write(to: pointerURL(d), options: .atomic)
    }

    /// `<dataset>-<cycle>-<tag>.<ext>` — the shape `install` writes.
    private static func isVersionedName(_ name: String, of d: Dataset) -> Bool {
        !name.contains("/") && name.hasPrefix("\(d.rawValue)-") && name.hasSuffix(".\(d.fileExtension)")
    }

    /// The installed file for `d`: the one the pointer names, else a legacy install; nil when there is
    /// none (or after a revert).
    static func installedURL(_ d: Dataset) -> URL? {
        let fm = FileManager.default
        switch readPointer(d) {
        case .bundled:
            return nil
        case .file(let name):
            let url = directory.appendingPathComponent(name)
            return fm.fileExists(atPath: url.path) ? url : nil
        case .unset:
            let legacy = legacyInstalledURL(d)
            return fm.fileExists(atPath: legacy.path) ? legacy : nil
        }
    }

    /// Delete every installed copy the pointer no longer names — the files an install or a revert
    /// superseded during an earlier session. Runs from `activationOnce`, before any reader resolves,
    /// which is the one moment nothing can have one of them open.
    static func pruneSuperseded() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for d in Dataset.allCases {
            let pointer = readPointer(d)
            let keep: String?
            switch pointer {
            case .unset: keep = legacyInstalledURL(d).lastPathComponent   // a legacy install is still served
            case .bundled: keep = nil
            case .file(let name): keep = name
            }
            for f in files where f.lastPathComponent != keep && isInstalledCopy(f, of: d) {   // bounded by the listing
                try? fm.removeItem(at: f)
            }
            if pointer == .bundled { try? fm.removeItem(at: pointerURL(d)) }  // nothing left to override
        }
    }

    /// A copy of `d` that `install` (or an older build's install) wrote, including an interrupted one.
    private static func isInstalledCopy(_ f: URL, of d: Dataset) -> Bool {
        let name = f.lastPathComponent
        let partial = ".\(d.fileExtension).incoming"
        if name == legacyInstalledURL(d).lastPathComponent { return true }
        if name.hasSuffix(partial) { return name.hasPrefix("\(d.rawValue)") }
        return isVersionedName(name, of: d)
    }

    // MARK: Which of the server's files a copy is

    // A cycle can be published again with corrections. The new file has the same cycle and the same dates, so its hash
    // is the only thing that tells it from the copy here. Kept beside the copies, by file name.

    private static var serverFilesURL: URL { directory.appendingPathComponent("server-files.json") }
    private static let serverFilesLock = NSLock()

    /// Its name within `directory`. nil for a file that is not one of ours, such as the copy in the app.
    private static func recordKey(_ url: URL) -> String? {
        switch url.deletingLastPathComponent().standardizedFileURL.path {
        case directory.standardizedFileURL.path: return url.lastPathComponent
        case stagedDirectory.standardizedFileURL.path: return "staged/" + url.lastPathComponent
        default: return nil
        }
    }

    private static func serverFiles() -> [String: String] {
        guard let data = try? Data(contentsOf: serverFilesURL) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    /// The SHA-256 the server gave for this copy. nil for one built into the app, built here from the FAA's files, or
    /// installed before this was recorded.
    static func serverSHA(_ url: URL) -> String? {
        serverFilesLock.lock(); defer { serverFilesLock.unlock() }
        return recordKey(url).flatMap { serverFiles()[$0] }
    }

    static func recordServerSHA(_ sha: String, for url: URL) {
        guard let key = recordKey(url) else { return }
        serverFilesLock.lock(); defer { serverFilesLock.unlock() }
        let fm = FileManager.default
        var all = serverFiles().filter { fm.fileExists(atPath: directory.appendingPathComponent($0.key).path) }
        all[key] = sha.lowercased()
        do { try JSONEncoder().encode(all).write(to: serverFilesURL, options: .atomic) }
        catch { NSLog("Obelisk: could not record which nav file %@ is — %@", key, "\(error)") }
    }

    /// Put a verified download in the staging slot. The copy that waits there now, for whatever cycle, goes only once
    /// this one is in place: it is good, and there may be no connection when its day comes.
    static func park(_ file: URL, as d: Dataset, cycle: String, sha256: String) throws {
        let fm = FileManager.default, slot = stagedURL(d, cycle: cycle)
        try fm.createDirectory(at: stagedDirectory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: slot.path) { _ = try fm.replaceItemAt(slot, withItemAt: file) } else { try fm.moveItem(at: file, to: slot) }
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var out = slot; try? out.setResourceValues(values)
        recordServerSHA(sha256, for: slot)
        for old in (try? fm.contentsOfDirectory(at: stagedDirectory, includingPropertiesForKeys: nil)) ?? []
        where old.lastPathComponent != slot.lastPathComponent && old.lastPathComponent.hasPrefix("\(d.rawValue)-") {
            try? fm.removeItem(at: old)
        }
    }

    /// Where a cycle downloaded AHEAD of its effective date waits.
    ///
    /// WHY IT NEEDS ITS OWN SLOT, UNLIKE CHART PACKS. A staged chart pack can live in the ordinary
    /// chart directory under the next cycle's filename, because `localURL` keys off the catalog's
    /// cycle and simply will not look at it until the manifest rolls. Nav data has no such name: there
    /// is ONE installed slot per dataset, and `activeURL` serves whatever it names. So an early download
    /// cannot be installed — `verify` refuses `.notYetEffective`, correctly, because a file sitting at
    /// the live path is a file that will be served. It waits here instead, and `activateStagedIfDue`
    /// installs it through the ordinary verified path on the morning it becomes legal.
    ///
    /// In Application Support, NOT caches: this is held for up to 28 days, and iOS purges caches under
    /// storage pressure — which would quietly undo the pre-download the pilot is relying on.
    static var stagedDirectory: URL { directory.appendingPathComponent("staged", isDirectory: true) }

    static func stagedURL(_ d: Dataset, cycle: String) -> URL {
        stagedDirectory.appendingPathComponent("\(d.rawValue)-\(cycle).\(d.fileExtension)")
    }

    /// The staged file for `d`, whatever cycle it is, or nil when nothing is waiting.
    static func stagedFile(_ d: Dataset) -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: stagedDirectory, includingPropertiesForKeys: nil) else { return nil }
        return files.first {
            $0.lastPathComponent.hasPrefix("\(d.rawValue)-") && $0.pathExtension == d.fileExtension
        }
    }

    /// The cycle waiting in the staging slot for `d`, read from the file's own provenance rather than
    /// its name — the name is a convenience, the `meta` table is the claim.
    static func stagedCycle(_ d: Dataset) -> String? {
        guard let f = stagedFile(d) else { return nil }
        let c = readCycle(f)
        return c.isEmpty ? nil : c
    }

    static func removeStaged(_ d: Dataset) {
        if let f = stagedFile(d) { try? FileManager.default.removeItem(at: f) }
    }

    /// Install any staged cycle that has now taken effect, and return what was activated.
    ///
    /// Idempotent and safe to call on every launch: a staged file that is not due yet is left alone,
    /// and one that is due goes through the FULL `install` — including the effective-date check it was
    /// staged to avoid, which by then passes honestly. If the device could not write it, it stays for
    /// the next launch: it is good, and there may be no connection to get it again. Refused for any other
    /// reason, it is removed rather than retried forever; a staged database that cannot pass verification is not
    /// going to start passing, and keeping it would hold disk and hide the ordinary download path.
    ///
    /// ⚠️ CALL THIS BEFORE ANY READER OPENS. `activeURL` is resolved once per launch per reader
    /// (`CIFP.dbHandle`, `Airways.dbHandle`, `Procedures.dataStore`), so a cycle activated after a
    /// reader has already resolved takes effect on the NEXT launch — correct, but a day late.
    @discardableResult
    static func activateStagedIfDue(asOf now: Date = Date()) -> [Dataset] {
        var activated: [Dataset] = []
        for d in Dataset.allCases {
            guard let staged = stagedFile(d) else { continue }
            guard !isNotYetEffective(staged, asOf: now) else { continue }      // still waiting
            // The pilot can have installed this cycle, corrected, or a later one since it was staged.
            if isSuperseded(staged, d) { removeStaged(d); continue }
            // Only the server's files are ever staged, so one with no record is still known to be the server's.
            let sha = serverSHA(staged) ?? NavDataLibrary.sha256(of: staged)
            if let bad = install(from: staged, as: d, asOf: now, serverSHA: sha) {
                NSLog("Obelisk: staged %@ could not be activated — %@", d.rawValue, bad.reason)
                if bad == .storage { continue }
            } else {
                activated.append(d)
            }
            try? FileManager.default.removeItem(at: staged)
        }
        return activated
    }

    /// Is the installed copy of the same cycle as this staged one, or of a later one? A cycle is only installed
    /// once it is in force and only staged before that, so the installed copy came after it.
    private static func isSuperseded(_ staged: URL, _ d: Dataset) -> Bool {
        guard let installed = installedURL(d) else { return false }
        let mine = meta(installed)["effective"] ?? "", waiting = meta(staged)["effective"] ?? ""
        return !mine.isEmpty && !waiting.isEmpty && mine >= waiting     // ISO dates compare lexically
    }

    /// The database to actually open: a verified download when one is installed, else the bundle.
    ///
    /// Called once per launch from each reader's lazy `open()`, so a swap takes effect on the next
    /// launch rather than under a query already in flight.
    static func activeURL(_ d: Dataset) -> URL? {
        _ = activationOnce
        if let installed = installedURL(d),
           !readCycle(installed).isEmpty,
           !isOlderThanBundle(installed, d),
           // Re-checked at READ time, not just at install: a cycle staged ahead of its effective date
           // would otherwise go live the moment it was written. Checking here means a pre-staged cycle
           // simply starts being used on the morning it becomes legal, with no further download.
           !isNotYetEffective(installed) {
            return installed
        }
        return d.bundledURL
    }

    /// Promote any pre-downloaded cycle that has become effective, exactly once per process, BEFORE
    /// the first reader resolves.
    ///
    /// WHY IT HANGS OFF `activeURL` RATHER THAN APP LAUNCH. The three readers resolve their database
    /// once each, lazily, on first query (`CIFP.dbHandle`, `Airways.dbHandle`, `Procedures.dataStore`)
    /// — and the first of those queries can happen during `AppModel.init`, before any code a launch
    /// hook could reasonably live in has run. An activation that loses that race is not wrong, but it
    /// is a day late: the pilot flies the previous cycle for one more session, on the one morning the
    /// new one matters. Hanging it off the read path makes the ordering a property of the code rather
    /// than of startup sequencing, and a `static let` is initialised exactly once, thread-safely.
    ///
    /// Costs one directory listing per launch when nothing is staged, which is every launch but three
    /// or four a year. Nothing here calls back into `activeURL`, so there is no initialisation cycle.
    private static let activationOnce: Void = {
        _ = activateStagedIfDue()
        pruneSuperseded()                   // after promoting, so a superseded copy goes this launch
        return ()
    }()

    /// Cycle identifier from a database's `meta` table, or "" if it has none.
    static func readCycle(_ url: URL) -> String {
        meta(url)["cycle"] ?? ""
    }

    private static let jsonMetaLock = NSLock()
    nonisolated(unsafe) private static var jsonMeta: [String: [String: String]] = [:]

    static func meta(_ url: URL) -> [String: String] {
        // procedures.json keeps its provenance as top-level `cycle`/`from`/`to` rather than a meta
        // table. Normalised to the same keys the SQLite path returns so every caller —
        // `isOlderThanBundle`, `isNotYetEffective`, `activeURL`, the Downloads row — is unchanged.
        if url.pathExtension == "json" {
            // Asked several times per launch and on every redraw of Downloads, of files over a megabyte. The
            // stamp is path, size and time: an installed file is never rewritten, but tests rewrite theirs.
            let at = try? FileManager.default.attributesOfItem(atPath: url.path)
            let stamp = "\(url.path)|\(at?[.size] ?? "")|\((at?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
            jsonMetaLock.lock(); let hit = jsonMeta[stamp]; jsonMetaLock.unlock()
            if let hit { return hit }
            guard let d = try? Data(contentsOf: url),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return [:] }
            var m: [String: String] = [:]
            if let c = o["cycle"] as? String, !c.isEmpty { m["cycle"] = c }
            if let f = o["from"] as? String, !f.isEmpty { m["effective"] = f }
            if let t = o["to"] as? String, !t.isEmpty { m["expires"] = t }
            jsonMetaLock.lock(); defer { jsonMetaLock.unlock() }
            if jsonMeta.count >= 32 { jsonMeta.removeAll() }
            jsonMeta[stamp] = m
            return m
        }
        var out: [String: String] = [:]
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT key, value FROM meta", -1, &st, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(st) }
        while sqlite3_step(st) == SQLITE_ROW, out.count < 64 {          // bounded (rule 2)
            guard let k = sqlite3_column_text(st, 0), let v = sqlite3_column_text(st, 1) else { continue }
            out[String(cString: k)] = String(cString: v)
        }
        return out
    }

    /// A downloaded database that predates the bundled one is rejected: a later app release ships a
    /// newer bundle, and a stale download must not silently undo it.
    static func isOlderThanBundle(_ url: URL, _ d: Dataset) -> Bool {
        guard let bundled = d.bundledURL else { return false }
        let a = meta(url)["effective"] ?? "", b = meta(bundled)["effective"] ?? ""
        guard !a.isEmpty, !b.isEmpty else { return false }              // undated: don't guess
        return a < b                                                    // ISO dates compare lexically
    }

    /// Why a candidate database was rejected, for the log and the UI.
    enum Rejection: String {
        case unopenable, noMeta, noCycle, failsInvariants, olderThanBundle, notYetEffective, storage
        var reason: String {
            switch self {
            case .unopenable:      return "the file is not a readable database"
            case .noMeta:          return "it carries no provenance"
            case .noCycle:         return "it carries no cycle identifier"
            case .failsInvariants: return "its contents failed the integrity checks"
            case .olderThanBundle: return "it is older than the data already built in"
            case .notYetEffective: return "its cycle has not taken effect yet"
            case .storage:         return "it could not be written to this device. Storage may be full"
            }
        }
    }

    /// Is this database's cycle not yet in force?
    ///
    /// ⚠️ THE FAA PUBLISHES A CYCLE WEEKS BEFORE IT TAKES EFFECT. CIFP_261029.zip was downloadable on
    /// 2026-10-19, ten days before 2026-10-29. Everything else in this file — `isOlderThanBundle`,
    /// `activeURL`, and the currency banner — reasons about `expires` and about being too OLD. Nothing
    /// looked at `effective`, so an automated job that simply fetched "the newest cycle the FAA has
    /// posted" would install procedures that are not legal to fly yet, and the app would show them as
    /// current with no warning. Flying next cycle's approach today is a worse error than flying last
    /// cycle's, because the pilot has no reason to suspect it.
    ///
    /// Compared in UTC against the cycle boundary the FAA actually uses (0901Z), not local midnight, so
    /// the swap happens at the real cutover wherever the aircraft is. Undated databases are not guessed
    /// at — `isOlderThanBundle` already takes that position.
    static func isNotYetEffective(_ url: URL, asOf now: Date = Date()) -> Bool {
        guard let eff = meta(url)["effective"], !eff.isEmpty else { return false }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        let f = DateFormatter()
        f.calendar = cal; f.timeZone = cal.timeZone
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: eff) else { return false }           // unparseable: don't guess
        return now < d.addingTimeInterval(9 * 3600 + 60)                // 0901Z on the effective date
    }

    /// Verify a candidate BEFORE it replaces anything. Mirrors the builder's own self-checks, so a file
    /// that was truncated in transit, or built by a broken pipeline, never becomes the active database.
    /// `allowNotYetEffective` is for the STAGING path only: a cycle downloaded ahead of time has to
    /// pass every other check at download time (that is the point of checking it then), but failing it
    /// for not having started yet would make pre-downloading impossible. It is re-checked, without the
    /// exemption, by `install` when the staged file is activated — and by `activeURL` on every launch.
    /// `asOf` exists so a caller that reasons about a clock can hand the SAME clock to the check that
    /// acts on it. `activateStagedIfDue(asOf:)` decides a file is due and then calls `install`, whose
    /// verify re-checks the effective date — against `Date()` if it has no choice, which is a function
    /// that accepts a clock and then ignores it at the one step that matters.
    static func verify(_ url: URL, as d: Dataset, allowNotYetEffective: Bool = false,
                       asOf now: Date = Date()) -> Rejection? {
        if d == .procedures || d == .airspace {
            return verifyJSON(url, as: d, allowNotYetEffective: allowNotYetEffective, asOf: now)
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return .unopenable }
        defer { sqlite3_close(db) }
        // sqlite3_open defers header validation to the first read, so a truncated download — or any
        // file at all — "opens" successfully. Touch the schema so a junk file is reported as what it is
        // rather than as a database that merely lacks provenance.
        guard count(db, "SELECT COUNT(*) FROM sqlite_master") >= 0 else { return .unopenable }

        let m = meta(url)
        guard !m.isEmpty else { return .noMeta }
        guard !(m["cycle"] ?? "").isEmpty else { return .noCycle }
        if isOlderThanBundle(url, d) { return .olderThanBundle }
        if !allowNotYetEffective, isNotYetEffective(url, asOf: now) { return .notYetEffective }

        // The same invariants navdb.py verifies, so a database that would have failed the build cannot
        // pass here either. Every one of these was a real defect at some point in this project's life.
        let checks: [(String, Int)]
        switch d {
        case .cifp:
            checks = [("SELECT COUNT(*) FROM procedure", 1),
                      ("SELECT COUNT(*) FROM leg", 1),
                      // one published missed-approach point per approach, and one final approach fix
                      ("SELECT COUNT(*) FROM leg WHERE substr(wp_desc,4,1)='M'", 1),
                      ("SELECT COUNT(*) FROM leg WHERE substr(wp_desc,4,1)='F'", 1)]
        case .apt:
            checks = [("SELECT COUNT(*) FROM airport", 1),
                      ("SELECT COUNT(*) FROM runway_end", 1),
                      ("SELECT COUNT(*) FROM frequency", 1)]
        case .procedures, .airspace:
            // Unreachable — `verify` hands these to `verifyJSON` before opening SQLite.
            // Spelled out rather than covered by a `default:` on purpose: a `default` here would
            // silently absorb the NEXT dataset someone adds, letting it install having had no corpus
            // check at all, which is the one thing this function exists to prevent.
            return verifyJSON(url, as: d, allowNotYetEffective: allowNotYetEffective, asOf: now)
        }
        for (sql, atLeast) in checks {
            guard count(db, sql) >= atLeast else { return .failsInvariants }
        }
        if d == .cifp {
            // A procedure with no legs is a named, selectable path with nothing to fly.
            guard count(db, "SELECT COUNT(*) FROM procedure p WHERE NOT EXISTS"
                        + "(SELECT 1 FROM leg WHERE procedure_id=p.id)") == 0 else { return .failsInvariants }
        }
        return nil
    }

    /// The JSON sibling of `verify`. Same contract, different shape of corpus check.
    ///
    /// The invariant that matters is NOT "is this valid JSON" — a truncated download usually is not,
    /// and `JSONSerialization` catches that. It is that the file describes a usable plate index:
    /// provenance that can be dated, and enough airports to be the real thing rather than a stub. A
    /// 3,197-airport index silently replaced by one holding four would leave most of the country with
    /// no plates and nothing saying why.
    private static func verifyJSON(_ url: URL, as d: Dataset, allowNotYetEffective: Bool = false,
                                   asOf now: Date = Date()) -> Rejection? {
        guard let data = try? Data(contentsOf: url),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return .unopenable }
        let m = meta(url)
        guard !m.isEmpty else { return .noMeta }
        guard !(m["cycle"] ?? "").isEmpty else { return .noCycle }
        if d == .airspace {
            // Empty reads as clear, so a thinned layer is refused by kind: a fetch has silently lost every
            // special-use area before (`Tools/build_sua.py`).
            var n: [String: Int] = [:]
            for f in o["features"] as? [[String: Any]] ?? [] {
                guard let c = f["c"] as? String, (f["bb"] as? [Double])?.count == 4,
                      (f["r"] as? [Any])?.isEmpty == false else { return .failsInvariants }
                n[c, default: 0] += 1
            }
            let cls = ["B", "C"].map { n[$0] ?? 0 }
            // "D" is Class D and also the SUA code for a danger area; there are 550+ of the former.
            guard cls.allSatisfy({ $0 >= 200 }), (n["D"] ?? 0) >= 300,
                  (n["MOA"] ?? 0) >= 300, (n["R"] ?? 0) >= 300, (n["W"] ?? 0) >= 80, (n["P"] ?? 0) >= 5, (n["A"] ?? 0) >= 10,
                  (n["TFR"] ?? 0) >= 1
            else { return .failsInvariants }
        } else {
            guard let airports = o["airports"] as? [String: Any], airports.count >= 1000 else { return .failsInvariants }
        }
        if isOlderThanBundle(url, d) { return .olderThanBundle }
        if !allowNotYetEffective, isNotYetEffective(url, asOf: now) { return .notYetEffective }
        return nil
    }

    /// Install a verified database atomically. Returns the rejection when it was refused. `serverSHA` is given for a
    /// file that came from the server, and is how a later correction of the same cycle is recognized.
    @discardableResult
    static func install(from staged: URL, as d: Dataset, asOf now: Date = Date(), serverSHA: String? = nil) -> Rejection? {
        if let bad = verify(staged, as: d, asOf: now) {
            NSLog("Obelisk: nav update REFUSED for %@ — %@", d.rawValue, bad.reason)
            return bad
        }
        let fm = FileManager.default
        var written: [URL] = []            // what to clear up if this fails part way; no reader has it open
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            // A name no reader can be holding: unique per install, even reinstalling the same cycle.
            let cycle = readCycle(staged).filter { $0.isLetter || $0.isNumber }
            let name = "\(d.rawValue)-\(cycle)-\(UUID().uuidString.prefix(8)).\(d.fileExtension)"
            assert(isVersionedName(name, of: d), "install: wrote a name the pointer would refuse")
            let dest = directory.appendingPathComponent(name)
            let tmp = dest.appendingPathExtension("incoming")
            written = [tmp, dest]
            try fm.copyItem(at: staged, to: tmp)
            try fm.moveItem(at: tmp, to: dest)
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            var d2 = dest; try? d2.setResourceValues(values)
            if let serverSHA { recordServerSHA(serverSHA, for: dest) }
            // The switch is the pointer alone. A crash before it lands leaves the previous cycle served
            // and an orphan for `pruneSuperseded`; the file it supersedes is not touched at all.
            try writePointer(d, name)
            NSLog("Obelisk: nav update INSTALLED %@ cycle %@", d.rawValue, readCycle(dest))
            return nil
        } catch {
            NSLog("Obelisk: nav update FAILED to install %@ — %@", d.rawValue, "\(error)")
            for f in written { try? fm.removeItem(at: f) }
            return .storage                // the file itself passed; only the writing failed
        }
    }

    /// Drop a downloaded override and go back to the bundled data.
    static func revertToBundled(_ d: Dataset) {
        // Deleting the file here would invalidate a connection still reading it (see `installedURL`);
        // `pruneSuperseded` removes it at the next launch.
        do {
            try writePointer(d, bundledPointer)
        } catch {
            NSLog("Obelisk: nav update could not revert %@ — %@", d.rawValue, "\(error)")
            return
        }
        NSLog("Obelisk: nav update reverted %@ to the bundled copy", d.rawValue)
    }

    /// Is this dataset currently being served from a download rather than the bundle?
    static func isOverridden(_ d: Dataset) -> Bool {
        guard let installed = installedURL(d) else { return false }
        return activeURL(d)?.path == installed.path
    }

    private static func count(_ db: OpaquePointer?, _ sql: String) -> Int {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int(st, 0)) : -1
    }
}
