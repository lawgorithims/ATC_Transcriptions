import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// One saved hand-written note. The drawing itself (a PencilKit `PKDrawing`) and a rendered thumbnail
/// live in separate files keyed by `id`; this is just the library metadata (persisted as an index).
struct Note: Identifiable, Codable, Equatable {
    let id: String                 // UUID string — also the drawing/thumbnail filename stem
    var title: String
    var createdAt: Date
    var updatedAt: Date
}

/// The note library: metadata index + per-note drawing/thumbnail files under Documents/Notes. Storage
/// is format-agnostic (raw `Data` in, raw `Data` out) so this file never imports PencilKit — the Notes
/// view owns the `PKDrawing` ↔ `Data` conversion. A drawing the index does not name is listed again, so a damaged index loses titles, not ink.
@MainActor final class NotesStore: ObservableObject {
    @Published private(set) var notes: [Note] = []      // newest-updated first

    /// What went wrong reading or writing the library, for the pilot. Same meaning as in `Logbook`.
    @Published private(set) var loadProblem: String?
    @Published private(set) var saveProblem: String?
    /// The index is there but was not read and has no copy, so it may not be written over.
    private(set) var blocked = false
    /// New notes whose ink is on disk and whose index row is not. They may still be thrown away.
    private var unindexed: Set<String> = []

    private let dir: URL
    private let indexURL: URL

    /// The sync clock for each note, and the only home for a deleted note's tombstone.
    let ledger: SyncLedger

    /// `directory` was added when notes became syncable: the merge has to be testable against a real
    /// store, and this one hardcoded Documents (which is what `Logbook`'s header comment was
    /// complaining about). A caller that passes a scratch directory gets a scratch `ledger` with it,
    /// so sync clocks cannot leak between tests or into the real container.
    init(directory: URL? = nil, ledger: SyncLedger? = nil) {
        if let directory {
            dir = directory
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            dir = docs.appendingPathComponent("Notes", isDirectory: true)
        }
        indexURL = dir.appendingPathComponent("index.json")
        self.ledger = ledger ?? (directory == nil ? .shared : SyncLedger(directory: dir))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        loadIndex()
    }

    #if canImport(UIKit)
    private var thumbCache: [String: UIImage] = [:]   // decoded thumbnails — avoids per-render disk read + decode
    #endif

    // MARK: reads

    func drawingData(_ id: String) -> Data? { try? Data(contentsOf: drawingURL(id)) }

    #if canImport(UIKit)
    func thumbnail(_ id: String) -> UIImage? {
        if let cached = thumbCache[id] { return cached }
        guard let data = try? Data(contentsOf: thumbURL(id)), let img = UIImage(data: data) else { return nil }
        thumbCache[id] = img
        return img
    }
    #endif

    // MARK: writes

    /// Create-or-update a note: write the drawing + thumbnail, upsert the index (moved to the front by
    /// updatedAt). `title` empty → a date-stamped default so the library never shows a blank tile. The
    /// index is upserted ONLY if the drawing actually persisted — never index a note with no backing ink.
    /// True only when the ink AND its index row are on disk; when false the caller must keep the drawing.
    @discardableResult
    func save(id: String, title: String, drawing: Data, thumbnail: Data?, createdAt: Date, now: Date) -> Bool {
        assert(!id.isEmpty, "note id must be non-empty")
        assert(now >= createdAt, "updatedAt must not precede createdAt")
        // The ink goes first, even while the index will not open: it has its own file, and is listed again
        // at the next launch. The pilot is told to close the app, which used to lose it.
        let isNew = !notes.contains { $0.id == id }
        guard StoredFile.write(drawing, to: drawingURL(id)) else { return failed("Not saved.") }
        if isNew { unindexed.insert(id) }
        guard ready() else { return false }
        if let thumbnail { try? thumbnail.write(to: thumbURL(id), options: .atomic) }
        #if canImport(UIKit)
        thumbCache[id] = thumbnail.flatMap(UIImage.init(data:))
        #endif
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = notes.filter { $0.id != id }
        next.insert(Note(id: id, title: name.isEmpty ? Self.defaultTitle(now) : name,
                         createdAt: createdAt, updatedAt: now), at: 0)
        guard writeIndex(next) else { return failed("Not saved.") }
        notes = next
        unindexed.remove(id)
        ledger.touch(.note, id, at: now)
        return true
    }

    /// Change a title without touching the ink.
    @discardableResult
    func rename(_ id: String, title: String, now: Date) -> Bool {
        guard ready(), let old = notes.first(where: { $0.id == id }) else { return false }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = notes.filter { $0.id != id }
        next.insert(Note(id: id, title: name.isEmpty ? Self.defaultTitle(now) : name,
                         createdAt: old.createdAt, updatedAt: now), at: 0)
        guard writeIndex(next) else { return failed("Not saved.") }
        notes = next
        ledger.touch(.note, id, at: now)
        return true
    }

    /// Before writing over ink that would not open: keep the original under another name.
    func keepUnreadableInk(_ id: String) -> Bool {
        guard FileManager.default.fileExists(atPath: drawingURL(id).path) else { return true }
        return StoredFile.moveAside(drawingURL(id)) || failed("Not saved.")
    }

    /// The pilot threw away a note whose ink was written but never listed. Without this it would be
    /// listed again, as recovered, at the next launch.
    func discardUnlisted(_ id: String) {
        // A blocked index that is read again lists this ink as recovered, so the list alone cannot tell.
        guard unindexed.remove(id) != nil || !notes.contains(where: { $0.id == id }) else { return }
        notes.removeAll { $0.id == id }
        removeFiles(id)
    }

    private func removeFiles(_ id: String) {
        try? FileManager.default.removeItem(at: drawingURL(id))
        try? FileManager.default.removeItem(at: thumbURL(id))
        #if canImport(UIKit)
        thumbCache[id] = nil
        #endif
    }

    /// Open the index again if it would not open before. Called when the app comes to the front.
    func retry() { _ = ready() }

    /// The pilot has read the notices. A library that still will not open keeps its own.
    func dismissProblems() {
        saveProblem = nil
        guard !blocked, loadProblem != nil else { return }
        StoredFile.markAsidesSeen(of: indexURL)
        loadProblem = nil
    }

    /// False when the change did not reach the disk; the note then stays in the library.
    @discardableResult
    func delete(_ note: Note) -> Bool {
        guard ready() else { return false }
        let next = notes.filter { $0.id != note.id }
        guard writeIndex(next) else { return failed("Not deleted.") }
        notes = next
        // A tombstone, not a forgetting — see `Logbook.delete`. Before the files go, so ink left behind
        // by a crash here is not taken for a lost note.
        ledger.markDeleted(.note, note.id)
        unindexed.remove(note.id)
        removeFiles(note.id)
        return true
    }

    /// A fresh note id — the caller creates the drawing, then calls `save`.
    static func newID() -> String { UUID().uuidString }

    static func defaultTitle(_ date: Date) -> String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
        return "Note · \(f.string(from: date))"
    }

    // MARK: Sync

    /// A note on the wire: the index row AND its ink. The row alone is useless — a synced note with
    /// no drawing is a tile that opens blank — so the drawing travels with it, which is also why a
    /// note payload is the big one of the two kinds.
    private struct Envelope: Codable {
        let note: Note
        let drawing: Data
        let thumbnail: Data?
    }

    /// This store's side of a sync pass: every note whose ink is actually on disk, plus tombstones.
    ///
    /// A note with no readable drawing is skipped rather than pushed empty: `save` refuses to index a
    /// note with no backing ink, and sync must not be the back door that does it.
    func syncRecords() -> [SyncRecord] {
        let live: [SyncRecord] = notes.compactMap { n in
            guard let drawing = drawingData(n.id) else { return nil }
            let env = Envelope(note: n, drawing: drawing,
                               thumbnail: try? Data(contentsOf: thumbURL(n.id)))
            guard let payload = try? SyncCoding.encoder.encode(env) else { return nil }
            return SyncRecord(id: n.id, kind: .note,
                              modifiedAt: ledger.clock(.note, n.id, fallback: n.updatedAt),
                              payload: payload)
        }
        return live + ledger.tombstones(.note)
    }

    /// Write merged records in: a tombstone removes the row and both files, anything else writes the
    /// ink first and indexes it second — the same order and the same reason as `save`.
    /// The list, the clocks and the deletions wait for the index: taken in before it is on disk, they would
    /// make the next pass move the sync token past them.
    /// False when something here could not be written. A record that does not decode is skipped, not a failure:
    /// asking for it again would bring the same bytes.
    @discardableResult
    func applySynced(_ records: [SyncRecord]) -> Bool {
        guard ready() else { return false }      // no clocks adopted either: these records were not taken in
        // See the same line in `Logbook.applySynced` — a duplicate id in a decoded index must not trap.
        var byID = Dictionary(notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var unwritten = Set<String>()
        for r in records {
            if r.deleted { byID[r.id] = nil; continue }
            guard let payload = r.payload,
                  let env = try? SyncCoding.decoder.decode(Envelope.self, from: payload) else { continue }
            guard (try? env.drawing.write(to: drawingURL(r.id), options: .atomic)) != nil else {
                unwritten.insert(r.id)
                continue   // no ink written, so no index row — never index a note with no drawing
            }
            if let thumb = env.thumbnail { try? thumb.write(to: thumbURL(r.id), options: .atomic) }
            #if canImport(UIKit)
            thumbCache[r.id] = env.thumbnail.flatMap(UIImage.init(data:))
            #endif
            byID[r.id] = env.note
        }
        let next = byID.values.sorted { $0.updatedAt > $1.updatedAt }
        guard writeIndex(next) else {
            // Ink with no row would be listed as a recovered note, newer than the cloud's own copy.
            for r in records where !r.deleted { discardUnlisted(r.id) }
            return failed("Not saved.")
        }
        notes = next
        ledger.adopt(records.filter { !unwritten.contains($0.id) })   // the old ink keeps its old clock
        for r in records where r.deleted && byID[r.id] == nil { removeFiles(r.id) }
        return unwritten.isEmpty
    }

    /// How the coordinator talks to this store.
    var syncAdapter: SyncCoordinator.StoreAdapter {
        SyncCoordinator.StoreAdapter(kind: .note,
                                     localRecords: { [weak self] in self?.syncRecords() ?? [] },
                                     apply: { [weak self] in self?.applySynced($0) ?? false })
    }

    // MARK: storage

    private func drawingURL(_ id: String) -> URL { dir.appendingPathComponent("\(id).drawing") }
    private func thumbURL(_ id: String) -> URL { dir.appendingPathComponent("\(id).png") }

    private func loadIndex() {
        blocked = false; loadProblem = nil
        var list: [Note] = [], damaged = false
        switch StoredFile.read(indexURL) {
        case .missing:
            break
        case .unreadable:                  // may open later (a locked device), so it is left where it is
            blocked = true
            loadProblem = "Your notes could not be opened. They have not been changed. "
                + "Notes cannot be saved until they open. Close the app and open it again."
            return
        case .data(let d):
            let rows = StoredFile.rows(Note.self, from: d)
            list = rows?.good ?? []
            damaged = rows?.bad != 0
        }
        if damaged, !StoredFile.copyAside(indexURL) {
            blocked = true
            loadProblem = "The notes list is damaged and could not be copied. It has not been changed. "
                + "Free some space, then open the app again."
        } else if damaged || StoredFile.hasUnseenAside(of: indexURL) {
            loadProblem = "The notes list was damaged. Notes found again are titled \u{201C}Recovered note\u{201D}. "
                + "The original list is kept on this device, in the Notes folder."
        }
        notes = (list + unlisted(besides: list)).sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Drawings on disk that the index does not name: a row that did not decode, or an index write that
    /// failed after the ink was written. One the pilot deleted has a tombstone and stays deleted.
    private func unlisted(besides list: [Note]) -> [Note] {
        let known = Set(list.map(\.id))
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey])) ?? []
        return files.compactMap { f in     // bounded by the listing
            let id = f.deletingPathExtension().lastPathComponent
            guard f.pathExtension == "drawing", UUID(uuidString: id) != nil, !known.contains(id),
                  ledger.entry(.note, id)?.deleted != true else { return nil }
            let v = try? f.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            let updated = v?.contentModificationDate ?? Date()
            let day = DateFormatter(); day.dateStyle = .medium; day.timeStyle = .short
            return Note(id: id, title: "Recovered note · \(day.string(from: updated))",
                        createdAt: min(v?.creationDate ?? updated, updated), updatedAt: updated)
        }
    }

    /// May the index be written? Tries once more to open it if it would not open before.
    private func ready() -> Bool {
        if blocked { loadIndex() }
        return !blocked                    // `loadProblem` says why
    }

    private func writeIndex(_ list: [Note]) -> Bool {
        guard !blocked, let data = try? JSONEncoder().encode(list),
              StoredFile.write(data, to: indexURL) else { return false }
        saveProblem = nil
        return true
    }

    /// Record a failure for the pilot. Always false, so a caller can return it.
    private func failed(_ what: String) -> Bool {
        saveProblem = what + " Storage may be full. Free some space and try again."
        return false
    }
}
