import Foundation

/// An active TFR the FAA lists without any boundary. It cannot be drawn, so it is named instead.
struct TFRUnmapped: Identifiable, Sendable, Equatable, Codable {
    let id: String            // NOTAM id, e.g. "6/0543"
    let type: TFRType
    let title: String
    let facility: String?
    let state: String?

    init(_ s: TFRParser.Stub) {
        id = s.id; type = TFRType(raw: s.type); title = s.title; facility = s.facility; state = s.state
    }

    /// The line under the TFR switch, or nil when every listed TFR is drawn.
    static func summary(_ n: Int) -> String? {
        n < 1 ? nil : n == 1 ? "1 TFR has no boundary and is not drawn" : "\(n) TFRs have no boundary and are not drawn"
    }
}

/// TFR feed status surfaced to the UI: how good the set is, plus the listed TFRs that have no boundary.
struct TFRStatus: Sendable, Equatable {
    var state: HazardFeedState
    /// Kept through a failed refresh, like the drawn set.
    var unmapped: [TFRUnmapped] = []

    static let idle = TFRStatus(state: .idle)
}

/// One pass over the feed: what was read, and what is listed but could not be read this time.
struct TFRFetch: Sendable {
    var tfrs: [TFR] = []
    var unmapped: [TFRUnmapped] = []
    var failedIDs: [String] = []
}

/// Network seam so the service's lifecycle is unit-testable without hitting the FAA (a fake in tests,
/// `LiveTFRFetcher` in the app).
protocol TFRFetching: Sendable {
    func fetchActive() async throws -> TFRFetch
}

/// Live fetch: the `exportTfrList` JSON + each active NOTAM's AIXM detail (bounded concurrency), parsed
/// by `TFRParser`. A detail that cannot be read is reported by id, never dropped quietly.
struct LiveTFRFetcher: TFRFetching {
    private static let listURL = URL(string: "https://tfr.faa.gov/tfrapi/exportTfrList")
    private static let maxConcurrent = 6

    /// The transport (tests replace it).
    var load: @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
        try await NetworkActivity.data(for: $0, "TFRs", .hazards)
    }

    private enum Detail: Sendable { case mapped(TFR), unmapped(TFRUnmapped), failed(String) }

    func fetchActive() async throws -> TFRFetch {
        guard let url = Self.listURL else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue("Obelisk/1.0", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await load(req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        // An unreadable list is a failed fetch, not "no TFRs". An empty one is too: standing TFRs
        // (the Washington DC area) mean the national list is never expected to be empty.
        guard let stubs = TFRParser.list(data), !stubs.isEmpty else { throw URLError(.cannotParseResponse) }

        let out = await details(stubs)
        // Nothing at all was read: a failed fetch, so the poller keeps the last good set.
        if out.tfrs.isEmpty && out.unmapped.isEmpty { throw URLError(.cannotLoadFromNetwork) }
        return out
    }

    private func details(_ stubs: [TFRParser.Stub]) async -> TFRFetch {
        await withTaskGroup(of: Detail.self) { group -> TFRFetch in
            var it = stubs.makeIterator()
            func addNext() { if let s = it.next() { group.addTask { await detail(s) } } }
            for _ in 0..<min(Self.maxConcurrent, stubs.count) { addNext() }
            var out = TFRFetch()
            for await r in group {                          // bounded by the list, itself capped
                switch r {
                case .mapped(let t):   out.tfrs.append(t)
                case .unmapped(let u): out.unmapped.append(u)
                case .failed(let id):  out.failedIDs.append(id)
                }
                addNext()
            }
            return out
        }
    }

    private func detail(_ s: TFRParser.Stub) async -> Detail {
        guard let u = URL(string: "https://tfr.faa.gov/download/detail_\(TFRParser.detailFile(s.id)).xml")
        else { return .failed(s.id) }
        var req = URLRequest(url: u, timeoutInterval: 25)
        req.setValue("Obelisk/1.0", forHTTPHeaderField: "User-Agent")
        // A 200 that is not a TFR record (a maintenance page) is a failure too, not "no boundary".
        guard let (d, resp) = try? await load(req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let xml = String(data: d, encoding: .utf8), TFRParser.isDetail(xml) else { return .failed(s.id) }
        return TFRParser.detail(xml, stub: s).map(Detail.mapped) ?? .unmapped(TFRUnmapped(s))
    }
}

/// Polls the FAA TFR feed while the layer is on, publishes a bounded snapshot + the instant it was
/// fetched (staleness is DISPLAYED, not hidden — TFRs are awareness context, confirm officially), and
/// mirrors it to a disk cache so a relaunch / offline start shows the last set. Edge-triggered
/// `sync(enabled:)` + exponential backoff, mirroring `EONETService`.
///
/// A TFR that is still listed but could not be read this time keeps its last known shape. The instant
/// published is then that of the OLDEST shape carried over, so the set never looks newer than it is.
actor TFRService {
    struct Config: Sendable {
        var refreshInterval: TimeInterval = 30 * 60
        var backoffBase: TimeInterval = 5 * 60
        var snapshotMaxAge: TimeInterval = 12 * 3600
        var maxTFRs = 400
        var cacheDirectory: URL? = nil
        var now: @Sendable () -> Date = { Date() }
    }
    static let attribution = "TFR data: FAA (tfr.faa.gov). Not an official briefing."

    private let config: Config
    private let fetcher: TFRFetching
    private let onUpdate: @Sendable ([TFR], Date) -> Void
    private let onStatus: (@Sendable (TFRStatus) -> Void)?

    private var pollTask: Task<Void, Never>?
    private var failureStreak = 0
    private var didLoadCache = false
    /// The last published set, seeded from the disk cache.
    private var held = Held()

    init(config: Config = Config(),
         fetcher: TFRFetching = LiveTFRFetcher(),
         onUpdate: @escaping @Sendable ([TFR], Date) -> Void,
         onStatus: (@Sendable (TFRStatus) -> Void)? = nil) {
        self.config = config; self.fetcher = fetcher; self.onUpdate = onUpdate; self.onStatus = onStatus
    }

    /// Single edge-triggered entry point — redundant calls are no-ops (no start/stop race).
    func sync(enabled: Bool) { enabled ? start() : stop() }

    /// Publish the saved set without polling. Reading a small file makes no heat, so a device too hot to
    /// poll still shows what it had, with its real age.
    func showSaved() { loadCacheOnce() }

    private func start() {
        guard pollTask == nil else { return }
        loadCacheOnce()
        post(.loading(since: held.at))
        pollTask = Task { [weak self] in await self?.loop() }
    }
    private func stop() {
        pollTask?.cancel(); pollTask = nil
        failureStreak = 0            // a re-enable starts from a fresh 5-min backoff, not inherited stale state
        post(.idle)
    }
    private func post(_ state: HazardFeedState) {
        onStatus?(TFRStatus(state: state, unmapped: held.unmapped))
    }

    private func loop() async {
        while !Task.isCancelled {
            do {
                let fetch = try await fetcher.fetchActive()
                guard !Task.isCancelled else { return }
                let now = config.now()
                held = Self.merge(fetch, into: held, now: now, limit: config.maxTFRs)
                onUpdate(held.tfrs, held.at ?? now)
                saveCache(at: held.at ?? now, savedAt: now)
                if held.missing.isEmpty {
                    failureStreak = 0
                    post(.ok)
                } else {
                    failureStreak += 1
                    post(.partial(missing: held.missing, since: held.completeAt))
                }
            } catch {
                guard !Task.isCancelled else { return }
                failureStreak += 1
                post(.failed(since: held.at, reason: error.localizedDescription))
            }
            let delay = failureStreak == 0 ? config.refreshInterval
                : min(config.backoffBase * pow(2, Double(failureStreak - 1)), 30 * 60)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
        }
    }

    // MARK: carrying over what could not be read

    struct Held: Sendable {
        var tfrs: [TFR] = []
        var unmapped: [TFRUnmapped] = []
        /// When each record was last actually read, by NOTAM id.
        var readAt: [String: Date] = [:]
        /// Listed, but not read on the last pass.
        var missing: [String] = []
        /// The age to show for the whole set: the oldest record in it.
        var at: Date?
        /// The last pass that read every listed TFR.
        var completeAt: Date?
    }

    /// Pure: the new pass, plus the previous record of each TFR that is still listed but was not read.
    /// One that is no longer listed was cancelled, and goes.
    static func merge(_ fetch: TFRFetch, into old: Held, now: Date, limit: Int) -> Held {
        let failed = Set(fetch.failedIDs)
        let kept = old.tfrs.filter { failed.contains($0.id) }
        let keptUnmapped = old.unmapped.filter { failed.contains($0.id) }
        var out = Held()
        out.tfrs = Array((kept + fetch.tfrs).prefix(limit))      // carried first: a cap must not cut them
        out.unmapped = Array((keptUnmapped + fetch.unmapped).prefix(limit))
        out.missing = fetch.failedIDs.sorted()
        for id in fetch.tfrs.map(\.id) + fetch.unmapped.map(\.id) { out.readAt[id] = now }
        for id in kept.map(\.id) + keptUnmapped.map(\.id) { out.readAt[id] = old.readAt[id] ?? old.at ?? .distantPast }
        out.at = out.readAt.values.min() ?? now
        out.completeAt = out.missing.isEmpty ? now : old.completeAt
        return out
    }

    // MARK: disk cache

    /// The optional fields are absent in a cache written by an older build.
    private struct Snapshot: Codable {
        let tfrs: [TFR]; let at: Date
        var savedAt: Date?
        var unmapped: [TFRUnmapped]?
        var readAt: [String: Date]?
        var completeAt: Date?
    }

    private var cacheURL: URL? {
        let base = config.cacheDirectory
            ?? (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                             appropriateFor: nil, create: true))
        return base?.appendingPathComponent("tfr_snapshot.json")
    }
    private func loadCacheOnce() {
        guard !didLoadCache else { return }
        didLoadCache = true
        // Judged by when it was saved: one record that could not be refreshed must not discard the rest.
        guard let url = cacheURL, let d = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: d),
              config.now().timeIntervalSince(snap.savedAt ?? snap.at) < config.snapshotMaxAge,
              !snap.tfrs.isEmpty else { return }
        held.tfrs = snap.tfrs
        held.unmapped = snap.unmapped ?? []
        held.readAt = snap.readAt ?? [:]
        held.at = snap.at
        held.completeAt = snap.completeAt
        onUpdate(snap.tfrs, snap.at)      // show the last known set immediately (offline / cold start)
    }
    private func saveCache(at: Date, savedAt: Date) {
        let snap = Snapshot(tfrs: held.tfrs, at: at, savedAt: savedAt, unmapped: held.unmapped,
                            readAt: held.readAt, completeAt: held.completeAt)
        guard let url = cacheURL, let d = try? JSONEncoder().encode(snap) else { return }
        try? d.write(to: url, options: .atomic)
    }
}
