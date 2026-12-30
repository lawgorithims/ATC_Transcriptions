import Foundation

/// Offline cache for FAA terminal-procedure plate PDFs (the d-TPP charts referenced by
/// `AirportProcedure.plateURL`). Downloads a plate once from aeronav.faa.gov and keeps it in
/// Application Support so it opens instantly and works with no signal in the cockpit — the same
/// offline-first pattern as `ChartLibrary`/`ModelStore`. Cache is keyed by (pdf, cycle), so a new
/// 28-day chart cycle fetches fresh plates and the old ones are cleared (`reconcileEarlierCycles`).
///
/// A plate PDF is small (tens–hundreds of KB), so a plate is fetched on first open rather than
/// bulk-downloaded; a route-ahead prefetch can be layered on later.
enum PlateStore {

    /// `Application Support/plates/` — persisted (not `.cachesDirectory`, which the OS may purge),
    /// created on first use. Falls back to a temp dir if Application Support is unavailable.
    static let dir: URL = {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let d = base.appendingPathComponent("plates", isDirectory: true)
        prepare(d)
        return d
    }()

    /// Create the folder and keep it out of the iCloud backup: plates can be downloaded again, and thousands of
    /// them could fill the pilot's iCloud and stop the backups that hold the logbook. Every launch, so that
    /// folders made by an earlier version are covered too.
    static func prepare(_ folder: URL) {
        var d = folder
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? d.setResourceValues(values)
    }

    /// Local cache path for a plate — `<pdf-stem>-<cycle>.pdf`, so plates from different chart
    /// cycles never collide. Empty pdf/cycle → nil (nothing to cache).
    static func localURL(_ proc: AirportProcedure) -> URL? {
        let pdf = proc.pdf.trimmingCharacters(in: .whitespaces)
        guard !pdf.isEmpty, !Procedures.cycle.isEmpty else { return nil }
        let stem = (pdf as NSString).deletingPathExtension
        return dir.appendingPathComponent("\(stem)-\(Procedures.cycle).pdf")
    }

    /// Already on disk for the current cycle?
    static func isCached(_ proc: AirportProcedure) -> Bool {
        guard let url = localURL(proc) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Return the local plate URL, downloading it once if needed. nil on a bad reference or a
    /// failed download while offline (the caller shows an offline/failed state). A downloaded file
    /// is validated to be a real PDF (`%PDF` magic) before it's kept, so a captive-portal HTML
    /// error page is never cached as a "plate".
    ///
    /// `.urgent` is for a plate the pilot has just opened. Bulk downloads must pass `.normal`, or hundreds of
    /// plates go ahead of the TFRs and NOTAMs.
    static func ensureOnDisk(_ proc: AirportProcedure, priority: NetworkActivity.Priority = .urgent) async -> URL? {
        guard let dst = localURL(proc) else { return nil }
        if FileManager.default.fileExists(atPath: dst.path) { return dst }
        guard let remote = proc.plateURL else { return nil }
        do {
            var req = URLRequest(url: remote, timeoutInterval: 30)
            req.setValue("Obelisk/1.0", forHTTPHeaderField: "User-Agent")
            let (tmp, resp) = try await NetworkActivity.download(for: req, "Approach plate", .plates, priority)
            return keep(tmp, resp, at: dst)
        } catch {
            return nil
        }
    }

    /// Move a finished download into place if it is a real plate. The download file is ours to delete, so it is
    /// gone afterwards either way: a sign-in page answering for every plate used to leave one file behind each time.
    static func keep(_ tmp: URL, _ resp: URLResponse, at dst: URL) -> URL? {
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (resp as? HTTPURLResponse)?.statusCode == 200, isPDF(tmp) else { return nil }
        do {
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)
            return dst
        } catch {
            return nil
        }
    }

    /// True when the file begins with the `%PDF` signature (rejects an HTML error page / truncation).
    private static func isPDF(_ url: URL) -> Bool {
        guard let h = FileHandle(forReadingAtPath: url.path) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 4)) ?? Data()
        return head.elementsEqual([0x25, 0x50, 0x44, 0x46])   // "%PDF"
    }

    /// Total bytes of cached plate PDFs on disk (bounded scan). For the Flight Bag cache readout.
    static func cachedBytes() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for f in files.prefix(20000) where f.pathExtension.lowercased() == "pdf" {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    /// Number of cached plate PDFs (any cycle).
    static func cachedCount() -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return 0 }
        return files.prefix(20000).filter { $0.pathExtension.lowercased() == "pdf" }.count
    }

    /// Delete every cached plate (all cycles), and the list of ones waiting to be downloaded again.
    /// Returns the number removed.
    @discardableResult
    static func clearAll() -> Int {
        forgetEarlierCycles()
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return 0 }
        var removed = 0
        for f in files.prefix(maxFiles) where f.pathExtension.lowercased() == "pdf" {
            if (try? FileManager.default.removeItem(at: f)) != nil { removed += 1 }
        }
        return removed
    }

    // MARK: - Plates from an earlier cycle

    /// Bound on a directory scan (rule 2). A whole-country cycle is about 16,000 files.
    private static let maxFiles = 200_000
    /// Serializes the ledger below, which is read, merged and written from more than one task.
    private static let earlierLock = NSLock()

    /// The plates the pilot had saved under an earlier cycle and has not downloaded again. Kept on disk
    /// so the notice in Downloads outlives the old files it was counted from.
    private static func earlierURL(_ folder: URL) -> URL {
        folder.appendingPathComponent("earlier-cycle-plates.json")
    }

    /// "00058IL4R-2611.pdf" → ("00058IL4R", "2611"). nil for any name this store did not write.
    static func nameParts(_ file: String) -> (stem: String, cycle: String)? {
        let base = (file as NSString).deletingPathExtension
        guard let dash = base.lastIndex(of: "-") else { return nil }
        let cycle = String(base[base.index(after: dash)...])
        guard cycle.count == 4, cycle.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return (String(base[..<dash]), cycle)
    }

    /// Every plate name in the current index.
    private static func publishedStems() -> Set<String> {
        var out = Set<String>()
        for region in Procedures.regionNames.prefix(64) {
            for ident in Procedures.airports(inRegion: region).prefix(20_000) {
                for p in Procedures.forAirport(ident) { out.insert((p.pdf as NSString).deletingPathExtension) }
            }
        }
        return out
    }

    /// Count the saved plates that are only on hand from an EARLIER cycle, then delete those old files.
    /// They can no longer be opened (`localURL` looks for the current cycle only), so they just take
    /// up space, but the pilot has to be told: they believe those airports are packed.
    ///
    /// The list is written BEFORE anything is deleted, and nothing is deleted if that write fails or
    /// if the current cycle has not taken effect yet (the earlier one is then still in date). A plate
    /// leaves the list once its current copy is on disk or the FAA no longer publishes it.
    /// Scans the whole folder: call it off the main actor.
    @discardableResult
    static func reconcileEarlierCycles(in folder: URL = PlateStore.dir,
                                       current: String = Procedures.cycle,
                                       effective: Date? = Procedures.effectiveDate,
                                       now: Date = Date(),
                                       published: (() -> Set<String>)? = nil) -> Int {
        guard !current.isEmpty else { return 0 }
        earlierLock.lock()
        defer { earlierLock.unlock() }
        let saved = readEarlier(folder)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return saved.count }
        var have = Set<String>(), old: [URL] = [], waiting = saved
        for f in files.prefix(maxFiles) where f.pathExtension.lowercased() == "pdf" {
            guard let (stem, cycle) = nameParts(f.lastPathComponent) else { continue }
            if cycle == current { have.insert(stem) }
            if cycle < current { old.append(f); waiting.insert(stem) }      // YYCC, so text order is date order
        }
        waiting.subtract(have)
        if !waiting.isEmpty {
            let live = published?() ?? publishedStems()
            if !live.isEmpty { waiting.formIntersection(live) }             // no index → judge nothing
        }
        guard waiting == saved || writeEarlier(waiting, folder) else { return waiting.count }
        guard let effective, now >= effective else { return waiting.count }
        for f in old { try? FileManager.default.removeItem(at: f) }
        return waiting.count
    }

    /// The pilot has read the notice and does not want those plates back.
    static func forgetEarlierCycles(in folder: URL = PlateStore.dir) {
        earlierLock.lock()
        defer { earlierLock.unlock() }
        _ = writeEarlier([], folder)
    }

    private static func readEarlier(_ folder: URL) -> Set<String> {
        guard let d = try? Data(contentsOf: earlierURL(folder)),
              let list = try? JSONDecoder().decode([String].self, from: d) else { return [] }
        return Set(list)
    }

    private static func writeEarlier(_ stems: Set<String>, _ folder: URL) -> Bool {
        do {
            try JSONEncoder().encode(stems.sorted()).write(to: earlierURL(folder), options: .atomic)
            return true
        } catch { return false }
    }
}
