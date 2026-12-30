import Foundation
import Combine
import MapKit
import CoreLocation
import Network

/// Legacy shim for the BACKGROUND prefetchers' "is this link metered" question.
///
/// The probe itself now lives in `DownloadPolicy.currentPath()`. There used to be THREE independent
/// `NWPathMonitor` implementations in the app — this one, `ChartLibrary.isExpensiveConnection()`, and
/// nothing at all in `NavDataLibrary` — which is how the same question got three different answers
/// depending on which button the pilot pressed. Kept as a named entry point because "expensive" is a
/// weaker test than the pilot's Wi-Fi-only setting and a few internal callers still want exactly it.
enum NetPath {
    static func isExpensive() async -> Bool {
        let path = await DownloadPolicy.currentPath()
        return path.expensive || path.constrained
    }
}

// MARK: - Shared chart cache + prefetch service

/// App-lifetime shared chart cache, owned by `AppModel`. It pulls the catalog fetch, the
/// on-disk pack cache, and background downloading OUT of the per-sheet `ChartStore` so charts
/// can be **warmed and prefetched before the map is ever opened** — which is what removes the
/// open-the-map-and-wait delay. The per-sheet `ChartStore` still owns the live MapKit reader set
/// and its memory eviction; it now asks this library for the (already-warm) catalog and reads the
/// (already-on-disk) packs, so opening the chart does no network round-trip in the common case.
///
/// Lives in `UI/` (not `Core/`) on purpose: it depends on the UI-only chart types
/// (`ChartCatalog`, `ChartLayer`, `MBTilesReader`) and on MapKit/UIKit, none of which the
/// Foundation-only `ATCKitProbe` macOS target compiles.
@MainActor
final class ChartLibrary: ObservableObject {
    /// App-lifetime singleton. `AppModel` drives its prefetch; the map sheet's per-open `ChartStore`
    /// reads packs from it. A single instance means the catalog is warmed once and the on-disk cache is
    /// shared across every map open.
    static let shared = makeShared()

    private static func makeShared() -> ChartLibrary {
        #if DEBUG
        // UI tests: a device with no charts, in a folder and settings of its own. The real ones are left alone.
        if CommandLine.arguments.contains("--no-charts-yet"), let d = UserDefaults(suiteName: "atc.no-charts-yet") {
            d.removePersistentDomain(forName: "atc.no-charts-yet")
            let empty = FileManager.default.temporaryDirectory.appendingPathComponent("no-charts-yet", isDirectory: true)
            try? FileManager.default.removeItem(at: empty)
            do { try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true) }
            catch { assertionFailure("--no-charts-yet: \(error)") }
            return ChartLibrary(folder: empty, defaults: d)
        }
        #endif
        return ChartLibrary()
    }

    /// The network step of a pack download, and where packs and their records are kept. Replaced only by tests.
    typealias Transport = @Sendable (URL) async throws -> (URL, URLResponse)
    private let transport: Transport
    private let folder: URL?
    private let defaults: UserDefaults
    /// The queue packs wait in: the app's own, except in tests.
    let network: NetworkActivity

    /// What the pilot's connection settings say, and how much space is free. Also replaced by tests.
    typealias PolicyCheck = @MainActor (DownloadPolicy.Intent) async -> DownloadPolicy.Verdict
    private let policy: PolicyCheck
    private let freeSpace: (URL) -> Int64?

    /// Never from the local cache: a pack is saved here anyway, and a list asked for again must be the server's.
    init(folder: URL? = nil, defaults: UserDefaults = .standard, network: NetworkActivity? = nil,
         policy: @escaping PolicyCheck = { await DownloadPolicy.shared.verdict($0) },
         freeSpace: @escaping (URL) -> Int64? = {
             (try? $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                 .volumeAvailableCapacityForImportantUsage
         },
         retryDelay: TimeInterval = 3,
         transport: @escaping Transport = {
             try await URLSession.shared.download(for: URLRequest(url: $0, cachePolicy: .reloadIgnoringLocalCacheData))
         }) {
        self.folder = folder; self.defaults = defaults; self.network = network ?? .shared; self.transport = transport
        self.policy = policy; self.freeSpace = freeSpace; self.retryDelay = retryDelay
    }

    private(set) var catalog: ChartCatalog?
    private(set) var cycle = ""

    /// Progress of an explicit "download all US charts" run, for the Settings UI.
    enum BulkDownload: Equatable {
        case idle, running(done: Int, total: Int), finished(added: Int)
        /// It ended without these packs. `why` is what stopped it, or nil when they were tried and did not arrive.
        /// They are asked for again by `resumeDownloads`.
        case incomplete(missing: [String], why: String?)
        case failed(String)
        var isRunning: Bool { if case .running = self { return true }; return false }
    }
    @Published var bulk: BulkDownload = .idle
    /// Total bytes of chart packs currently on disk (drives the "stored on device" readout).
    @Published private(set) var cachedBytes: Int = 0
    /// Of `cachedBytes`, how much belongs to the pre-cached NEXT cycle. Published rather than computed
    /// on demand because the Downloads screen shows it: a directory scan inside a SwiftUI body runs on
    /// every layout pass, and this one would run beside a list of 86 rows.
    @Published private(set) var stagedBytes: Int = 0
    /// Pack ids currently downloading via the per-region Downloads page (drives per-row spinners).
    @Published private(set) var downloadingIDs: Set<String> = []
    /// Progress of the next-cycle pre-cache, for the Downloads UI.
    @Published private(set) var precache: Precache = .idle

    /// What the next-cycle pre-cache is doing. `.ready` is the state this feature exists to reach: the
    /// pilot's whole kit is on disk for a cycle that has not started, and the roll will cost nothing.
    enum Precache: Equatable {
        case idle                                       // nothing staged by the publisher (the usual state)
        case off                                        // the pilot turned pre-caching off
        case waiting(String)                            // staged, but the policy says not now
        case running(done: Int, total: Int)
        case ready(cycle: String, packs: Int)
        case partial(cycle: String, have: Int, want: Int)
    }

    /// True while the catalog is this device's own, because the chart server has nothing current to offer.
    /// Packs are then compiled here from the FAA's files instead of downloaded ready-made.
    @Published private(set) var usingFAA = false
    /// Charts that could not be built in the last run, so a failure is shown rather than quietly skipped.
    @Published private(set) var buildFailures: [String] = []
    private let faaCycleKey = "atc.chartsBuiltFromFAA"
    private var building = false
    /// The last request for the chart index reached the internet but not a working server, and the list in use is
    /// the remembered one. In date or not, nothing new can be downloaded from it.
    @Published private(set) var serverUnreachable = false
    /// The catalog came from the server itself this time, not from the remembered copy.
    private var indexIsLive = false
    /// The chart server answered this time, and its packs can be downloaded.
    var serverHasCharts: Bool { indexIsLive && !serverUnreachable && !usingFAA }
    /// Bumped whenever the pack files on disk or the cycle they are read at change, so an open map and the
    /// currency banner follow without waiting for a relaunch.
    @Published private(set) var packRevision = 0

    /// What to tell the pilot when the chart on screen is the bundled overview. Set by the map, nil on a pack.
    @Published private(set) var overview: OverviewChart?
    func noteOverview(_ o: OverviewChart?) { if overview != o { overview = o } }

    private var inFlight: Set<String> = []
    /// Packs whose download the pilot STOPPED from the Data activity screen, for this launch only.
    ///
    /// Without this the stop does not hold: the map's loader and both prefetchers rebuild their work
    /// list from "is it on disk", so a pack that was stopped is missing, therefore wanted, therefore
    /// re-queued on the very next pan — the row reappears within a frame and the stop reads as a
    /// no-op. Not persisted, because the pilot stopped THIS transfer on THIS link, which is a
    /// statement about right now and not a standing preference; tapping Download on the Downloads
    /// page clears it, because that is the pilot asking again in so many words.
    private var stoppedPacks: Set<String> = []
    /// Packs that were not the file the server's list says, by file name, with what the list said. Nothing but the
    /// pilot's own request downloads one again until the list says something else: each try is a whole pack.
    private var refused: [String: String] = [:]
    private var lastRelist = Date.distantPast
    private static let relistSeconds = 60.0
    /// The list request under way, shared by every pack that needs its answer.
    private var relisting: Task<Void, Never>?
    private var warming: Task<Bool, Never>?
    private var bulkTask: Task<Void, Never>?
    private var precacheTask: Task<Void, Never>?
    /// Bumped per bulk run so a finishing run only releases its OWN handle.
    private var bulkGeneration = 0
    /// The same for the pre-cache: a stopped run is still finishing its transfer when a new one starts.
    private var precacheGeneration = 0
    /// Transfers under way, by the file they will write.
    private var transfers: [String: Transfer] = [:]
    private let location = OneShotLocation()

    // The record of what to keep (see `recorded`). The first key's name is from when only some packs were kept.
    private let pinnedKey = "atc.pinnedCharts"
    private let layersKey = "atc.chartLayersWanted"
    private let adoptedKey = "atc.chartsOnDiskRecorded"
    /// What the packs without a hash in their name are (`ChartPackFile.identify`), by file name.
    private let identityKey = "atc.chartIdentities"
    private var identifying: Task<Void, Never>?
    /// The cycle during which the pilot last cancelled a download.
    private let stoppedKey = "atc.chartsStoppedAtCycle"

    /// What the run under way is getting, and for whom. Layers wait here for the chart list.
    private var asks: [String: Ask] = [:]
    /// The packs the filed flight needs (see `FlightPacker`): the first to go, and not held back when a larger
    /// download does not fit.
    var flightPacks: Set<String> = []
    /// Packs this run gave up on for want of space, while it goes on with the flight's own.
    private var setAside: Set<String> = []
    private var layerAsks: [ChartLayer: Ask] = [:]
    private static let triesPerPack = 3
    /// The server is not answering: stop there instead of waiting out a time limit for each pack left.
    private static let mostFailsInRow = 9
    private let retryDelay: TimeInterval

    private var pathMonitor: NWPathMonitor?
    private var switches: AnyCancellable?
    /// Bumped when a connection returns, so the map asks again for a chart it could not get.
    @Published private(set) var linkRevision = 0
    /// When the list in use came from the server.
    private var listedAt = Date.distantPast
    private static let listSeconds = 12.0 * 3600
    /// The last pack asked for did not fit on the device.
    private(set) var noRoom = false
    // MARK: Catalog

    /// Fetch the pack catalog once per launch (coalesced across concurrent callers) so opening the
    /// map costs no round-trip. Returns whether a catalog is available.
    /// Currency of the downloadable pack catalog. `.unknown` until the catalog has been fetched.
    var chartProvenance: DataProvenance { catalog?.provenance ?? .unknown }

    /// Re-fetch the catalog from the server, discarding the cached copy. This is what the pilot's
    /// "Check for a new cycle" action calls: `warm()` deliberately fetches only once per launch, so
    /// without this an expired catalog would stay expired for the whole session even after the FAA
    /// published a new one.
    /// Re-fetch the catalog, KEEPING the current one if the fetch fails.
    ///
    /// Nil-ing it first was a cockpit hazard: `warm()` returns false without restoring, so one tap on a
    /// marginal connection left `catalog == nil` for the rest of the offline period — and a nil catalog
    /// means ChartStore draws NO charts even though the packs are sitting on disk, and the expired
    /// banner disappears because provenance falls back to `.unknown`. A pilot who taps "check" while
    /// taxiing must not lose the charts they already have.
    @discardableResult
    func refreshCatalog() async -> Bool {
        let previous = catalog
        catalog = nil
        warming = nil
        if await warm() { return true }
        // Fetch failed: keep flying on what we had, unless the pilot switched to the FAA while we waited.
        guard catalog == nil else { return true }
        catalog = previous
        if let previous { cycle = previous.cycle }
        return false
    }

    /// What a "check for a new cycle" actually found. The old flow refreshed the catalog and said
    /// NOTHING, so the honest outcomes — "you are already current" and "the publisher has not put out a
    /// newer cycle yet" — were indistinguishable from a broken button.
    enum CycleCheck: Equatable {
        case upToDate(cycle: String)
        /// A newer cycle exists and `packs` of the pilot's installed packs can be replaced from it.
        case newCycle(from: String, to: String, packs: Int)
        case offline
    }

    /// The packs this device should have at every cycle: all that were ever downloaded and not removed, and all that
    /// were asked for. Read from the saved record, so a pack that has yet to arrive is in it too.
    func installedPackIDs() -> Set<String> {
        recorded.union((catalog?.entries ?? []).filter(wants).map(\.id))
    }
    /// Re-fetch the catalog and report what it means for THIS install.
    func checkForNewCycle() async -> CycleCheck {
        let before = cycle
        let installed = installedPackIDs()
        // A remembered index says nothing about what the server offers now.
        guard await refreshCatalog(), indexIsLive else { return .offline }
        guard cycle != before, !cycle.isEmpty else { return .upToDate(cycle: cycle.isEmpty ? before : cycle) }
        let replaceable = (catalog?.entries ?? []).filter { installed.contains($0.id) }.count
        return .newCycle(from: before, to: cycle, packs: replaceable)
    }

    /// Re-download, at the current catalog cycle, every pack the pilot already had. This is the action
    /// the expired banner was missing: refreshing the catalog alone changes the cycle the app READS
    /// from, which without this leaves the pilot with fewer charts than they started with.
    /// Returns false when the update was declined because the connection is metered — every other bulk
    /// path in the app checks this first, and a multi-gigabyte re-download over a cockpit hotspot is
    /// exactly what those checks exist to prevent.
    @discardableResult
    func updateInstalledPacks(_ ids: Set<String>, allowExpensive: Bool = false) async -> Bool {
        let wanted = (catalog?.entries ?? []).filter {
            ids.contains($0.id) && !isCached($0) && EntitlementStore.shared.can($0.capability)
        }
        guard !wanted.isEmpty else { if bulkTask == nil { bulk = .idle }; return true }
        if !allowExpensive, !(await policy(.userInitiated)).isAllowed { return false }
        get(Set(wanted.map(\.id)), ask: allowExpensive ? .pilotOnAnyLink : .pilot)
        return true
    }
    @discardableResult
    func warm() async -> Bool {
        rollIfInForce()
        if catalog != nil { return true }
        if let w = warming { return await w.value }
        if !building { try? FileManager.default.removeItem(at: Self.buildDir) }   // left by a build that was killed
        indexIsLive = false
        let task = Task { [weak self] () -> Bool in
            #if DEBUG
            // Rehearse the day the chart server is gone: no index, and no remembered copy of one.
            if CommandLine.arguments.contains("--chart-server-down") { return self?.adoptOwnCatalog() ?? false }
            #endif
            do {
                let (data, resp) = try await NetworkActivity.data(
                    for: URLRequest(url: ChartCatalog.url), "Chart index", .charts)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                    self?.serverUnreachable = true
                    return self?.adoptCachedCatalog() ?? false
                }
                let cat = try JSONDecoder().decode(ChartCatalog.self, from: data)
                guard let self else { return false }
                self.serverUnreachable = false; self.indexIsLive = true; self.listedAt = Date()
                self.adoptServer(cat, live: true)
                self.writeCachedCatalog(data)     // the copy an offline launch will fly on
                return true
            } catch {
                self?.serverUnreachable = Self.isServerFault(error)
                return self?.adoptCachedCatalog() ?? false
            }
        }
        warming = task
        let ok = await task.value
        warming = nil
        return ok
    }

    /// Whether a failed request says something about the server, as opposed to this device having no signal.
    nonisolated static func isServerFault(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return true }
        return ![.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff,
                 .callIsActive, .cancelled].contains(code)
    }

    /// Adopt the server's catalog, unless this device has already built itself a newer cycle than the server has.
    /// A REMEMBERED copy must be strictly newer: at the same cycle it only proves the server once had it.
    func adoptServer(_ published: ChartCatalog, live: Bool, now: Date = Date()) {
        let cat = published.rolled(asOf: now)
        let built = defaults.string(forKey: faaCycleKey).flatMap(ChartCatalog.cycleDate)
        let server = ChartCatalog.cycleDate(cat.cycle)
        let caughtUp = FAAChartSource.serverHasCaughtUp(server: server, built: built) && (live || built == nil || server != built)
        if caughtUp || !adoptOwnCatalog() {
            defaults.removeObject(forKey: faaCycleKey)
            usingFAA = false
            adopt(cat, keepingOld: cat.cycle != published.cycle)
        }
    }

    /// Move to the staged cycle if it has taken effect while the app was open. Does nothing the rest of the time.
    func rollIfInForce(now: Date = Date()) {
        guard let c = catalog else { return }
        let new = c.rolled(asOf: now)
        guard new.cycle != c.cycle else { return }
        adopt(new, keepingOld: true)
        if case .running = precache { return }
        precache = .idle                       // "ready for the next cycle" is over: this is it
    }

    /// Adopt the catalog for the cycle this device last built. False if it never has.
    private func adoptOwnCatalog() -> Bool {
        guard let c = defaults.string(forKey: faaCycleKey), !ChartPanel.bundled.isEmpty else { return false }
        usingFAA = true
        adopt(ChartCatalog(faaCycle: c, panels: ChartPanel.bundled))
        return true
    }

    /// Everything that must follow a catalog becoming current, from either source.
    ///
    /// `keepingOld` when this device moved to the new cycle by its own clock, which may be wrong: nothing goes until
    /// the server says the same, or a pack of the new cycle arrives from it.
    private func adopt(_ cat: ChartCatalog, keepingOld: Bool = false) {
        adoptPacksOnDisk()
        catalog = cat
        cycle = cat.cycle
        if !keepingOld { pruneSuperseded() }
        updateMissing()
        refreshCachedBytes()
        packRevision &+= 1
        Task { await identifyPacks() }
    }

    /// THE OFFLINE-KIT FIX. The catalog was fetched from the network on EVERY launch and cached nowhere,
    /// while `ChartStore.load` opens with `guard let catalog = library.catalog else { return }` — so a
    /// cold launch with no signal left `catalog == nil` for the whole session and not one downloaded pack
    /// was ever opened. The .mbtiles files were sitting on disk the entire time; the app simply had no
    /// list telling it which bounds they covered. That is backwards for an electronic flight bag: the
    /// pilot downloads their charts at home precisely so they will be there when there is no signal, and
    /// iOS jettisoning a backgrounded app mid-flight is enough to trigger it. They were left with the
    /// bundled z0-7 base and none of their regional coverage.
    ///
    /// Deliberately caches the RAW BYTES rather than re-encoding: `ChartCatalog` is `Decodable` only, so
    /// this needs no round-trip conformance and what is replayed is byte-identical to what the server
    /// served. Provenance is unaffected and stays honest — the cached catalog carries its own cycle, so
    /// the currency banner reports it as exactly as old as it is.
    private func adoptCachedCatalog() -> Bool {
        guard catalog == nil else { return false }
        guard let data = try? Data(contentsOf: cachedCatalogURL),
              let cat = try? JSONDecoder().decode(ChartCatalog.self, from: data) else {
            return adoptOwnCatalog()           // never saw the server, but may have built its own charts
        }
        adoptServer(cat, live: false)
        return true
    }

    private func writeCachedCatalog(_ data: Data) {
        try? data.write(to: cachedCatalogURL, options: .atomic)
    }

    /// Beside the packs it describes, in the same durable Application Support dir — never `.caches`, for
    /// the same reason the packs are not: iOS purges that under storage pressure, which would take the
    /// index and the offline kit with it.
    private var cachedCatalogURL: URL { dir.appendingPathComponent("catalog.json") }

    // MARK: On-disk cache

    /// `Application Support/charts/` — NOT `.cachesDirectory`, which iOS silently PURGES under storage
    /// pressure (a red-hat finding: a pilot's multi-GB offline kit could vanish with no warning, leaving
    /// no base charts in flight with no signal). Mirrors `PlateStore`/`ModelStore`. Excluded from iCloud
    /// backup (large + re-downloadable). Migrates any packs left in the old caches location on first use so
    /// an upgrade never re-downloads what's already on disk. Computed once (lazy) — the migration runs once.
    private lazy var dir: URL = {
        if let folder { return folder }
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        var d = base.appendingPathComponent("charts", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        Self.migrateFromCaches(into: d)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? d.setResourceValues(values)
        return d
    }()

    /// Move any `.mbtiles` packs left in the legacy `.cachesDirectory/charts` into the new durable dir,
    /// then remove the old dir. Best-effort per file (a failed move just leaves that pack to re-download).
    private static func migrateFromCaches(into newDir: URL) {
        let old = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("charts", isDirectory: true)
        guard old != newDir,
              let files = try? FileManager.default.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)
        else { return }
        for f in files where f.pathExtension == "mbtiles" {            // bounded by disk contents (rule 2)
            let dst = newDir.appendingPathComponent(f.lastPathComponent)
            if FileManager.default.fileExists(atPath: dst.path) { try? FileManager.default.removeItem(at: f) }
            else { try? FileManager.default.moveItem(at: f, to: dst) }
        }
        try? FileManager.default.removeItem(at: old)                   // clear the now-empty legacy dir
    }

    // On-disk names carry the cycle, so that a new cycle can't be served from a stale cached file.
    //
    // This is also what makes a pre-loaded cycle free to activate. Its packs are stored under the names the list will
    // ask for once the cycle rolls, so nothing is copied, moved or downloaded then, and nothing has to run at 0901Z,
    // which matters because nothing reliably does.

    /// This device's copy of a pack for `cycle`, in whatever revision, or nil. For READING use `readableURL`, which
    /// also finds an older cycle's.
    private func file(_ id: String, cycle: String) -> URL? {
        let fm = FileManager.default
        // The two names it nearly always has, before a look through the folder.
        let tag = ChartPackFile.tag(listed(id, cycle: cycle)?.sha256)
        for tag in tag == nil ? [nil] : [tag, nil] {
            let url = dir.appendingPathComponent(ChartPackFile.name(id, cycle: cycle, tag: tag))
            if fm.fileExists(atPath: url.path) { return url }
        }
        return (packNames() ?? []).filter { Self.packID($0) == id && Self.packCycle($0) == cycle }.min()
            .map { dir.appendingPathComponent($0) }
    }

    /// What the server's list says about a pack at `cycle`: the one in force or the one staged.
    private func listed(_ id: String, cycle: String) -> ChartCatalog.Entry? {
        guard let c = catalog else { return nil }
        let list = c.cycle == cycle ? c.entries : (c.next?.cycle == cycle ? c.next?.entries ?? [] : [])
        return list.first { $0.id == id }
    }

    // MARK: Packs corrected within their cycle

    /// Has the server published another file for this pack since the one here was saved?
    ///
    /// Only when both are known. A list with no hashes, or a pack whose own hash is not known yet, is no reason to
    /// download it again.
    private func isSuperseded(_ file: URL, by e: ChartCatalog.Entry?) -> Bool {
        guard let sha = e?.sha256, let new = ChartPackFile.tag(sha) else { return false }
        let name = file.lastPathComponent
        if let mine = ChartPackFile.split(name).tag { return mine != new }
        guard let mine = identities[name], mine != ChartPackFile.builtHere else { return false }
        return mine != sha
    }

    /// Here for `cycle`, and the file the server's list has.
    private func isHere(_ id: String, cycle: String) -> Bool {
        file(id, cycle: cycle).map { !isSuperseded($0, by: listed(id, cycle: cycle)) } ?? false
    }

    /// Packs of this cycle that are here, and that the server has corrected since. The map draws the one that is here
    /// until the new one is saved.
    func correctedPackIDs() -> Set<String> {
        guard let all = catalog?.entries, all.contains(where: { $0.sha256 != nil }) else { return [] }
        return Set(all.filter { e in file(e.id, cycle: cycle).map { isSuperseded($0, by: e) } ?? false }.map(\.id))
    }

    private var identities: [String: String] { defaults.dictionary(forKey: identityKey) as? [String: String] ?? [:] }

    /// Find out what the packs saved before the list carried hashes are. Each is read once, off the main thread, and
    /// remembered: it takes a moment, where downloading them all again would take gigabytes.
    func identifyPacks() async {
        if let going = identifying { return await going.value }
        let known = identities
        let todo = (packNames() ?? []).filter { name in
            guard known[name] == nil, ChartPackFile.split(name).tag == nil,
                  let id = Self.packID(name), let c = Self.packCycle(name) else { return false }
            return listed(id, cycle: c)?.sha256 != nil
        }
        guard !todo.isEmpty else { return }
        let task = Task { [weak self] in
            for name in todo {                                             // bounded by the folder
                guard let url = self?.dir.appendingPathComponent(name) else { return }
                let what = await Task.detached(priority: .utility) { ChartPackFile.identify(url) }.value
                self?.remember(name, what)
            }
        }
        identifying = task
        await task.value
        identifying = nil
        if !correctedPackIDs().isEmpty { packRevision &+= 1 }
    }

    /// nil: not known. A file just saved under a plain name must not inherit what an earlier one of that name was.
    private func remember(_ name: String, _ what: String?) {
        let before = identities, here = Set(packNames() ?? [])
        var all = before.filter { here.contains($0.key) }
        all[name] = here.contains(name) ? what : nil
        if all != before { defaults.set(all, forKey: identityKey) }
    }

    /// The pack file to actually OPEN: this cycle's if it is there, else the newest older-cycle copy
    /// still on disk.
    ///
    /// ⚠️ WITHOUT THIS, PUBLISHING A NEW CYCLE BLANKS EVERY PILOT'S OFFLINE KIT. `pruneSuperseded` keeps an
    /// old pack until its replacement is saved, but `file` finds only this cycle's,
    /// so the instant a newly published index.json was adopted every
    /// downloaded pack became invisible: the files were on disk, the reader asked for a name that did
    /// not exist yet, and the chart went blank. On a metered or absent connection the multi-gigabyte
    /// re-download is exactly what the pilot cannot do, and it would happen the moment an automated
    /// publish landed — making a cycle roll strictly worse than no automation at all.
    ///
    /// An expired pack is the right thing to draw here. The alternative is a blank chart, and the app
    /// already labels stale data loudly (DataCurrencyBanner, the Downloads expiry row, and
    /// `stalePackCount` below, which offers the re-download). Showing last cycle's chart clearly marked
    /// beats showing nothing silently.
    ///
    /// Returns nil when there is no copy at all, so callers keep their existing "not cached" path.
    func readableURL(_ e: ChartCatalog.Entry) -> URL? {
        file(e.id, cycle: cycle) ?? newestOlderCyclePack(e.id)
    }

    /// True when the only copy on disk is from an older cycle — the map is drawing it, and the pilot
    /// should be offered a refresh.
    func isServedStale(_ e: ChartCatalog.Entry) -> Bool {
        file(e.id, cycle: cycle) == nil && newestOlderCyclePack(e.id) != nil
    }

    /// Newest on-disk pack for this id from ANY cycle other than the current one. Thin disk wrapper —
    /// the choice itself is `chooseOlderCyclePack`, kept pure so it can be unit-tested without a
    /// filesystem (same split as `packID`, which `ChartPackIDTests` covers).
    private func newestOlderCyclePack(_ id: String) -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        let candidates = files.map { url -> (name: String, modified: Date) in
            let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            return (url.lastPathComponent, d ?? .distantPast)
        }
        return Self.chooseOlderCyclePack(id: id, currentCycle: cycle, candidates: candidates)
            .map { dir.appendingPathComponent($0) }
    }

    /// The cycle string out of an on-disk `<id>-<cycle>.mbtiles` name, by the same shape rules as
    /// `packID` — which is to say never by position, because a pack id may itself contain dashes.
    nonisolated static func packCycle(_ name: String) -> String? {
        let name = ChartPackFile.split(name).plain
        guard name.hasSuffix(".mbtiles") else { return nil }
        let stem = String(name.dropLast(".mbtiles".count))
        let parts = stem.split(separator: "-", omittingEmptySubsequences: false)
        let digits = { (s: Substring, n: Int) in s.count == n && s.allSatisfy(\.isNumber) }
        if parts.count >= 4 {
            let t = Array(parts.suffix(3))
            if digits(t[0], 2), digits(t[1], 2), digits(t[2], 4) { return t.joined(separator: "-") }
        }
        if parts.count >= 2, let last = parts.last, digits(last, 4) { return String(last) }
        return nil
    }

    /// Is this on-disk pack from a cycle that has NOT started yet?
    ///
    /// Only the `MM-DD-YYYY` form can be dated; the legacy `YYNN` form predates the rename and is
    /// always in the past, so it reports false. An unparseable name reports false too — "cannot tell"
    /// must not promote a file into the not-yet-effective class, because that class is excluded from
    /// the fallback and excluding a real old pack would blank the map.
    nonisolated static func isFuturePack(_ name: String, asOf now: Date) -> Bool {
        guard let cyc = packCycle(name), let eff = ChartCatalog.cycleDate(cyc) else { return false }
        return now < eff.addingTimeInterval(9 * 3600 + 60)        // 0901Z on the effective date
    }

    /// Which on-disk file to fall back to for `id` when this cycle's pack is absent.
    ///
    /// Ordered by modification date, NOT by the cycle string. Two cycle shapes coexist on disk —
    /// `MM-DD-YYYY` and the legacy `YYNN` (see `packID`) — and neither sorts lexically into chronological
    /// order, let alone against each other: "05-14-2026" > "01-29-2027" as text. The download date is
    /// the one ordering that is actually true.
    ///
    /// Excludes the current cycle: callers reach here only when that file is missing, and including it
    /// would let a zero-byte or half-written current file win on recency.
    ///
    /// ⚠️ AND IT EXCLUDES CYCLES THAT HAVE NOT STARTED. Pre-caching puts NEXT cycle's pack on disk
    /// days early, under next cycle's filename. "Newest file for this id from any other cycle" matches
    /// it — and because it is the most recently downloaded file on disk it wins every time. A missing
    /// current pack would then be served from a chart that is not in effect yet, labeled as an OLDER
    /// cycle by `isServedStale`, with the currency banner reporting the current cycle's dates. That is
    /// strictly worse than the blank map this fallback exists to prevent: a blank map tells the truth.
    nonisolated static func chooseOlderCyclePack(
        id: String, currentCycle: String, candidates: [(name: String, modified: Date)],
        asOf now: Date = Date()
    ) -> String? {
        return candidates
            .filter { packID($0.name) == id && packCycle($0.name) != currentCycle }
            .filter { !isFuturePack($0.name, asOf: now) }         // see the note below
            .max { $0.modified < $1.modified }?
            .name
    }

    /// How many packs the map is currently serving from an older cycle. Drives the Downloads row that
    /// offers the re-download, which is deliberately NOT gated on `isExpired`: on a cycle roll the NEW
    /// catalog is perfectly current, so an expiry-gated control would hide itself at exactly the moment
    /// the pilot needs it.
    var stalePackCount: Int { servedStaleCycles().count }

    /// Pack id to cycle, for every pack the map is drawing from an older cycle. One directory read for them all.
    private func servedStaleCycles() -> [String: String] {
        guard let entries = catalog?.entries,
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [:] }
        let found = files.map { url in
            (name: url.lastPathComponent,
             modified: (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        let byID = Dictionary(grouping: found) { Self.packID($0.name) ?? "" }
        var out: [String: String] = [:]
        for e in entries {
            guard let mine = byID[e.id], !mine.contains(where: { Self.packCycle($0.name) == cycle }),
                  let pick = Self.chooseOlderCyclePack(id: e.id, currentCycle: cycle, candidates: mine) else { continue }
            out[e.id] = Self.packCycle(pick) ?? ""
        }
        return out
    }

    /// Currency of what the map DRAWS. Adopting a new cycle's list changes no file on disk, so while an older pack
    /// stands in, the oldest one's dates speak for the charts: otherwise the warning clears before the fix lands.
    var servedProvenance: DataProvenance {
        Self.served(chartProvenance, stale: Array(servedStaleCycles().values))
    }

    nonisolated static func served(_ catalog: DataProvenance, stale: [String]) -> DataProvenance {
        // The legacy "2607" names cannot be dated by day, but predate every dated one: any long-past day is honest.
        let dated = stale.map { (cycle: $0, eff: ChartCatalog.cycleDate($0) ?? Date(timeIntervalSince1970: 1_577_836_800)) }
        guard let oldest = dated.min(by: { $0.eff < $1.eff }), catalog.effective.map({ oldest.eff < $0 }) ?? true
        else { return catalog }
        return DataProvenance(source: catalog.source, cycle: oldest.cycle, effective: oldest.eff,
                              expires: oldest.eff.addingTimeInterval(56 * 24 * 3600), ingestedAt: nil)
    }

    /// Is there nothing to download for this pack? A file is left on disk only after an integrity check, so its
    /// presence is a safe signal (no per-call SQLite open), unless the server has corrected it since.
    func isCached(_ e: ChartCatalog.Entry) -> Bool { isHere(e.id, cycle: cycle) }

    /// Drop older copies of a pack once this cycle's own copy is saved, and never before: until then the old one is
    /// the only chart there is, and the map draws it labeled as old.
    private func pruneSuperseded(only id: String? = nil) {
        for name in Self.superseded(packNames() ?? [], by: cycle) where id == nil || Self.packID(name) == id {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        for e in catalog?.entries ?? [] where id == nil || e.id == id {
            if let new = ChartPackFile.tag(e.sha256) { pruneReplaced(e.id, by: ChartPackFile.name(e.id, cycle: cycle, tag: new)) }
        }
    }

    /// Drop the other copies of a pack for the same cycle once `new`, the corrected one, is saved, and never before.
    private func pruneReplaced(_ id: String, by new: String) {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(new).path) else { return }
        for name in packNames() ?? [] where name != new && Self.packID(name) == id && Self.packCycle(name) == Self.packCycle(new) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }
    /// Packs from cycles strictly BEFORE `cycle` whose own `cycle` copy is present. Never a later one: offline, the
    /// list in use can be older than a pre-cached pack that has since come into force.
    nonisolated static func superseded(_ names: [String], by cycle: String) -> [String] {
        let have = Set(names.filter { packCycle($0) == cycle }.compactMap(packID))
        return names.filter { n in packID(n).map(have.contains) == true && isOlder(n, than: cycle) }
    }

    /// Is this pack file from a cycle before `cycle`? False when `cycle` cannot be dated.
    nonisolated static func isOlder(_ name: String, than cycle: String) -> Bool {
        guard let now = ChartCatalog.cycleDate(cycle), let c = packCycle(name) else { return false }
        return ChartCatalog.cycleDate(c).map { $0 < now } ?? true                // legacy "2607" names predate them all
    }

    /// Pack ids with a copy the map could open now.
    func idsOnDisk() -> Set<String> {
        Set((packNames() ?? []).filter { !Self.isFuturePack($0, asOf: Date()) }.compactMap(Self.packID))
    }

    /// The pack id from an on-disk `<id>-<cycle>.mbtiles` filename.
    ///
    /// Two cycle shapes exist on disk, because the naming changed and old files outlive the change: the
    /// current FAA effective date `MM-DD-YYYY`, and an older 4-digit `YYNN`. The date form CONTAINS TWO
    /// DASHES, so the previous rule — everything before the LAST dash — returned "New_York_SEC-05-14"
    /// for every file the app writes today and matched no catalog id at all. That silently broke the one
    /// guarantee pruning has to make: unable to recognise a pinned pack, it deleted the
    /// pilot's explicitly-downloaded kit at the next cycle rollover — exactly the cockpit failure its
    /// own comment describes preventing.
    ///
    /// So the cycle is stripped by SHAPE, never by position, and a pack id is free to contain dashes.
    /// A name with no recognisable cycle is not a pack file, and reports nil.
    nonisolated static func packID(_ name: String) -> String? {
        let name = ChartPackFile.split(name).plain
        guard name.hasSuffix(".mbtiles") else { return nil }
        let stem = String(name.dropLast(".mbtiles".count))
        let parts = stem.split(separator: "-", omittingEmptySubsequences: false)
        let digits = { (s: Substring, n: Int) in s.count == n && s.allSatisfy(\.isNumber) }

        // MM-DD-YYYY (the current form)
        if parts.count >= 4 {
            let t = Array(parts.suffix(3))
            if digits(t[0], 2), digits(t[1], 2), digits(t[2], 4) {
                let id = parts.dropLast(3).joined(separator: "-")
                return id.isEmpty ? nil : id
            }
        }
        // YYNN (the legacy form)
        if parts.count >= 2, let last = parts.last, digits(last, 4) {
            let id = parts.dropLast().joined(separator: "-")
            return id.isEmpty ? nil : id
        }
        return nil
    }

    /// Ensure a pack is on disk, downloading it if missing. Integrity-checked (openable + has tile
    /// rows) before it's kept. Returns the on-disk URL, or nil on failure.
    @discardableResult
    func ensureOnDisk(_ e: ChartCatalog.Entry) async -> URL? {
        await ensureOnDisk(e, cycle: cycle, expectStamp: nil)
    }

    // MARK: Building from the FAA (the chart server is gone or out of date)

    enum FAAStart: Equatable {
        case building(Int)              // packs being rebuilt now
        case ready                      // nothing installed to rebuild; the list now builds on request
        case declined(String), unreachable, noSpace(Int)
    }

    /// Worth offering when the server has given us nothing current (no catalog, or an expired one), or when it
    /// cannot be reached at all, since then even an in-date list has no charts behind it.
    var canOfferFAABuild: Bool {
        guard !ChartPanel.bundled.isEmpty, !bulk.isRunning else { return false }
        return catalog == nil || chartProvenance.currency().isExpired || (serverUnreachable && !usingFAA)
    }

    /// Switch to charts compiled on this device from the FAA's own files, and rebuild the packs the pilot has.
    ///
    /// Nothing is given up until the FAA has answered for the cycle: a tap with no signal must leave the
    /// current catalog, and the charts it draws, exactly as they were.
    func buildFromFAA(now: Date = Date()) async -> FAAStart {
        let c = FAAChartSource.cycle(asOf: now)
        let verdict = await policy(.userInitiated)
        guard verdict.isAllowed else { return .declined(verdict.explanation ?? "Waiting for Wi-Fi.") }
        let own = ChartCatalog(faaCycle: c, panels: ChartPanel.bundled)
        let ids = updatablePackIDs()
        let mine = own.entries.filter { ids.contains($0.id) && EntitlementStore.shared.can($0.capability) }
        // Packs already on disk for this cycle (pre-cached, say) need no build and no space.
        let todo = mine.filter { file($0.id, cycle: c) == nil }
        guard let probe = (mine.first ?? own.entries.first).flatMap({ FAAChartSource.zipURL($0.id, cycle: c) }) else { return .unreachable }
        var req = URLRequest(url: probe); req.httpMethod = "HEAD"; req.timeoutInterval = 20
        guard let (_, resp) = try? await NetworkActivity.data(for: req, "FAA chart check", .charts, .urgent),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return .unreachable }
        // A pack built here is up to about twice the size of the FAA's download.
        let need = todo.reduce(0) { $0 + $1.bytes * 2 } + Int(FAAChartCompiler.scratchBytes)
        guard todo.isEmpty || hasHeadroom(for: need) else { return .noSpace(need) }
        defaults.set(c, forKey: faaCycleKey)
        guard adoptOwnCatalog() else { return .unreachable }
        buildFailures = []
        guard !todo.isEmpty else { return .ready }
        return await updateInstalledPacks(ids) ? .building(todo.count) : .declined("Waiting for Wi-Fi.")
    }

    /// What an update should cover: the pilot's own packs, and every pack the map is drawing from an older cycle.
    /// Those are counted on the button, and nothing else refreshes one that is already on the map.
    func updatablePackIDs() -> Set<String> {
        let rebuilt = canOfferFAABuild ? (catalog?.entries ?? []).filter { isCached($0) }.map(\.id) : []
        return installedPackIDs().union(servedStaleCycles().keys).union(correctedPackIDs()).union(rebuilt)
    }

    private static let buildDir = FileManager.default.temporaryDirectory.appendingPathComponent("chart-build", isDirectory: true)

    /// Download one chart from the FAA and compile it to `dst`.
    ///
    /// One at a time: each needs over half a gigabyte of scratch space and every core it can get, so running
    /// two together would be slower for both and could fill the device.
    private func buildOnDevice(_ e: ChartCatalog.Entry, cycle: String, to dst: URL,
                               whenPaused: NetworkActivity.PausePolicy, allowMetered: Bool) async -> URL? {
        while building {
            guard (try? await Task.sleep(nanoseconds: 250_000_000)) != nil else { return nil }   // cancelled
        }
        let fm = FileManager.default
        if Task.isCancelled { return nil }
        if let here = file(e.id, cycle: cycle) { return here }             // another request built it while we waited
        building = true
        defer { building = false }
        // Asked again here because the wait can be many minutes, and the Wi-Fi may be gone.
        if !allowMetered, !(await policy(.userInitiated)).isAllowed { return nil }
        if Task.isCancelled { return nil }
        let work = Self.buildDir
        try? fm.removeItem(at: work)                                       // anything an interrupted build left
        defer { try? fm.removeItem(at: work) }
        do {
            guard let panel = ChartPanel.bundled[e.id], let remote = FAAChartSource.zipURL(e.id, cycle: cycle),
                  hasHeadroom(for: Int(FAAChartCompiler.scratchBytes)) else { throw FAAChartCompiler.Failure.noPanel }
            let (tmp, resp) = try await NetworkActivity.download(
                from: remote, "FAA chart: \(e.id.replacingOccurrences(of: "_", with: " "))",
                .charts, .normal, whenPaused: whenPaused, endsWithCaller: true)
            defer { try? fm.removeItem(at: tmp) }
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            let zip = work.appendingPathComponent("faa.zip"), out = work.appendingPathComponent("\(e.id).mbtiles")
            try fm.moveItem(at: tmp, to: zip)
            let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            let threads = hot ? 1 : max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 1))
            let stop = FAARaster.Flag(), id = e.id
            _ = try await withTaskCancellationHandler {
                try await Task.detached(priority: .utility) {
                    try FAAChartCompiler.compile(zip: zip, tiffNamed: FAAChartSource.tiffName(id), panel: panel, cycle: cycle,
                                                 to: out, workDir: work, threads: threads, isCancelled: { stop.isSet })
                }.value
            } onCancel: { stop.set() }
            guard let r = MBTilesReader(path: out.path), r.hasTiles else { throw FAAChartCompiler.Failure.empty }
            try? fm.removeItem(at: dst)
            try fm.moveItem(at: out, to: dst)
            remember(dst.lastPathComponent, nil)
            buildFailures.removeAll { $0 == e.id }
            landed(e.id, cycle: cycle)
            return dst
        } catch {
            // A stop is not remembered in `stoppedPacks`: that keeps the map from re-queueing a download, and
            // the map never starts a build.
            let stopped = error is CancellationError || error is NetworkActivity.Paused || (error as? URLError)?.code == .cancelled
            if !stopped, !buildFailures.contains(e.id) { buildFailures.append(e.id) }
            return nil
        }
    }

    /// A pack file was just saved. Whatever asked for it, it is now the pilot's: kept until they remove it, and
    /// replaced each cycle.
    private func landed(_ id: String, cycle saved: String) {
        stoppedPacks.remove(id)
        addIntent([id])
        if saved == cycle { pruneSuperseded(only: id) }
        updateMissing(); refreshCachedBytes()
        packRevision &+= 1
    }

    /// Download `e` for `cycle`, if it is not already here or has been corrected since.
    ///
    /// ⚠️ "WI-FI ONLY" IS NOT CHECKED HERE, ON PURPOSE. This is how the map gets a chart that is missing under the
    /// view, and the owner's decision is that it always does, on any connection including cellular: flying without
    /// the chart is worse than the data it costs. Callers fetching anything else ask `DownloadPolicy` first.
    ///
    /// `expectStamp` is checked against the pack's own `faa_cycle` metadata when non-nil. The
    /// pre-cache passes it; the ordinary path does not, and the asymmetry is deliberate. A staged
    /// pack is fetched from a path that, by construction, nothing else has verified for this device:
    /// `publish_packs.py` guards the host against publishing last cycle's bytes under a new cycle
    /// number, but a pack pulled days early and then activated silently weeks later gets no second
    /// look. Since `build_chart.sh` stamps the cycle into every pack, the device can hold the
    /// publisher to its claim for the cost of one `metadata` read it is already doing.
    @discardableResult
    func ensureOnDisk(_ e: ChartCatalog.Entry, cycle: String, expectStamp: String?,
                      priority: NetworkActivity.Priority = .normal,
                      whenPaused: NetworkActivity.PausePolicy = .giveUp, askedFor: Bool = false,
                      allowMetered: Bool = false) async -> URL? {
        if isHere(e.id, cycle: cycle) { return file(e.id, cycle: cycle) }    // verified at write time
        let plain = dir.appendingPathComponent(ChartPackFile.name(e.id, cycle: cycle))
        // ENTITLEMENT BACKSTOP. Enforced here as well as at the callers for the same reason the
        // Wi-Fi rule is ("Enforced here too because 'Wi-Fi only' has to be true of every caller,
        // including ones added later"): this is the single funnel every chart download passes
        // through, so a new caller cannot route around the tier check by accident.
        //
        // Note the ordering: the on-disk check comes FIRST. A pack already downloaded keeps working
        // even if the entitlement lapses — only a NEW download is refused. See
        // `EntitlementCurrency.grants` for why revoking content already on the device is the one
        // thing this design will not do.
        guard EntitlementStore.shared.can(e.capability) else { return nil }
        // Compiling a chart costs seconds of full CPU and a gigabyte of scratch, so only a pilot's own request
        // starts one: never a pan, never a prefetch, never in the background.
        if usingFAA { return askedFor ? await buildOnDevice(e, cycle: cycle, to: plain, whenPaused: whenPaused,
                                                               allowMetered: allowMetered) : nil }
        // One chart may use nearly all the space there is, but not the last of it.
        noRoom = !hasHeadroom(for: e.bytes, reserve: Self.onScreenReserveBytes)
        if noRoom { return nil }
        // Resolved again by id: a long run holds entries from the list it started with, and if a new cycle has been
        // adopted since, their old paths would be saved under the new cycle's name.
        var e = listed(e.id, cycle: cycle) ?? e
        let key = plain.lastPathComponent
        if refused[key] == Self.promise(e), !askedFor {
            guard let now = await relisted(e, cycle: cycle), Self.promise(now) != Self.promise(e) else { return nil }
            e = now
        }
        guard let remote = e.remote else { return nil }   // malformed path (L13) → pack simply unavailable
        let label = "Chart pack: \(e.id.replacingOccurrences(of: "_", with: " "))"
        for _ in 0..<3 {                                                   // bounded (rule 2)
            guard let going = transfers[key] else {
                let t = Transfer(Task { [self, e] in
                    defer { transfers[key] = nil }
                    return await fetch(e, cycle: cycle, from: remote, key: key, label: label, expectStamp: expectStamp,
                                       priority: priority, whenPaused: whenPaused)
                })
                transfers[key] = t
                return await wait(for: t)
            }
            // Already on its way for somebody else: share it, as wanted as the most eager of us wants it.
            network.raise(label: label, to: priority)
            if let url = await wait(for: going) { return url }
            // It ended without the file. Only a request that waits out a pause (the pilot's own tap) asks again for
            // itself, and not for a pack the pilot has just stopped.
            guard whenPaused == .wait, !Task.isCancelled, !stoppedPacks.contains(e.id) else { return nil }
        }
        return nil
    }

    /// One pack transfer and the callers waiting on it.
    @MainActor private final class Transfer {
        let task: Task<URL?, Never>
        var callers = 0, left = 0
        /// The pilot removed this pack while it was on its way: do not save it.
        var unwanted = false
        init(_ task: Task<URL?, Never>) { self.task = task }
    }

    /// Wait for a shared transfer. It is told to stop only when every caller has given up on it.
    private func wait(for t: Transfer) async -> URL? {
        t.callers += 1
        return await withTaskCancellationHandler { await t.task.value } onCancel: {
            Task { @MainActor in
                t.left += 1
                if t.left >= t.callers { t.task.cancel() }
            }
        }
    }

    /// The server's list, asked for again because a pack did not match it: what it says about that pack now. A pack
    /// can be published again within a cycle, and its new file is up before the list is. At most once a minute.
    private func relisted(_ e: ChartCatalog.Entry, cycle: String) async -> ChartCatalog.Entry? {
        if let going = relisting {
            await going.value                                    // judged by the old list, a good pack is thrown away
        } else if Date().timeIntervalSince(lastRelist) >= Self.relistSeconds {
            lastRelist = Date()
            let asking = Task { await relist() }
            relisting = asking
            await asking.value
        }
        return listed(e.id, cycle: cycle)
    }

    private func relist() async {
        defer { relisting = nil }
        guard let (fresh, data) = await fetchList(), let now = catalog, !usingFAA, fresh.rolled().cycle == now.cycle else { return }
        catalog = fresh.rolled()                                          // the same cycle: no file on disk changes meaning
        writeCachedCatalog(data)
    }

    /// Get the server's list if the one in use was only remembered, or is half a day old. The one in use stays until
    /// the new one is here, so the map never waits on this.
    private func refreshList() async {
        rollIfInForce()
        guard catalog != nil else { _ = await warm(); return }
        guard !indexIsLive || Date().timeIntervalSince(listedAt) > Self.listSeconds else { return }
        guard let (fresh, data) = await fetchList() else { return }
        serverUnreachable = false; indexIsLive = true; listedAt = Date()
        adoptServer(fresh, live: true)
        writeCachedCatalog(data)
    }

    /// The list just as the server gave it: `adoptServer` has to know whether the server or this clock moved the cycle.
    private func fetchList() async -> (ChartCatalog, Data)? {
        let transport = self.transport
        #if DEBUG
        if CommandLine.arguments.contains("--chart-server-down") { return nil }
        #endif
        guard let (tmp, resp) = try? await network.run("Chart index", category: .charts, whenPaused: .giveUp, {
            try await transport(ChartCatalog.url)
        }) else { return nil }
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let data = try? Data(contentsOf: tmp),
              let list = try? JSONDecoder().decode(ChartCatalog.self, from: data) else { return nil }
        return (list, data)
    }

    /// The list entry a downloaded file is, or nil if it is not to be kept. A sound pack that is not the file the list
    /// says is checked against the list as it stands now; if that does not explain it, the pack is remembered so that
    /// panning does not fetch it again.
    private func accepted(_ tmp: URL, _ e: ChartCatalog.Entry, cycle: String, key: String, stamp: String?) async -> ChartCatalog.Entry? {
        if await Self.isExactly(tmp, e, stamp: stamp) { refused[key] = nil; return e }
        guard Self.isWhole(tmp, bytes: 0, stamp: stamp) else { return nil }       // damaged, or a sign-in page
        let now = await relisted(e, cycle: cycle) ?? e
        guard now.path == e.path else { return nil }                              // hosted elsewhere now: ask there next
        if await Self.isExactly(tmp, now, stamp: stamp) { refused[key] = nil; return now }
        refused[key] = Self.promise(now)
        return nil
    }

    /// The file the list promises for this pack.
    private static func promise(_ e: ChartCatalog.Entry) -> String { "\(e.bytes) \(e.sha256 ?? "")" }

    /// `isWhole`, and the very file the list promised when it gives a hash. Read off the main thread: a pack can be
    /// 90 MB, and the map may be moving.
    private static func isExactly(_ file: URL, _ e: ChartCatalog.Entry, stamp: String?) async -> Bool {
        guard isWhole(file, bytes: e.bytes, stamp: stamp) else { return false }
        guard let sha = e.sha256 else { return true }
        return await Task.detached(priority: .utility) { NavDataLibrary.sha256(of: file) }.value == sha
    }

    /// The transfer itself. Nothing is kept unless it checks out as a whole pack (`accepted`).
    private func fetch(_ e: ChartCatalog.Entry, cycle: String, from remote: URL, key: String, label: String, expectStamp: String?,
                       priority: NetworkActivity.Priority, whenPaused: NetworkActivity.PausePolicy) async -> URL? {
        let transport = self.transport
        do {
            let (tmp, resp) = try await network.run(label, category: .charts, priority: priority,
                                                    whenPaused: whenPaused) { try await transport(remote) }
            // The caller owns the file `download(from:)` wrote even on a non-200. Returning without
            // removing it leaks a full-size temp per failed attempt, and the retry paths above will
            // hammer the same URL — on a captive-portal Wi-Fi that is an error page per pack, per
            // attempt, filling the device with copies of it. (Same defect, same fix, as
            // NavDataLibrary.run.)
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let got = await accepted(tmp, e, cycle: cycle, key: key, stamp: expectStamp),
                  transfers[key]?.unwanted != true else { return nil }                      // removed while on its way
            let name = ChartPackFile.name(e.id, cycle: cycle, tag: ChartPackFile.tag(got.sha256))
            let dst = dir.appendingPathComponent(name)
            // A corrected pack has a name the old one does not, so this never takes a chart away.
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)
            remember(name, nil)
            pruneReplaced(e.id, by: name)
            landed(e.id, cycle: cycle)
            return dst
        } catch is NetworkActivity.Paused {
            // The pilot has chart packs switched off, before or during this transfer. Not a failure and not
            // remembered: when they switch it back on the callers ask again by themselves.
            return nil
        } catch {
            // A STOP IS REMEMBERED; a network failure is not. Both land here, and treating them
            // alike either forgets the pilot's decision (re-queued on the next pan) or gives up on a
            // pack because a tunnel dropped the link once.
            //
            // And only the pilot's own stop of THIS row counts. A caller that gave up ends it with the same error;
            // remembering that kept the pack off the map until relaunch. (A pause is caught above.) Nor does
            // stopping the next cycle's copy say anything about today's.
            let stopped = error is CancellationError || (error as? URLError)?.code == .cancelled
            if stopped, !Task.isCancelled, expectStamp == nil {
                stoppedPacks.insert(e.id)
                // Nothing of it is here, so there is nothing to keep up to date either.
                if packNames()?.contains(where: { Self.packID($0) == e.id }) == false { dropIntent(e.id) }
            }
            return nil
        }
    }

    /// Is this downloaded file the whole pack the list promised? The size is compared with the server's own figure
    /// (0 = none given): a damaged file can still open and still hold a tile, and once saved it is trusted all cycle.
    nonisolated static func isWhole(_ file: URL, bytes: Int, stamp: String?) -> Bool {
        if bytes > 0 {
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber
            guard size?.intValue == bytes else { return false }
        }
        guard let r = MBTilesReader(path: file.path), r.hasTiles else { return false }
        if let want = stamp, let got = r.metadata["faa_cycle"], got != want { return false }
        return true
    }

    /// Whether the pilot stopped this pack's download during this launch. The map's loader asks
    /// before queueing, so a stop is not undone by the next pan.
    func wasStopped(_ id: String) -> Bool { stoppedPacks.contains(id) }

    // MARK: What an area needs, and what is here

    /// How this device stands on the charts of `layers` over `rects`, or over the whole country when nil. Reads the
    /// disk once. nil while there is no chart list, which is not the same as nothing needed. Does not look at what
    /// the pilot's tier includes: ask only for layers it does.
    func coverage(of rects: [MKMapRect]? = nil, layers: [ChartLayer]) -> ChartCoverage? {
        guard let catalog else { return nil }
        let needed = ChartCoverage.needed(layers.flatMap { $0.entries(catalog) }, over: rects)
        return ChartCoverage(needed: needed, onDisk: packNames() ?? [], cycle: cycle, corrected: correctedPackIDs())
    }

    // MARK: Prefetch

    /// Catalog entries for `layer` whose bounds intersect any of `rects`.
    func packsCovering(_ rects: [MKMapRect], layer: ChartLayer) -> [ChartCatalog.Entry] {
        guard let catalog else { return [] }
        return layer.entries(catalog).filter { e in rects.contains { e.mapRect.intersects($0) } }
    }

    /// Background prefetch: download not-yet-cached packs covering `rects` for each raster layer,
    /// de-duped against in-flight downloads and **bounded by `cap` per call** so a wide area can
    /// never mass-download the country. Silently no-ops when offline / catalog unavailable.
    func prefetch(rects: [MKMapRect], layers: [ChartLayer], cap: Int = 8) async {
        guard !rects.isEmpty, await warm() else { return }
        // ⚠️ THIS CHECK WAS MISSING ENTIRELY. `NetPath`'s own comment said it existed "for the
        // BACKGROUND prefetchers", and `updateInstalledPacks` did consult it — but route and
        // around-me prefetch, the two paths that run unprompted on launch and while the pilot pans,
        // went straight to `ensureOnDisk`. Up to 8 packs per call, 30–70 MB each, on whatever link
        // happened to be up. That is the single most expensive thing this app can do without being
        // asked, and it was the one bulk path with no opinion about the connection at all.
        guard await mayPrefetch() else { return }
        for layer in layers where layer.isRaster {
            var todo = packsCovering(rects, layer: layer)
                .filter { !isCached($0) && !inFlight.contains($0.id) && !stoppedPacks.contains($0.id) }
            if todo.count > cap { todo = Array(todo.prefix(cap)) }
            for e in todo where hasHeadroom(for: e.bytes) {
                inFlight.insert(e.id)
                _ = await ensureOnDisk(e, cycle: cycle, expectStamp: nil, priority: .background)
                inFlight.remove(e.id)
            }
        }
    }

    /// Whether a download nobody asked for may start now: the pilot's connection settings, and their switch for charts.
    func mayPrefetch() async -> Bool {
        guard !network.isPaused(.charts) else { return false }
        return await policy(.background).isAllowed
    }

    /// Prefetch the packs around a single position (device GPS / Stratux fix) — used on app open so
    /// the charts for where you are are already on disk by the time you open the map.
    func prefetchAround(_ c: Coord, radiusNM: Double = 60, layers: [ChartLayer], cap: Int = 6) async {
        await prefetch(rects: [ChartGeo.rect(around: c, radiusNM: radiusNM)], layers: layers, cap: cap)
    }

    // MARK: Location

    /// The best available fix for startup prefetch: the Stratux fix when connected, else a single
    /// device-GPS fix. Returns nil when no fix is available or location permission is denied.
    func nearestFix(preferring stratux: Coord?) async -> Coord? {
        if let stratux { return stratux }
        return await location.fix()
    }

    // MARK: Offline "download all US charts"

    /// Total on-disk size of all chart packs (drives the "stored on device" readout).
    func refreshCachedBytes() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
            cachedBytes = 0; stagedBytes = 0; return
        }
        func size(_ u: URL) -> Int { (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        let packs = files.filter { $0.pathExtension == "mbtiles" }
        cachedBytes = packs.reduce(0) { $0 + size($1) }
        if let staged = catalog?.next?.cycle {
            stagedBytes = packs
                .filter { Self.packCycle($0.lastPathComponent) == staged }
                .reduce(0) { $0 + size($1) }
        } else {
            stagedBytes = 0
        }
    }

    /// Catalog bytes for the given raster layers (the full download size), and the not-yet-cached remainder.
    func totalBytes(_ layers: [ChartLayer]) -> Int { entries(for: layers).reduce(0) { $0 + $1.bytes } }
    func remainingBytes(_ layers: [ChartLayer]) -> Int { entries(for: layers).filter { !isCached($0) }.reduce(0) { $0 + $1.bytes } }
    func packCount(_ layers: [ChartLayer]) -> Int { entries(for: layers).count }

    private func entries(for layers: [ChartLayer]) -> [ChartCatalog.Entry] {
        guard let catalog else { return [] }
        return layers.filter { $0.isRaster }.flatMap { $0.entries(catalog) }
    }

    /// Who wants a pack, which decides the connection it may use. A stronger ask replaces a weaker one.
    enum Ask: Int {
        case automatic              // nobody tapped anything: obeys the Wi-Fi setting and Low Data Mode
        case pilot                  // the pilot asked: obeys the Wi-Fi setting
        case pilotOnAnyLink         // the pilot asked, and agreed to use mobile data for it
    }

    /// Download every US pack of these layers. The request is saved before it starts and holds until it is met,
    /// cancelled, or its charts are removed, so what one run does not get, a later one does.
    func startBulkDownload(layers: [ChartLayer], allowMetered: Bool = false) {
        let mine = layers.filter { $0.capability.map(EntitlementStore.shared.can) ?? false }
        guard !mine.isEmpty else { return }
        record(layers: askedLayers.union(mine))
        liftStop()
        for l in mine { layerAsks[l] = Self.stronger(layerAsks[l], allowMetered ? .pilotOnAnyLink : .pilot) }
        spreadLayerAsks()
        startRun()
    }

    /// Download these packs and keep them. Safe to call while a run is under way: they join it.
    /// `.automatic` never builds a chart from the FAA's files and does nothing after a Cancel (see `stoppedByPilot`).
    func get(_ ids: Set<String>, ask: Ask) {
        let mine = catalog.map { c in
            Set(c.entries.filter { ids.contains($0.id) && EntitlementStore.shared.can($0.capability) }.map(\.id))
        } ?? ids
        guard !mine.isEmpty, ask != .automatic || (!stoppedByPilot && !usingFAA) else { return }
        addIntent(mine)
        if ask != .automatic { liftStop(); stoppedPacks.subtract(mine); setAside.subtract(mine) }
        for id in mine { asks[id] = Self.stronger(asks[id], ask) }
        startRun()
    }

    /// Finish whatever was asked for, or is held from an older cycle, and is not here yet. Called at launch, on
    /// coming to the front, and when a connection returns. Obeys the pilot's download settings.
    func resumeDownloads() async {
        await refreshList()
        await identifyPacks()
        if !usingFAA, !stoppedByPilot {
            let left = (catalog?.entries ?? []).filter { wants($0) && !isCached($0) && !stoppedPacks.contains($0.id) }
            get(Set(left.map(\.id)), ask: .automatic)          // a run under way, for the flight say, takes these up too
        }
        await bulkTask?.value
    }

    /// The pilot's Cancel. What this run was getting and has not arrived is forgotten; an earlier request for other
    /// charts is not. Nothing resumes by itself until the pilot asks again or a new cycle needs the charts already
    /// here to be replaced.
    func cancelBulkDownload() {
        let running = Set(asks.keys), waiting = Set(layerAsks.keys)
        endRun()
        defer { bulk = .idle }                                  // last: the screen reads the record when this changes
        defaults.set(cycle, forKey: stoppedKey)
        guard let names = packNames() else { return }
        let dropped = running.subtracting(names.compactMap(Self.packID))
        let cut = askedLayers.filter { l in waiting.contains(l) || l.entries(catalog).contains { dropped.contains($0.id) } }
        for l in cut { addIntent(Set(l.entries(catalog).map(\.id))) }     // no longer wanted whole, but the rest still is
        record(layers: askedLayers.subtracting(cut))
        defaults.set(recorded.subtracting(dropped).sorted(), forKey: pinnedKey)
    }

    /// Whether the run under way is getting any of these.
    func isGetting(_ ids: Set<String>) -> Bool { bulk.isRunning && asks.keys.contains(where: ids.contains) }

    /// Whether these download without another tap, once the connection and the settings allow it. `packing`: the
    /// flight is packed by itself, which asks for them if nothing has yet.
    func comesByItself(_ ids: Set<String>, packing: Bool = false) -> Bool {
        guard !usingFAA, !stoppedByPilot, stoppedPacks.isDisjoint(with: ids) else { return false }
        return packing || ids.isSubset(of: installedPackIDs())
    }

    /// What the pilot's settings and the connection say to a download they tap now.
    func connection() async -> DownloadPolicy.Verdict { await policy(.userInitiated) }

    /// The pilot cancelled a download during this cycle and has not asked for one since.
    var stoppedByPilot: Bool { !cycle.isEmpty && defaults.string(forKey: stoppedKey) == cycle }
    /// Something the pilot did asks for charts again: a tap on a download, or a new flight plan.
    func liftStop() { defaults.removeObject(forKey: stoppedKey) }

    private static func stronger(_ a: Ask?, _ b: Ask) -> Ask { a.map { $0.rawValue > b.rawValue ? $0 : b } ?? b }

    /// Turn "this whole layer" into its packs, once there is a list to read them from.
    private func spreadLayerAsks() {
        guard let catalog else { return }
        for (layer, ask) in layerAsks {
            for e in layer.entries(catalog) {
                asks[e.id] = Self.stronger(asks[e.id], ask)
                stoppedPacks.remove(e.id)
                setAside.remove(e.id)
            }
            addIntent(Set(layer.entries(catalog).map(\.id)))
        }
        layerAsks = [:]
    }

    private func startRun() {
        guard bulkTask == nil else { return }                  // the run under way takes up what was just added
        bulkGeneration &+= 1
        let gen = bulkGeneration
        bulkTask = Task { [weak self] in await self?.runBulk(generation: gen) }
    }

    /// Let go of the run. A cancelled one may take a moment to notice, and no longer owns `bulk`.
    private func endRun() {
        bulkTask?.cancel()
        bulkTask = nil
        bulkGeneration &+= 1
        asks = [:]; layerAsks = [:]; setAside = []
    }

    private func askedEntries() -> [ChartCatalog.Entry] {
        (catalog?.entries ?? []).filter { e in
            guard let ask = asks[e.id], EntitlementStore.shared.can(e.capability) else { return false }
            return ask != .automatic || !usingFAA
        }
    }

    /// The next pack to try: what the pilot asked for first, then what the flight needs. One that failed waits for
    /// all the others.
    private func nextPack(_ tries: [String: Int]) -> ChartCatalog.Entry? {
        func rank(_ e: ChartCatalog.Entry) -> (Int, Int, Int) {
            (-(asks[e.id]?.rawValue ?? 0), tries[e.id] ?? 0, flightPacks.contains(e.id) ? 0 : 1)
        }
        let most = usingFAA ? 1 : Self.triesPerPack              // a build that failed would only fail again, slowly
        return askedEntries()
            .filter { !isCached($0) && !stoppedPacks.contains($0.id) && !setAside.contains($0.id) && (tries[$0.id] ?? 0) < most }
            .min { rank($0) < rank($1) }
    }

    /// Work through `asks`. Every exit but a replaced run releases `bulkTask`, or nothing could be downloaded again
    /// until the next launch.
    private func runBulk(generation: Int) async {
        let listed = await warm()
        guard generation == bulkGeneration else { return }
        guard listed else { endRun(); bulk = .failed("The chart list could not be loaded."); return }
        spreadLayerAsks()
        var tries: [String: Int] = [:], added = 0, failsInRow = 0, why: String?, full: String?
        while let e = nextPack(tries) {                         // bounded: a few tries for each pack of a finite list
            if tries[e.id] != nil { try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000)) }
            let ask = asks[e.id]
            why = await obstacle(to: e)
            guard generation == bulkGeneration else { return }
            let short = why == nil ? shortOfSpace(for: e) : nil
            if why != nil || short != nil {
                guard nextPack(tries)?.id == e.id, asks[e.id] == ask else { continue }   // asked for more meanwhile
                why = why ?? short
                guard let short, !flightPacks.contains(e.id) else { break }
                full = short                                    // the flight's own charts may still fit
                setAside.formUnion(askedEntries().map(\.id).filter { !flightPacks.contains($0) })
                continue
            }
            showProgress()
            tries[e.id, default: 0] += 1
            let ok = await fetchAsked(e)
            guard generation == bulkGeneration else { return }
            if ok { added += 1; failsInRow = 0 } else { failsInRow += 1 }
            if failsInRow >= Self.mostFailsInRow { why = "Several charts in a row did not arrive."; break }
        }
        finishRun(added: added, why: setAside.isEmpty ? why : full ?? why)
    }

    private func finishRun(added: Int, why: String?) {
        let left = askedEntries().filter { !isCached($0) }.map(\.id)
        let stopped = !left.isEmpty && left.allSatisfy(stoppedPacks.contains)
        let why = why ?? (stopped ? "You stopped these in Data activity." : nil)
        endRun()
        refreshCachedBytes()
        bulk = left.isEmpty ? .finished(added: added) : .incomplete(missing: left, why: why)
    }

    private func showProgress() {
        let all = askedEntries()
        bulk = .running(done: all.filter { isCached($0) }.count, total: all.count)
    }

    private func fetchAsked(_ e: ChartCatalog.Entry) async -> Bool {
        let ask = asks[e.id] ?? .automatic
        let mine = downloadingIDs.insert(e.id).inserted         // false: its own row is already downloading it
        defer { if mine { downloadingIDs.remove(e.id) } }
        return await ensureOnDisk(e, cycle: cycle, expectStamp: nil, priority: ask == .automatic ? .background : .normal,
                                  askedFor: ask != .automatic, allowMetered: ask == .pilotOnAnyLink) != nil
    }

    /// Why the run cannot go on, or nil. Asked before EVERY pack: a full set takes tens of minutes, and an iPad that
    /// began on home Wi-Fi may by now be in a car on a hotspot.
    private func obstacle(to e: ChartCatalog.Entry) async -> String? {
        if network.isPaused(.charts) { return "Chart packs are switched off in Data activity." }
        let ask = asks[e.id] ?? .automatic
        let verdict = await policy(ask == .automatic ? .background : .userInitiated)
        let agreed = ask == .pilotOnAnyLink && verdict != .offline
        return verdict.isAllowed || agreed ? nil : verdict.explanation ?? "Waiting for a connection."
    }

    /// What to say when this pack, and what is to come with it, does not fit. nil when it does.
    private func shortOfSpace(for e: ChartCatalog.Entry) -> String? {
        let ask = asks[e.id] ?? .automatic
        // Weaker asks come later, and do not hold this one back when they do not fit.
        let waiting = askedEntries().filter { !isCached($0) && !setAside.contains($0.id) && (asks[$0.id]?.rawValue ?? 0) >= ask.rawValue }
        return spaceProblem(flightPacks.contains(e.id) ? waiting.filter { flightPacks.contains($0.id) } : waiting)
    }

    /// Packs that arrive or are removed after a run ended short are no longer missing.
    private func updateMissing() {
        guard case .incomplete(let ids, let why) = bulk else { return }
        let left = (catalog?.entries ?? []).filter { ids.contains($0.id) && wants($0) && !isCached($0) }.map(\.id)
        guard left != ids else { return }
        bulk = left.isEmpty ? .finished(added: ids.count) : .incomplete(missing: left, why: why)
    }

    // MARK: When a connection returns

    /// Watch for anything that lets downloads go on: a connection, chart packs switched back on, Wi-Fi only switched
    /// off. Called at launch; later calls do nothing.
    func watchConnection() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.connectionReturned() }
        }
        monitor.start(queue: DispatchQueue(label: "charts.path"))
        pathMonitor = monitor
        let unpaused = network.$pausedCategories.map { $0.contains(.charts) }.removeDuplicates().dropFirst().filter { !$0 }
        let anyLink = DownloadPolicy.shared.$wifiOnly.removeDuplicates().dropFirst().filter { !$0 }
        switches = unpaused.merge(with: anyLink).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.connectionReturned() }
    }

    func connectionReturned() {
        linkRevision &+= 1                                      // the map asks again for what it could not get
        Task { await resumeDownloads(); await precacheNextCycle() }
    }
    // MARK: Per-region (single-pack) offline download — the Downloads page

    /// Download one pack. Idempotent. Returns whether the pack is on disk afterwards.
    @discardableResult
    func download(_ e: ChartCatalog.Entry, allowMetered: Bool = false) async -> Bool {
        // Already under way: wait for it.
        while downloadingIDs.contains(e.id) {
            guard (try? await Task.sleep(nanoseconds: 250_000_000)) != nil else { return isCached(e) }
        }
        if isCached(e) { addIntent([e.id]); return true }
        guard EntitlementStore.shared.can(e.capability) else { return false }
        // A backstop, not the primary gate: the Downloads row asks the policy first so it can offer
        // the pilot an explicit override. Enforced here too because "Wi-Fi only" has to be true of
        // every caller, including ones added later.
        if !allowMetered, !(await policy(.userInitiated)).isAllowed { return false }
        downloadingIDs.insert(e.id)
        defer { downloadingIDs.remove(e.id) }
        stoppedPacks.remove(e.id)      // tapping Download IS asking again — forget the earlier stop
        addIntent([e.id])              // before a byte moves: if this is cut short, the next launch finishes it
        // `.wait`, not the default `.giveUp`: the pilot tapped Download on this exact pack. If chart
        // packs happen to be switched off it queues visibly as "paused by you" on the Data activity
        // screen, where "Get now" will let this one row through without lifting the pause.
        return await ensureOnDisk(e, cycle: cycle, expectStamp: nil, whenPaused: .wait, askedFor: true,
                                  allowMetered: allowMetered) != nil
    }

    /// Remove one pack for good: its files, its place in the record, and any copy still on its way.
    func remove(_ e: ChartCatalog.Entry) {
        for (key, t) in transfers where Self.packID(key) == e.id { t.unwanted = true }
        asks[e.id] = nil
        // The layer is no longer wanted whole, or this pack would be back at the next launch. The others still are.
        for layer in askedLayers where layer.capability == e.capability {
            addIntent(Set(layer.entries(catalog).map(\.id)))
            record(layers: askedLayers.subtracting([layer]))
        }
        // Every cycle's copy, not just this one's: a staged pack would reappear by itself at the roll, and an
        // older one would go straight back on the map, expired.
        for name in packNames() ?? [] where Self.packID(name) == e.id {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        dropIntent(e.id); updateMissing(); refreshCachedBytes(); packRevision &+= 1
    }

    /// Delete every chart pack and forget every request — the "remove downloaded charts" action.
    func removeAllCachedCharts() {
        endRun(); cancelPrecache()
        for t in transfers.values { t.unwanted = true }
        for name in packNames() ?? [] where name.hasSuffix(".mbtiles") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        defaults.set([String](), forKey: pinnedKey)
        record(layers: [])
        bulk = .idle
        refreshCachedBytes(); packRevision &+= 1
    }
    /// True when the current network path is cellular / a personal hotspot (so the UI can confirm before a
    /// ~2 GB bulk download). One-shot: reads the first path update, then tears the monitor down.
    func isExpensiveConnection() async -> Bool {
        let path = await DownloadPolicy.currentPath()
        return path.expensive || !path.wifi
    }

    // MARK: Next-cycle pre-cache

    /// Download the NEXT cycle's packs before it takes effect, so the roll costs the pilot nothing.
    ///
    /// THE PROBLEM. FAA chart cycles roll every 56 days at 0901Z. The moment the publisher's new
    /// index.json goes live, the map starts asking for the new cycle's packs — files that do
    /// not exist — and the pilot's entire offline kit has to come down again, several gigabytes of it.
    /// `readableURL` keeps the map alive by serving last cycle's pack in the meantime, loudly labeled
    /// expired, which is the right failure but it is still a failure: the pilot discovers it when they
    /// open the app, which for a rollover that happens overnight means at the airport, on whatever
    /// connection the FBO has, possibly none.
    ///
    /// THE FIX, AND WHY IT IS ALMOST FREE. The publisher stages the new cycle under its own prefix
    /// weeks early (`publish_packs.py --stage-next`) and advertises it in the live manifest's `next`
    /// block. This downloads the staged packs — only the ones the pilot already chose — under the
    /// filename the catalog WILL ask for. Activation is then not an event: no copy, no move, no
    /// re-download, nothing scheduled for 0901Z. `file` simply begins resolving to one that has
    /// been sitting there for a fortnight. Pre-caching 40 packs and pre-caching none differ only in
    /// what the map looks like the morning after.
    ///
    /// Runs under the pilot's two settings (`DownloadPolicy`), re-checked per pack, and covers what the pilot has or
    /// has asked for — pre-caching is for keeping a kit current, never for building one.
    @discardableResult
    func precacheNextCycle(now: Date = Date()) async -> Precache {
        guard precacheTask == nil else { return precache }
        guard DownloadPolicy.shared.precacheNextCycle else { precache = .off; return precache }
        guard await warm(), let staged = catalog?.next else { precache = .idle; return precache }
        // An undateable staged block is unusable (we could not refuse to activate it early); one
        // already in force, or one that IS the live cycle, is the ordinary path's business, not ours.
        guard staged.effectiveDate != nil, !staged.isInForce(asOf: now), staged.cycle != cycle else {
            precache = .idle; return precache
        }
        let mine = staged.entries.filter { wants($0) && EntitlementStore.shared.can($0.capability) }
        guard !mine.isEmpty else { precache = .idle; return precache }

        await identifyPacks()
        let left = mine.filter { !isHere($0.id, cycle: staged.cycle) }
        guard !left.isEmpty else {
            precache = .ready(cycle: staged.cycle, packs: mine.count); return precache
        }

        // The flight's own charts first, and alone when there is no room for the rest.
        let flight = left.filter { flightPacks.contains($0.id) }
        let fits = flight.isEmpty || hasHeadroom(for: left.reduce(0) { $0 + $1.bytes })
        let todo = fits ? flight + left.filter { !flightPacks.contains($0.id) } : flight
        let need = todo.reduce(0) { $0 + $1.bytes }
        guard hasHeadroom(for: need) else {
            precache = .waiting("Not enough free space to pre-cache \(staged.cycle) "
                                + "(needs \(ByteCountFormatter.string(fromByteCount: Int64(need), countStyle: .file))).")
            return precache
        }
        let verdict = await policy(.background)
        guard verdict.isAllowed else {
            precache = .waiting(verdict.explanation ?? "Waiting.")
            return precache
        }
        // Asked again after the waits above: another call may have started, or the pilot switched it off.
        guard precacheTask == nil, DownloadPolicy.shared.precacheNextCycle else { return precache }
        precacheGeneration &+= 1
        let gen = precacheGeneration
        precacheTask = Task { [weak self] in await self?.runPrecache(staged, todo: todo, generation: gen) }
        return precache
    }

    func cancelPrecache() {
        precacheTask?.cancel()
        precacheGeneration &+= 1           // it is still finishing a transfer, and no longer owns `precache`
        precacheTask = nil
        precache = .idle
    }

    private func runPrecache(_ staged: ChartCatalog.Staged, todo: [ChartCatalog.Entry], generation: Int) async {
        // Checked after every wait: a stopped run must not clear a newer one's handle, or nothing can stop that one.
        defer { if generation == precacheGeneration { precacheTask = nil } }
        guard generation == precacheGeneration else { return }
        var done = 0
        precache = .running(done: 0, total: todo.count)
        for e in todo.prefix(4096) {                                       // bounded (rule 2)
            let verdict = await policy(.background)
            guard generation == precacheGeneration, !Task.isCancelled else { return }
            guard verdict.isAllowed else {                                 // left Wi-Fi mid-run
                precache = .waiting(verdict.explanation ?? "Waiting.")
                return
            }
            guard wants(e) else { continue }                               // removed while this one waited its turn
            // `expectStamp` holds the publisher to its claim — a staged pack carrying the OLD cycle's
            // faa_cycle stamp is the exact artifact `publish_packs.read_pack` refuses to upload, and
            // the one failure that would otherwise surface as a pilot briefing off last cycle's chart
            // with the app calling it current.
            if await ensureOnDisk(e, cycle: staged.cycle, expectStamp: staged.cycle,
                                   priority: .background) != nil { done += 1 }
            guard generation == precacheGeneration else { return }
            precache = .running(done: done, total: todo.count)
        }
        let mine = staged.entries.filter { wants($0) && EntitlementStore.shared.can($0.capability) }
        let have = mine.filter { isHere($0.id, cycle: staged.cycle) }.count
        precache = have == mine.count
            ? .ready(cycle: staged.cycle, packs: have)
            : .partial(cycle: staged.cycle, have: have, want: mine.count)
        refreshCachedBytes()
    }

    /// The staged cycle the publisher is advertising, if any.
    var stagedCycle: String? { catalog?.next?.cycle }

    /// Delete the staged cycle's packs — the pilot turning pre-caching off and reclaiming the space.
    func removeStagedPacks() {
        rollIfInForce()                                                    // once in force, they are the charts in use
        guard let staged = catalog?.next?.cycle,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        for f in files where f.pathExtension == "mbtiles" && Self.packCycle(f.lastPathComponent) == staged {
            try? FileManager.default.removeItem(at: f)
        }
        precache = .idle
        refreshCachedBytes()
    }

    /// Is there room for `bytes` with a reserve left over?
    ///
    /// Bulk work must never be the reason a device fills up: a full disk on an EFB takes the logbook, the plates and
    /// the track log with it. Proceeds when the volume cannot be queried: that is a missing answer, not a negative
    /// one, and `ensureOnDisk` cleans up after a download that cannot complete.
    private func hasHeadroom(for bytes: Int, reserve: Int64 = precacheReserveBytes) -> Bool {
        guard let free = freeSpace(dir) else { return true }
        return Int64(bytes) + reserve < free
    }

    /// The most extra space these packs take while they download. An older copy goes as soon as its new one is
    /// saved, so refreshing a full set does not need room for two of them.
    func spaceNeeded(_ list: [ChartCatalog.Entry]) -> Int {
        if usingFAA { return list.isEmpty ? 0 : list.reduce(0) { $0 + $1.bytes * 2 } + Int(FAAChartCompiler.scratchBytes) }
        let old = supersededSizes()
        let grows = list.reduce(0) { $0 + max(0, $1.bytes - (old[$1.id] ?? 0)) }
        return grows + (list.map { min($0.bytes, old[$0.id] ?? 0) }.max() ?? 0)
    }

    /// Bytes on disk, by pack id, that go once this cycle's copy, or its correction, is saved.
    private func supersededSizes() -> [String: Int] {
        var out: [String: Int] = [:]
        let corrected = correctedPackIDs()
        for name in packNames() ?? [] {
            guard Self.isOlder(name, than: cycle) || (Self.packCycle(name) == cycle && Self.packID(name).map(corrected.contains) == true)
            else { continue }
            guard let id = Self.packID(name) else { continue }
            let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path))?[.size] as? NSNumber
            out[id, default: 0] += size?.intValue ?? 0
        }
        return out
    }

    /// What to tell the pilot when these packs do not fit, or nil when they do.
    func spaceProblem(_ list: [ChartCatalog.Entry]) -> String? {
        let need = spaceNeeded(list)
        guard need > 0, !hasHeadroom(for: need) else { return nil }
        func text(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        return "Not enough space. The charts need \(text(Int64(need))), with \(text(Self.precacheReserveBytes)) left free, "
            + "and this device has \(text(freeSpace(dir) ?? 0)) free."
    }
    nonisolated static let precacheReserveBytes: Int64 = 2 * 1024 * 1024 * 1024
    /// What one chart needed on screen must leave free. Less than bulk work: a missing chart is worse than a tight disk.
    static let onScreenReserveBytes: Int64 = 200 * 1024 * 1024

    // MARK: What the pilot has, and has asked for

    /// The record of what to keep: pack ids, and layers wanted whole. It outlives any one cycle, and is what brings
    /// each new cycle's copies in. Only added to, except when the pilot removes a pack or cancels a download.
    private var recorded: Set<String> { Set(defaults.stringArray(forKey: pinnedKey) ?? []) }

    /// Layers the pilot asked for whole, so that a pack the publisher adds later is part of the request.
    var askedLayers: Set<ChartLayer> {
        Set((defaults.stringArray(forKey: layersKey) ?? []).compactMap(ChartLayer.init(rawValue:)))
    }

    private func record(layers: Set<ChartLayer>) { defaults.set(layers.map(\.rawValue).sorted(), forKey: layersKey) }

    private func wants(_ e: ChartCatalog.Entry) -> Bool {
        recorded.contains(e.id) || askedLayers.contains { $0.capability == e.capability }
    }

    private func addIntent(_ ids: Set<String>) {
        guard !ids.isSubset(of: recorded) else { return }
        defaults.set(recorded.union(ids).sorted(), forKey: pinnedKey)
    }

    private func dropIntent(_ id: String) {
        defaults.set(recorded.subtracting([id]).sorted(), forKey: pinnedKey)
    }

    /// Earlier builds did not record packs that panning or a route brought in. Taken in once, before anything is pruned.
    private func adoptPacksOnDisk() {
        guard !defaults.bool(forKey: adoptedKey), let names = packNames() else { return }
        addIntent(Set(names.compactMap(Self.packID)))
        defaults.set(true, forKey: adoptedKey)
    }

    /// Every file name in the charts folder. nil if it cannot be read, which is not the same as empty.
    private func packNames() -> [String]? { try? FileManager.default.contentsOfDirectory(atPath: dir.path) }
}

// MARK: - Route / location geometry helpers (shared by the map sheet and prefetch)

/// Map-rect helpers used both by the chart map (framing / free-pan) and by background prefetch,
/// so route-corridor and around-me selection use identical geometry.
enum ChartGeo {
    /// Per-leg rects (a pack is selected if it intersects any) — tighter than the whole-route
    /// bounding box on a diagonal route, and non-degenerate for a single-fix route. Mirrors the
    /// selection the chart map uses so prefetch and on-open loading agree on which packs a route needs.
    static func routeRects(_ points: [ResolvedLeg]) -> [MKMapRect] {
        let pts = points.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0.coord.lat, longitude: $0.coord.lon)) }
        guard let f = pts.first else { return [] }
        let eps: Double = 5_000        // map points — gives a single point some area so intersects() works
        if pts.count == 1 { return [MKMapRect(x: f.x - eps, y: f.y - eps, width: 2 * eps, height: 2 * eps)] }
        return (1..<pts.count).map { i in
            let a = pts[i - 1], b = pts[i]
            return MKMapRect(x: min(a.x, b.x) - eps, y: min(a.y, b.y) - eps,
                             width: abs(a.x - b.x) + 2 * eps, height: abs(a.y - b.y) + 2 * eps)
        }
    }

    /// The area a flight needs charts for: about `radiusNM` either side of each leg, and around `alone`, places
    /// that may not be on it. Squares along the leg, so a long diagonal one does not pull in everything
    /// inside its bounding box.
    static func corridor(_ route: [Coord], alone: [Coord] = [], radiusNM: Double = 50) -> [MKMapRect] {
        var at = alone + route.prefix(1)
        for (a, b) in zip(route, route.dropFirst()) {
            let steps = min(max(Int((Geo.nmBetween(a, b) / (radiusNM / 2)).rounded(.up)), 1), 1000)   // bounded (rule 2)
            for i in 1..<steps { at.append(Geo.interpolate(a, b, fraction: Double(i) / Double(steps))) }
            at.append(b)
        }
        return at.flatMap { c -> [MKMapRect] in
            let r = rect(around: c, radiusNM: radiusNM)
            return r.spans180thMeridian ? [r.intersection(.world), r.remainder] : [r]
        }
    }

    /// A square rect of `radiusNM` nautical miles around a coordinate (device / Stratux position).
    static func rect(around c: Coord, radiusNM: Double) -> MKMapRect {
        let center = MKMapPoint(CLLocationCoordinate2D(latitude: c.lat, longitude: c.lon))
        let d = radiusNM * 1852.0 * MKMapPointsPerMeterAtLatitude(c.lat)     // NM → metres → map points
        return MKMapRect(x: center.x - d, y: center.y - d, width: 2 * d, height: 2 * d)
    }
}

// MARK: - One-shot device location

/// A single device-GPS fix for background prefetch. Not main-actor isolated: `CLLocationManager`
/// delivers its callbacks on the thread that created it (the main thread here), and the project's
/// Swift 5 language mode doesn't enforce actor isolation on the delegate protocol. Requests are
/// coalesced — only one fix is in flight at a time.
///
/// It deliberately **does not raise a permission prompt**: a background launch/foreground prefetch
/// should be silent. It only reads location that's already authorized; the map view
/// (`ChartMapView.Coordinator.requestLocation`) is what asks for permission when the map is opened, so
/// once the pilot has used the map, later launches can prefetch around their position.
final class OneShotLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var cont: CheckedContinuation<Coord?, Never>?

    override init() {
        super.init()
        manager.delegate = self
    }

    /// One-shot fix, or nil if location isn't already authorized / no fix arrives. Extra callers while a
    /// request is in flight get nil rather than hijacking the pending continuation.
    func fix() async -> Coord? {
        if cont != nil { return nil }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: break
        default: return nil                                                 // not yet granted — stay silent
        }
        return await withCheckedContinuation { c in
            cont = c
            manager.requestLocation()
        }
    }

    private func finish(_ coord: Coord?) {
        guard let c = cont else { return }
        cont = nil
        c.resume(returning: coord)
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let l = locs.last else { finish(nil); return }
        finish(Coord(lat: l.coordinate.latitude, lon: l.coordinate.longitude))
    }

    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        finish(nil)
    }
}
