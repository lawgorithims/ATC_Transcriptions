import Foundation
import Combine

/// What the app is doing with the connection, in the pilot's words — and the order it does it in.
///
/// THE PROBLEM, which every EFB has and none of them show you. On a weak cell link the app has more
/// work queued than the pipe can carry: a chart pack, three weather reports, a NOTAM sweep, a nav-data
/// currency check. They all proceed at once, so they all crawl, and the one the pilot actually needs —
/// the radar frame with a thunderstorm on it — finishes last or not at all. From the cockpit this
/// looks like the app has frozen. It has not; it is busy with things nobody asked for. The pilot
/// cannot see that, cannot tell whether waiting will help, and cannot do anything about it.
///
/// WHAT THIS CHANGES. Every network job registers here with a plain-language label and a priority.
/// Three things follow:
///
///   1. **A bounded queue.** Only a few jobs run at once, so a slow link is spent on a few things that
///      finish instead of many that do not. Serialising a saturated link is faster in wall-clock terms
///      for the job that matters, which is the whole point.
///   2. **Background work yields.** While anything urgent is running or waiting, background work does
///      not start. Opening radar does not have to out-race a chart prefetch.
///   3. **The pilot can see and steer it.** The queue is visible, categories can be paused, a queued
///      job can be pulled to the front, and any single row can be stopped.
///
/// This is deliberately NOT a bandwidth limiter or a scheduler with preemption: what it decides is
/// what STARTS next. It does not stop work the pilot asked for on its own initiative either —
/// cancelling a half-finished transfer wastes the bytes it already spent, which on a bad link is the
/// opposite of helping. The two exceptions are both deliberate taps or switches by the pilot: a row
/// they stop themselves (`cancel`), and a prefetch the app never asked permission for, which dies
/// when its category is switched off (`setPaused`).
@MainActor
final class NetworkActivity: ObservableObject {
    static let shared = NetworkActivity()

    // MARK: Vocabulary

    /// Plain-language grouping, chosen so a pilot can decide what to pause without knowing the
    /// architecture. These are the words that appear on screen.
    enum Category: String, CaseIterable, Identifiable, Codable {
        case radar, weather, hazards, plates, charts, navData, landability, other
        var id: String { rawValue }

        var title: String {
            switch self {
            case .radar:       return "Radar"
            case .weather:     return "Weather reports"
            case .hazards:     return "TFRs & NOTAMs"
            case .plates:      return "Approach plates"
            case .charts:      return "Chart packs"
            case .navData:     return "Procedures & airports"
            case .landability: return "Landability packs"
            case .other:       return "Other"
            }
        }

        /// Why a pilot might leave it on, or switch it off. Shown under the row.
        var blurb: String {
            switch self {
            case .radar:       return "Precipitation imagery for the map."
            case .weather:     return "METARs, TAFs, forecasts and winds aloft."
            case .hazards:     return "Temporary flight restrictions and NOTAMs."
            case .plates:      return "Approach plate PDFs you open or download."
            case .charts:      return "Sectional and IFR tile packs, including the ones loaded ahead of you."
            case .navData:     return "Coded procedures, airports, and the plate index."
            case .landability: return "Off-field landing terrain packs."
            case .other:       return "Everything else."
            }
        }

        /// Pausing these would take away something a pilot may be relying on in the air, so the UI
        /// warns rather than silently obeying. Nothing is forbidden — it is their aircraft.
        var isFlightCritical: Bool {
            self == .radar || self == .weather || self == .hazards
        }
    }

    /// How badly this job is wanted. `urgent` means a human is waiting for it on screen right now.
    enum Priority: Int, Comparable, Codable {
        case background = 0     // nobody asked: prefetch, pre-cache, currency sweeps
        case normal = 1         // the pilot started it and walked away: a bulk download
        case urgent = 2         // the pilot is looking at the spinner
        static func < (a: Priority, b: Priority) -> Bool { a.rawValue < b.rawValue }

        var label: String {
            switch self {
            case .background: return "Background"
            case .normal:     return "Requested"
            case .urgent:     return "Needed now"
            }
        }
    }

    enum State: Equatable {
        case queued, running, paused, finished, failed(String), cancelled
        var isActive: Bool { self == .queued || self == .running || self == .paused }
    }

    /// What a job does when its category is switched off.
    ///
    /// `.wait` is right for work the pilot asked for: it waits visibly rather than failing somewhere
    /// they cannot see, which is the whole reason a paused category queues instead of erroring.
    ///
    /// `.giveUp` is for a producer that RE-ASKS BY ITSELF — the map's chart loader (every pan), the
    /// route and around-me prefetchers (every fix). Parking those is what made a paused category
    /// look like it was still downloading: the parked row vanishes the moment its caller's Task is
    /// torn down by the next pan, and an identical row appears in its place a frame later. Telling
    /// the producer "no" ends that loop at the door, and the producer asks again when the pilot
    /// switches the category back on, because asking again is all those callers ever do.
    enum PausePolicy { case wait, giveUp }

    /// The pilot has this category switched off and the caller asked not to wait. A distinct type,
    /// not a `failed`, so the UI can say "paused" where it would otherwise say "download failed" —
    /// the pilot did this on purpose and must not be told their charts are broken.
    struct Paused: Error { let category: Category }

    struct Job: Identifiable, Equatable {
        let id: UUID
        let label: String               // "Radar — 10 min loop", "Chart pack: Denver"
        let category: Category
        var priority: Priority
        var state: State
        var bytes: Int                  // transferred so far, when the caller reports it
        let queuedAt: Date
        var startedAt: Date?
        /// Set by `prioritise` — "Get now" on one row. That job is admitted even though its
        /// category is paused, and THE PAUSE ITSELF IS LEFT ALONE. Un-pausing the whole category
        /// (what "Get now" used to do) meant one tap on one row silently restarted every other
        /// download the pilot had just stopped, which from the cockpit is indistinguishable from
        /// the pause not working at all.
        var overridesPause = false

        /// How long the pilot has been waiting on this one.
        func age(_ now: Date = Date()) -> TimeInterval { now.timeIntervalSince(queuedAt) }
    }

    // MARK: Observable state

    @Published private(set) var jobs: [Job] = []
    /// Categories the pilot has switched off. Work the pilot asked for queues and waits rather than
    /// failing — a paused download that silently errored would be worse than one that visibly waits.
    /// Work that asks for itself on a timer or a gesture is refused outright instead, so a paused
    /// category stops producing rows at all; see `PausePolicy`.
    ///
    /// DELIBERATELY NOT PERSISTED, unlike the two `DownloadPolicy` settings beside it. Pausing here
    /// is triage — "not right now, I need the radar" — not a standing preference, and the categories
    /// most worth pausing on a bad link are the ones most dangerous to leave off: radar, weather,
    /// TFRs. A pause that survived relaunch would mean a pilot who silenced weather once over the
    /// Rockies takes off a week later with it still silenced and nothing but a small amber icon
    /// saying so. Resetting on launch fails safe. If this is ever persisted, the expiry banner and
    /// the currency sweep need to learn about it first.
    @Published private(set) var pausedCategories: Set<Category> = []
    /// How many jobs may run at once. Lowered on a metered or constrained link, where parallelism
    /// is actively harmful: the same bytes arrive either way, but serialised they arrive in an order
    /// somebody chose.
    @Published private(set) var concurrencyLimit: Int = 3

    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    var activeJobs: [Job] { jobs.filter { $0.state.isActive } }
    var runningCount: Int { jobs.filter { $0.state == .running }.count }

    /// A one-line summary for a status pill: "3 waiting · radar first".
    var summary: String? {
        let active = activeJobs
        guard !active.isEmpty else { return nil }
        let running = active.filter { $0.state == .running }.count
        let waiting = active.count - running
        var s = "\(running) running"
        if waiting > 0 { s += " · \(waiting) waiting" }
        return s
    }

    // MARK: The admission rule

    /// Whether `candidate` may start, given what is already running and waiting.
    ///
    /// PURE, AND SEPARATE FROM THE QUEUE ON PURPOSE. This is the whole behaviour of the feature, and
    /// a scheduler is the kind of code whose bugs appear only under a load you cannot reproduce by
    /// hand. Keeping the decision a function of plain values means the rules can be tested
    /// exhaustively (`NetworkActivityTests`) rather than inferred from a stall in the cockpit.
    ///
    /// The rules, in order:
    ///   * A paused category never starts. It waits; it does not fail.
    ///   * Urgent work ignores the concurrency limit. A pilot staring at a radar spinner should not
    ///     wait on a queue slot — one extra connection costs little, and being wrong here costs the
    ///     thing the feature exists to protect.
    ///   * Background work waits while ANY higher-priority job is running or waiting. This is the
    ///     rule that stops a chart prefetch from out-racing the radar.
    ///   * Otherwise, first-come within the limit.
    nonisolated static func mayStart(
        candidate: Priority,
        categoryPaused: Bool,
        running: [Priority],
        waitingAhead: [Priority],
        limit: Int
    ) -> Bool {
        if categoryPaused { return false }
        if candidate == .urgent { return true }
        if candidate == .background {
            if running.contains(where: { $0 > .background }) { return false }
            if waitingAhead.contains(where: { $0 > .background }) { return false }
        }
        if waitingAhead.contains(where: { $0 > candidate }) { return false }
        // An equal that asked first has a claim on a free slot, whichever of the two happens to be woken first.
        // Without this a long run of plates could keep passing a TFR request that was ahead of it.
        let equalsAhead = waitingAhead.filter { $0 == candidate }.count
        return running.count + equalsAhead < max(1, limit)
    }

    // MARK: Running work

    /// Register a job, wait for a turn, run it, and report the outcome.
    ///
    /// The work closure is the caller's existing network call, unchanged. Everything here is
    /// bookkeeping around it, so adopting this at a call site is one line and cannot alter what the
    /// call does — only when it starts.
    /// `throws`, not `rethrows`, because this can fail for a reason the WORK did not: the pilot
    /// stopped it while it was waiting. With `rethrows` a non-throwing closure made that
    /// inexpressible, and the only way to return was to run the work anyway — a Stop button whose
    /// effect is to start the download immediately. Every caller already sits inside `try`/`try?`
    /// because `URLSession` throws, so nothing at the call sites changed.
    @discardableResult
    func run<T>(_ label: String,
                category: Category,
                priority: Priority = .normal,
                whenPaused: PausePolicy = .wait,
                endsWithCaller: Bool = false,
                _ work: @escaping () async throws -> T) async throws -> T {
        // Refused at the door, before a row is ever created — see `PausePolicy.giveUp`.
        if whenPaused == .giveUp, pausedCategories.contains(category) { throw Paused(category: category) }

        let id = UUID()
        jobs.append(Job(id: id, label: label, category: category, priority: priority,
                        state: .queued, bytes: 0, queuedAt: Date(), startedAt: nil))
        trim()
        let admitted = await waitForTurn(id, whenPaused: whenPaused)
        defer { pump() }
        guard admitted else { throw Paused(category: category) }

        guard let i = index(id) else { throw CancellationError() }   // dropped from the list entirely
        guard jobs[i].state != .cancelled else { throw CancellationError() }
        update(id) { $0.state = .running; $0.startedAt = Date() }

        // THE WORK RUNS IN A CHILD TASK so that `cancel(id)` can reach it. Without a handle a
        // running row had no stop at all: the queue could refuse to START work but never end it, so
        // a 70 MB chart pack crawling over a link that cannot carry it was unstoppable from the one
        // screen that exists to give the pilot control of the link. `URLSession`'s async methods
        // honour task cancellation, so cancelling this is what actually ends the transfer.
        let task = Task { try await work() }
        stoppers[id] = { task.cancel() }
        defer { stoppers[id] = nil; endedByPause.remove(id) }
        do {
            // The transfer outlives a cancelled caller unless the caller asked otherwise.
            let out = endsWithCaller
                ? try await withTaskCancellationHandler { try await task.value } onCancel: { Task { @MainActor in self.cancel(id) } }
                : try await task.value
            update(id) { $0.state = .finished }
            return out
        } catch {
            // Do NOT overwrite a deliberate stop with "Did not finish." — `cancel` already set
            // `.cancelled`, and the row must keep saying the pilot stopped it.
            if let i = index(id), jobs[i].state != .cancelled {
                update(id) { $0.state = .failed(Self.plainError(error)) }
            }
            // Ended by the category switch, not by a tap on this row: the caller has to be able to tell.
            if endedByPause.contains(id) { throw Paused(category: category) }
            throw error
        }
    }

    /// Park until the admission rule says this job may start. `false` means the job gave up because
    /// its category is paused and the caller asked not to wait (`PausePolicy.giveUp`).
    @discardableResult
    private func waitForTurn(_ id: UUID, whenPaused: PausePolicy) async -> Bool {
        while true {                                            // bounded by pump()/cancel (rule 2)
            guard let i = index(id) else { return true }        // gone — run() turns this into a throw
            let me = jobs[i]
            if me.state == .cancelled { return true }           // run() throws CancellationError
            // A category pause does not apply to a row the pilot explicitly asked for with "Get now".
            let blocked = pausedCategories.contains(me.category) && !me.overridesPause
            if blocked, whenPaused == .giveUp {
                jobs.remove(at: i)        // leave no row behind: nobody is waiting on this any more
                return false
            }
            // Only rows that could take a turn. One the pilot has switched off holds nobody back: a parked
            // plate used to keep every TFR and NOTAM request waiting for as long as plates were off.
            let ahead = jobs.prefix(i).filter {
                ($0.state == .queued || $0.state == .paused)
                    && (!pausedCategories.contains($0.category) || $0.overridesPause)
            }.map(\.priority)
            let running = jobs.filter { $0.state == .running }.map(\.priority)
            if Self.mayStart(candidate: me.priority,
                             categoryPaused: blocked,
                             running: running, waitingAhead: Array(ahead), limit: concurrencyLimit) {
                return true
            }
            // Already cancelled: parking would resume at once, and this loop would hold the main actor for ever.
            if Task.isCancelled { update(id) { $0.state = .cancelled }; return true }
            update(id) { $0.state = blocked ? .paused : .queued }
            // ⚠️ CANCELLATION HAS TO REACH A PARKED JOB. A caller that cancels its own Task while
            // this one is waiting for a turn would otherwise leave the continuation un-resumed
            // forever: the task never finishes, its `defer` never runs, and the row sits in the
            // queue as "waiting" with nothing left to wait for. Nothing exercised that until a
            // caller with its own Cancel button was wired in — the landability packs — because
            // every earlier caller runs to completion once queued.
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    guard !Task.isCancelled else { return c.resume() }
                    waiters[id] = c
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.noteCancelled(id) }
            }
        }
    }

    /// Stop handles for jobs that are RUNNING, so `cancel` can end the transfer and not merely
    /// recolour the row. Keyed by job id and torn down by `run`'s `defer`.
    private var stoppers: [UUID: () -> Void] = [:]
    /// Running rows that a pause ended. Emptied by `run`, like `stoppers`.
    private var endedByPause: Set<UUID> = []

    /// Mark a job cancelled from outside the actor and wake it, so `waitForTurn` re-evaluates,
    /// sees `.cancelled` and lets `run` throw. Safe if the job already finished or was resumed.
    private func noteCancelled(_ id: UUID) {
        if let i = index(id), jobs[i].state != .running { jobs[i].state = .cancelled }
        pump()
    }

    /// Wake every waiter so each re-evaluates the rule. Called whenever the answer could have
    /// changed: a job finished, a pause flipped, a priority was raised, the limit moved.
    ///
    /// Waking all of them rather than picking a winner keeps the decision in ONE place — the rule
    /// above — instead of splitting it between an admission test and a scheduling heuristic that can
    /// disagree with it. The cost is a few resumed continuations that immediately park again.
    private func pump() {
        let waking = waiters
        waiters.removeAll()
        for (_, c) in waking { c.resume() }
    }

    // MARK: Pilot controls

    func setPaused(_ category: Category, _ paused: Bool) {
        if paused { pausedCategories.insert(category) } else { pausedCategories.remove(category) }
        for i in jobs.indices where jobs[i].category == category && jobs[i].state.isActive {
            if jobs[i].state == .running {
                // WORK THE APP STARTED WITHOUT BEING ASKED STOPS HERE. Leaving a prefetch running
                // through a pause is why "switch chart packs off" read as doing nothing: the pilot
                // switches it off, the row keeps spinning, and the next pan queues another one. The
                // bytes a prefetch has spent were never asked for, so they are the cheapest thing in
                // the app to throw away.
                //
                // Work the PILOT asked for keeps going and is theirs to stop on its own row. A pause
                // is triage — "not right now, I need the radar" — not a reason to discard the
                // download they are actually waiting on.
                if paused, jobs[i].priority == .background { endedByPause.insert(jobs[i].id); cancel(jobs[i].id) }
            } else if !jobs[i].overridesPause {
                jobs[i].state = paused ? .paused : .queued
            }
        }
        pump()
    }

    func isPaused(_ category: Category) -> Bool { pausedCategories.contains(category) }

    /// Pull a queued job to the front and mark it as wanted now. Does not disturb anything already
    /// running — see the note at the top about not throwing away bytes already spent.
    func prioritise(_ id: UUID) {
        guard let i = index(id), jobs[i].state != .running else { return }
        var job = jobs.remove(at: i)
        job.priority = .urgent
        job.state = .queued
        job.overridesPause = true                  // this ONE row jumps the pause; the pause stands
        jobs.insert(job, at: 0)
        pump()
    }

    /// Somebody who wants it more has joined the job with this label: treat it as theirs too. A background
    /// row raised this way is no longer thrown away by a pause.
    func raise(label: String, to priority: Priority) {
        var changed = false
        for i in jobs.indices where jobs[i].label == label && jobs[i].state.isActive && jobs[i].priority < priority {
            jobs[i].priority = priority
            changed = true
        }
        if changed { pump() }
    }

    /// Stop a job. One that has not started simply leaves the queue; a RUNNING one is cancelled at
    /// its `URLSession` task, which discards the bytes it has already pulled.
    ///
    /// ⚠️ THIS USED TO REFUSE RUNNING WORK, on the grounds that spent bytes are spent either way and
    /// restarting a half-finished transfer on a bad link is the opposite of helping. That reasoning
    /// is right for a METAR and wrong for a chart pack: tens of megabytes over a link that cannot
    /// carry them, with the pilot watching the screen whose entire purpose is to give them control
    /// of the link, and no way to stop it. So the choice is the pilot's and the row says what it
    /// costs. Note what did NOT change: `setPaused` still never stops work the pilot asked for, so
    /// the only way a requested transfer dies is a deliberate tap on its own row.
    func cancel(_ id: UUID) {
        guard let i = index(id), jobs[i].state.isActive else { return }
        jobs[i].state = .cancelled
        stoppers[id]?()
        pump()
    }

    /// Reported by callers that know their transfer size, so the UI can say "4.2 MB so far".
    func report(_ id: UUID, bytes: Int) { update(id) { $0.bytes = bytes } }

    /// Narrow the pipe on a link that cannot use it. Called by whoever knows the path state.
    func setConcurrencyLimit(_ n: Int) {
        concurrencyLimit = max(1, min(8, n))
        pump()
    }

    /// Match the queue depth to the link.
    ///
    /// On a cellular or metered path, running three transfers at once does not move more bytes —
    /// it divides the same bytes among three jobs so that all three finish late. One at a time
    /// means the first thing in the queue finishes FIRST, and on a bad link the first thing is the
    /// thing the pilot asked for. Urgent work is exempt from the limit either way, so narrowing it
    /// cannot delay the radar frame; it only stops background work from fanning out behind it.
    func refreshLimitFromPath() async {
        let path = await DownloadPolicy.currentPath()
        setConcurrencyLimit(path.expensive || path.constrained ? 1 : 3)
    }

    // MARK: Housekeeping

    private func index(_ id: UUID) -> Int? { jobs.firstIndex { $0.id == id } }

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        guard let i = index(id) else { return }
        change(&jobs[i])
    }

    /// Keep a short tail of finished jobs for the "what just happened" read, and bound the array.
    private func trim() {
        guard jobs.count > 60 else { return }
        var kept: [Job] = []
        var finished = 0
        for job in jobs.reversed() {
            if job.state.isActive { kept.append(job); continue }
            finished += 1
            if finished <= 20 { kept.append(job) }
        }
        jobs = kept.reversed()
    }

    /// Error text a pilot can act on, not an NSError dump.
    nonisolated static func plainError(_ error: Error) -> String {
        let ns = error as NSError
        switch (ns.domain, ns.code) {
        case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet): return "No connection."
        case (NSURLErrorDomain, NSURLErrorTimedOut):               return "Timed out."
        case (NSURLErrorDomain, NSURLErrorNetworkConnectionLost):  return "Connection dropped."
        case (NSURLErrorDomain, NSURLErrorCancelled):              return "Cancelled."
        default: return "Did not finish."
        }
    }
}

// MARK: - Drop-in wrappers for the call sites

/// Thin equivalents of the `URLSession.shared` calls this app already makes. Adopting the queue at a
/// call site is a one-line substitution that cannot change what the request DOES — only when it
/// starts and whether the pilot can see it. That property is what made it safe to convert every
/// network path in the app in one pass.
extension NetworkActivity {
    @MainActor
    static func data(for req: URLRequest, _ label: String, _ category: Category,
                     _ priority: Priority = .normal,
                     whenPaused: PausePolicy = .wait) async throws -> (Data, URLResponse) {
        try await shared.run(label, category: category, priority: priority, whenPaused: whenPaused) {
            try await URLSession.shared.data(for: req)
        }
    }

    @MainActor
    static func download(for req: URLRequest, _ label: String, _ category: Category,
                         _ priority: Priority = .normal,
                         whenPaused: PausePolicy = .wait) async throws -> (URL, URLResponse) {
        try await shared.run(label, category: category, priority: priority, whenPaused: whenPaused) {
            try await URLSession.shared.download(for: req)
        }
    }

    @MainActor
    static func download(from url: URL, _ label: String, _ category: Category,
                         _ priority: Priority = .normal,
                         whenPaused: PausePolicy = .wait, endsWithCaller: Bool = false) async throws -> (URL, URLResponse) {
        try await shared.run(label, category: category, priority: priority, whenPaused: whenPaused, endsWithCaller: endsWithCaller) {
            try await URLSession.shared.download(from: url)
        }
    }
}
