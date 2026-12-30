import Foundation

/// Reading and writing the files a pilot cannot get back: the logbook, the notes, the recorder's copies.
/// Every step answers, because "no file" and "a file that did not open" must never look the same.
enum StoredFile {
    enum Contents { case missing, unreadable, data(Data) }

    static func read(_ url: URL) -> Contents {
        do { return .data(try Data(contentsOf: url)) } catch let e as CocoaError
            where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile { return .missing } catch {
            NSLog("Obelisk: could not read %@ — %@", url.lastPathComponent, "\(error)")
            return .unreadable
        }
    }

    /// True only when the whole file is on disk under its own name.
    static func write(_ data: Data, to url: URL) -> Bool {
        do { try data.write(to: url, options: .atomic) } catch {
            NSLog("Obelisk: could not write %@ — %@", url.lastPathComponent, "\(error)")
            return false
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        return size == data.count
    }

    /// Keep a copy of a damaged file under a name nothing writes to. The original stays until the next
    /// save replaces it, so being closed half way loses nothing; a copy already made is not made twice.
    static func copyAside(_ url: URL) -> Bool {
        if asides(of: url).contains(where: { FileManager.default.contentsEqual(atPath: $0.path, andPath: url.path) }) {
            return true
        }
        do { try FileManager.default.copyItem(at: url, to: asideURL(for: url)); return true } catch {
            NSLog("Obelisk: could not copy %@ aside — %@", url.lastPathComponent, "\(error)")
            return false
        }
    }

    /// Rename a file out of the way. Needs no space, and works on a file that will not open.
    static func moveAside(_ url: URL) -> Bool {
        do { try FileManager.default.moveItem(at: url, to: asideURL(for: url)); return true } catch {
            NSLog("Obelisk: could not move %@ aside — %@", url.lastPathComponent, "\(error)")
            return false
        }
    }

    /// Copies set aside from `url`, at this launch or an earlier one.
    static func asides(of url: URL) -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(),
                                                                includingPropertiesForKeys: nil)) ?? []
        let prefix = url.deletingPathExtension().lastPathComponent + ".unreadable-"
        return all.filter { $0.lastPathComponent.hasPrefix(prefix) }
    }

    // A notice about an old copy can be put away for good; a new copy has a new name and is told again.
    private static func seenKey(_ url: URL) -> String { "atc.store.asideSeen.\(url.lastPathComponent)" }
    static func hasUnseenAside(of url: URL) -> Bool {
        asides(of: url).contains { !UserDefaults.standard.bool(forKey: seenKey($0)) }
    }
    static func markAsidesSeen(of url: URL) {
        for u in asides(of: url) { UserDefaults.standard.set(true, forKey: seenKey(u)) }   // bounded by the listing
    }

    private static func asideURL(for url: URL) -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        let name = "\(url.deletingPathExtension().lastPathComponent).unreadable-\(f.string(from: Date()))-"
            + "\(UUID().uuidString.prefix(4)).\(url.pathExtension)"
        return url.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// A row that may not decode. One bad row then costs that row and not the whole file.
    struct Row<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) { value = try? T(from: decoder) }
    }

    /// The rows that decode, and how many did not. nil when the file is not a list at all.
    static func rows<T: Decodable>(_ type: T.Type, from data: Data) -> (good: [T], bad: Int)? {
        if let all = try? JSONDecoder().decode([T].self, from: data) { return (all, 0) }
        guard let some = try? JSONDecoder().decode([Row<T>].self, from: data) else { return nil }
        let good = some.compactMap(\.value)
        return (good, some.count - good.count)
    }
}

/// The flight logbook: every saved flight, newest first, as one JSON file under Documents/Logbook. Mirrors
/// NotesStore's on-disk pattern, but takes an injectable directory so it's unit-testable (NotesStore
/// hardcodes Documents and can't be tested — deliberately NOT copied).
@MainActor final class Logbook: ObservableObject {
    @Published private(set) var flights: [LoggedFlight] = []
    /// What went wrong reading the logbook, for the pilot. While `blocked`, an empty list means "not read".
    @Published private(set) var loadProblem: String?
    /// An edit or a delete that did not reach the disk, for the pilot. nil once a save works. A failed
    /// `add` is not told here: its caller still holds the flight and says so where the pilot is looking.
    @Published private(set) var saveProblem: String?
    /// The file is there but was not read and has no copy, so nothing may be written over it.
    private(set) var blocked = false
    /// An edit is in memory only; `retry` writes it when it can.
    private var unsaved = false

    /// Flights past this many keep every figure and note, but a lighter trail (`thinnedTrail` points).
    static let maxFlights = 500
    static let thinnedTrail = 200
    private let dir: URL
    private var fileURL: URL { dir.appendingPathComponent("flights.json") }

    /// The sync clock for each flight, and the only home for a deleted flight's tombstone.
    /// See `Logbook+Sync.swift`.
    let ledger: SyncLedger

    /// A caller that hands over a scratch `directory` gets a scratch `ledger` beside it unless it says
    /// otherwise, so a test can never write sync clocks into the real container or leak them into the
    /// next test. The app passes neither and gets Documents plus the shared ledger.
    init(directory: URL? = nil, ledger: SyncLedger? = nil) {
        let resolved = directory ?? Logbook.defaultDir
        dir = resolved
        self.ledger = ledger ?? (directory == nil ? .shared : SyncLedger(directory: resolved))
        try? FileManager.default.createDirectory(at: resolved, withIntermediateDirectories: true)
        load()
    }

    /// Insert a finished flight (clamps its detail breadcrumb). True only when it is on disk; when false
    /// the list is unchanged, so the caller must keep its own copy and can simply try again.
    /// An id already here is replaced: a flight offered again after a crash is the same flight.
    @discardableResult
    func add(_ flight: LoggedFlight) -> Bool {
        assert(flight.endedAt >= flight.startedAt, "add: end before start")
        guard ready() else { return false }
        var f = flight
        if f.breadcrumb.count > LoggedFlight.maxBreadcrumb {
            f = f.withBreadcrumb(Array(f.breadcrumb.prefix(LoggedFlight.maxBreadcrumb)))
        }
        let next = Self.thinned([f] + flights.filter { $0.id != f.id })
        guard write(next) else { return false }
        flights = next
        ledger.touch(.flight, f.id.uuidString)
        return true
    }

    /// Never drops a flight. Past the cap the oldest ones keep a thinner trail, which bounds the file.
    private static func thinned(_ list: [LoggedFlight]) -> [LoggedFlight] {
        guard list.count > maxFlights else { return list }
        var out = list
        for i in maxFlights..<out.count where out[i].breadcrumb.count > thinnedTrail + 1 {   // +1: the kept last point
            out[i] = out[i].withBreadcrumb(FlightRecorder.downsampled(out[i].breadcrumb, to: thinnedTrail))
        }
        assert(out.count == list.count, "thinned: dropped a flight")
        return out
    }

    /// False when the change did not reach the disk; the flight then stays in the list.
    @discardableResult
    func delete(_ id: UUID) -> Bool {
        guard ready() else { saveProblem = "Not deleted. The logbook could not be opened."; return false }
        let next = flights.filter { $0.id != id }
        guard write(next) else {
            saveProblem = "Not deleted. Storage may be full. Free some space and try again."
            return false
        }
        flights = next
        // A tombstone, not a forgetting: an id this app simply stops mentioning is indistinguishable
        // from one it has never seen, and the next sync would fetch the flight back from the cloud.
        ledger.markDeleted(.flight, id.uuidString)
        return true
    }

    /// Replace a flight (edited aircraft / notes), keeping newest-first order. When the write fails the
    /// edit stays in memory, is written by the next save that works, and `saveProblem` says so. While
    /// `blocked` the edit is not taken in at all: `saveProblem` says so and the caller must keep it.
    @discardableResult
    func update(_ flight: LoggedFlight) -> Bool {
        guard ready() else { saveProblem = "Not saved. The logbook could not be opened."; return false }
        guard let i = flights.firstIndex(where: { $0.id == flight.id }) else { return false }
        flights[i] = flight
        flights.sort { $0.startedAt > $1.startedAt }
        ledger.touch(.flight, flight.id.uuidString)
        return writeEdits()
    }

    /// Try again what failed: a file that would not open, or an edit that was not written. Called when
    /// the app comes and goes; costs nothing when all is well.
    func retry() {
        guard ready(), unsaved else { return }
        _ = writeEdits()
    }

    /// The pilot has read the notices. One that is still true (not opened, not written) stays.
    func dismissProblems() {
        if !unsaved { saveProblem = nil }
        guard !blocked, loadProblem != nil else { return }
        StoredFile.markAsidesSeen(of: fileURL)
        loadProblem = nil
    }

    // MARK: Sync

    /// This store's side of a sync pass: every live flight, plus the ledger's tombstones.
    ///
    /// A flight with no ledger entry — i.e. every flight in a logbook that predates this feature —
    /// takes its clock from `endedAt`. That is immutable, meaningful, and **identical on every
    /// device**, which is what makes the first sync of an existing library converge instead of
    /// letting whichever iPad synced second overwrite the other.
    func syncRecords() -> [SyncRecord] {
        let live: [SyncRecord] = flights.compactMap { f in
            guard let payload = try? SyncCoding.encoder.encode(f) else { return nil }
            return SyncRecord(id: f.id.uuidString, kind: .flight,
                              modifiedAt: ledger.clock(.flight, f.id.uuidString, fallback: f.endedAt),
                              payload: payload)
        }
        return live + ledger.tombstones(.flight)
    }

    /// Write merged records in. Tombstones are deletions; everything else is an upsert by id.
    ///
    /// ⚠️ `Self.maxFlights` is NOT applied here, and that is deliberate. The cap bounds what this app
    /// *creates* (500 × ~100 KB of breadcrumb). Applying it to merged records would drop the oldest
    /// flights the cloud holds, and then — because a flight absent from the store is "remote only" on
    /// the next pass — fetch and drop them again on every sync, forever. Two devices that each filled
    /// the cap with different flights can therefore exceed it once merged.
    /// False when the records are not on disk. Nothing is then changed in memory either, or the next pass
    /// would find them already here and move the sync token past records this device never stored.
    @discardableResult
    func applySynced(_ records: [SyncRecord]) -> Bool {
        guard ready() else { return false }      // no clocks adopted either: these records were not taken in
        // `uniquingKeysWith`, not `uniqueKeysWithValues`: the latter traps on a duplicate id, and this
        // dictionary is built from a decoded file. A corrupt flights.json must degrade, not crash.
        var byID = Dictionary(flights.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for r in records {
            guard let uuid = UUID(uuidString: r.id) else {
                assertionFailure("applySynced: non-UUID flight id \(r.id)")
                continue
            }
            if r.deleted {
                byID[uuid] = nil
            } else if let payload = r.payload,
                      let f = try? SyncCoding.decoder.decode(LoggedFlight.self, from: payload) {
                byID[uuid] = f
            }
        }
        let next = byID.values.sorted { $0.startedAt > $1.startedAt }
        guard write(next) else { return false }
        flights = next
        // Adopt the clocks the merge settled on, or the next pass reads these same records as
        // locally-newer and pushes them straight back up.
        ledger.adopt(records)
        return true
    }

    /// How the coordinator talks to this store.
    var syncAdapter: SyncCoordinator.StoreAdapter {
        SyncCoordinator.StoreAdapter(kind: .flight,
                                     localRecords: { [weak self] in self?.syncRecords() ?? [] },
                                     apply: { [weak self] in self?.applySynced($0) ?? false })
    }

    // MARK: persistence

    /// Every branch but "no file" either has the rows, has kept a copy, or blocks writing.
    private func load() {
        blocked = false; loadProblem = nil
        switch StoredFile.read(fileURL) {
        case .missing:
            break
        case .unreadable:                  // may open later (a locked device), so it is left where it is
            blocked = true
            loadProblem = "The logbook could not be opened. It has not been changed. "
                + "New flights cannot be added until it opens. Close the app and open it again."
            return
        case .data(let d):
            let rows = StoredFile.rows(LoggedFlight.self, from: d)
            flights = (rows?.good ?? []).sorted { $0.startedAt > $1.startedAt }
            if rows?.bad != 0 { setAside(lost: rows?.bad); return }
        }
        if StoredFile.hasUnseenAside(of: fileURL) {
            loadProblem = "Some earlier flights could not be read. " + Self.keptText
        }
    }

    /// The file holds something that did not decode. Copy it before anything can be written over it.
    private func setAside(lost: Int?) {
        let what = lost.map { $0 == 1 ? "1 flight could not be read. " : "\($0) flights could not be read. " }
            ?? "The saved logbook could not be read. "
        guard StoredFile.copyAside(fileURL) else {
            blocked = true
            loadProblem = what + "The file has not been changed. New flights cannot be added until a copy "
                + "of it can be made. Free some space, then open the app again."
            return
        }
        loadProblem = what + Self.keptText
    }

    private static let keptText = "The original file is kept on this device, in the Logbook folder."

    /// May the file be written? Tries once more to open it if it would not open before.
    private func ready() -> Bool {
        if blocked { load() }
        return !blocked                    // `loadProblem` says why
    }

    private func write(_ list: [LoggedFlight]) -> Bool {
        guard !blocked, let d = try? JSONEncoder().encode(list), StoredFile.write(d, to: fileURL) else {
            return false
        }
        unsaved = false; saveProblem = nil
        return true
    }

    /// Write what is already in memory, and remember it if that fails.
    private func writeEdits() -> Bool {
        if write(flights) { return true }
        unsaved = true
        saveProblem = "Your last change is not saved. Storage may be full. Free some space and open the app again."
        return false
    }

    private static var defaultDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("Logbook")
    }
}

extension LoggedFlight {
    /// Copy with a replaced breadcrumb (used to clamp the stored detail trail).
    func withBreadcrumb(_ crumbs: [Breadcrumb]) -> LoggedFlight {
        LoggedFlight(id: id, startedAt: startedAt, endedAt: endedAt, durationSec: durationSec,
                     distanceNM: distanceNM, maxSpeedKt: maxSpeedKt, avgSpeedKt: avgSpeedKt,
                     maxAltFtMSL: maxAltFtMSL, stops: stops, aircraftCallsign: aircraftCallsign,
                     aircraftType: aircraftType, notes: notes, breadcrumb: crumbs)
    }
}
