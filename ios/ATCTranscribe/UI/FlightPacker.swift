import Foundation
import Combine
import MapKit
import UIKit

/// Where one flight goes: the area it needs charts for and the airports it needs plates for.
struct FlightArea: @unchecked Sendable {
    let key: String
    let rects: [MKMapRect]
    let airports: [String]
    /// Filed places that could not be located, so their charts cannot be checked.
    let unlocated: [String]

    /// Looks every place up in the navigation database: call it off the main actor.
    static func of(_ plan: FlightPlan) -> FlightArea {
        let (placed, lost) = place(plan)
        let route = ProcedureRoute.resolve(placed).map(\.coord)
        func spot(_ ident: String) -> Coord? { resolved(ident, .airport, near: route.last) }
        let destination = spot(placed.destination)
        var rects = ChartGeo.corridor(route, alone: [spot(placed.departure), destination].compactMap { $0 })
        // A diversion is flown from the destination, so the way to the alternate counts too.
        if let alternate = spot(placed.alternate) {
            rects += ChartGeo.corridor([destination ?? route.last, alternate].compactMap { $0 })
        }
        return FlightArea(key: key(plan), rects: rects, airports: PlateBag.routeAirports(plan), unlocated: Array(Set(lost)).sorted())
    }

    /// The plan with every airport the route resolver would skip put in by its position, and the places nothing can
    /// locate. The resolver looks for "06A", but the database has K06A; and it takes the airport S50 for an airway.
    private static func place(_ plan: FlightPlan) -> (plan: FlightPlan, lost: [String]) {
        var out = plan, lost: [String] = []
        let ends: [WritableKeyPath<FlightPlan, String>] = [\.departure, \.destination, \.alternate]
        for end in ends {
            let ident = tidy(plan[keyPath: end])
            guard !ident.isEmpty, resolved(ident, .airport) == nil else { continue }
            if let c = airport(ident) { out[keyPath: end] = UserPoint.token(c) } else { lost.append(ident) }
        }
        let route = plan.route.map(tidy)
        for i in route.indices.prefix(ProcedureRoute.maxEnroute) {
            let ident = route[i], kind = RouteLeg.classify(ident)
            guard !ident.isEmpty, ident != "DCT", ident != "DIRECT" else { continue }
            if kind == .airway, !Airways.fixes(of: ident).isEmpty {
                let on = i > 0 && i + 1 < route.count && Airways.segment(of: ident, from: route[i - 1], to: route[i + 1]).count > 1
                if !on, !Procedures.forAirport(ident).isEmpty { lost.append(ident) }       // T45 is an airport as well
                continue
            }
            if kind != .airway, resolved(ident, kind) != nil { continue }
            if let c = airport(ident) { out.route[i] = UserPoint.token(c) } else if isPlace(ident, kind) { lost.append(ident) }
        }
        return (out, lost)
    }

    private static func tidy(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces).uppercased() }

    private static func resolved(_ ident: String, _ kind: RouteKind, near: Coord? = nil) -> Coord? {
        ident.isEmpty ? nil : RouteResolver.resolve([RouteLeg(ident: ident, kind: kind)], seed: near).points.first?.coord
    }

    /// An airport by the code the FAA files it under: the database adds a K to most three-character ones. Failing
    /// that, by its coded runways.
    private static func airport(_ ident: String) -> Coord? {
        (ident.count == 3 ? resolved("K" + ident, .airport) : nil) ?? resolved(ident, .airport) ?? ProcedureRoute.fieldPosition(ident)
    }

    /// Whether a token that cannot be located is a place at all, and not the name of a SID or STAR, a speed and
    /// level, or an airway this device does not know.
    private static func isPlace(_ ident: String, _ kind: RouteKind) -> Bool {
        if !Procedures.forAirport(ident).isEmpty { return true }
        guard kind == .other else { return kind != .airway }
        return ident.range(of: "^(?=.*[0-9])(?![A-Z]{3}[0-9]$)[A-Z0-9]{3,4}$", options: .regularExpression) != nil
    }

    /// A plan can hold just a callsign or an altitude.
    static func goesSomewhere(_ plan: FlightPlan?) -> Bool {
        guard let plan else { return false }
        return ([plan.departure, plan.destination, plan.alternate] + plan.route)
            .contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Changes only when where the flight goes does: not with an altitude, a squawk or a callsign.
    static func key(_ plan: FlightPlan) -> String {
        let places = [plan.departure, plan.destination, plan.alternate] + plan.route
        let procedures = plan.loadedProcedures.map { "\($0.kind) \($0.airport) \($0.ident) \($0.transition)" }
        return (places.map { $0.trimmingCharacters(in: .whitespaces).uppercased() } + procedures).joined(separator: "|")
    }
}

/// How this device stands for the filed flight.
struct FlightPackStatus: Equatable {
    struct Plates: Equatable { var needed = 0, missing = 0 }

    /// Which flight this is about (`FlightArea.key`).
    var key = ""
    /// nil while there is no chart list to check against.
    var charts: ChartCoverage?
    var chartDates: DataProvenance
    var plates: Plates
    var plateDates: DataProvenance
    /// Chart layers the pilot's tier does not have. Neither packed nor missing.
    var notIncluded: [ChartLayer] = []
    var unlocated: [String] = []
    /// What a download tapped now would meet.
    var link = DownloadPolicy.Verdict.allowed
    var isDownloading = false
    /// Whether what is missing downloads without another tap once the connection allows it.
    var comesByItself = false
    /// Plates are missing, and approach plates are switched off in Data activity.
    var platesOff = false
    /// Why the last download of these charts ended short, or why the next one cannot start.
    var problem: String?

    var chartsMissing: Int { charts?.missing.count ?? 0 }
    var chartsOlder: Int { charts?.older.count ?? 0 }
    /// Of this cycle and here, but corrected since.
    var chartsCorrected: Int { charts?.corrected.count ?? 0 }
    var missing: Int { chartsMissing + plates.missing + (charts == nil ? 1 : 0) }
    var toGet: Int { missing + chartsOlder + chartsCorrected }
    var bytesToGet: Int { charts?.bytesToGet ?? 0 }
    /// Everything is here. It can still have expired, when nothing newer is offered.
    var isPacked: Bool { toGet == 0 }
    /// No chart and no plate goes with this flight, so there is nothing to call packed.
    var hasNothing: Bool { charts?.needed == 0 && plates.needed == 0 }
    func isReady(asOf now: Date = Date()) -> Bool {
        let expired = [charts?.needed == 0 ? .unknown : chartDates, plates.needed == 0 ? .unknown : plateDates]
            .contains { $0.currency(asOf: now).isExpired }
        return isPacked && !hasNothing && unlocated.isEmpty && !expired
    }
}

/// The bar that says, before departure, that the flight is not packed, or could not all be checked.
struct FlightPackNotice: Equatable {
    /// Both include the places that could not be located: their charts may be missing.
    let missing: Int, toGet: Int
    let headline: String, detail: String
    let isDownloading: Bool

    @MainActor static func make(_ s: FlightPackStatus, inFlight: Bool) -> FlightPackNotice? {
        let unknown = s.unlocated.count
        guard !s.isPacked || unknown > 0 else { return nil }
        return FlightPackNotice(missing: s.missing + unknown, toGet: s.toGet + unknown, headline: headline(s), detail: detail(s, inFlight: inFlight),
                                isDownloading: s.isDownloading)
    }

    private static func headline(_ s: FlightPackStatus) -> String {
        let gone = [count(s.chartsMissing, "chart"), count(s.plates.missing, "plate")].compactMap { $0 }
        if !gone.isEmpty { return "This flight is missing " + gone.joined(separator: " and ") }
        if s.charts == nil { return "Charts for this flight could not be checked" }
        if s.isPacked { return "Charts near \(FlightPackRows.names(s.unlocated)) could not be checked" }
        if s.chartsOlder == 0 {
            return "\(count(s.chartsCorrected, "chart") ?? "") for this flight \(s.chartsCorrected == 1 ? "has" : "have") been corrected"
        }
        return "\(count(s.chartsOlder, "chart") ?? "") for this flight \(s.chartsOlder == 1 ? "is" : "are") out of date"
    }

    /// In the air the connection comes and goes. The text must not change each time it does.
    @MainActor private static func detail(_ s: FlightPackStatus, inFlight: Bool) -> String {
        if s.isPacked { return "Not found in the navigation data. Tap for details." }
        if inFlight { return "Not up to date on this \(DeviceName.short). Tap for details." }
        if s.isDownloading { return "Downloading now. Tap for details." }
        if s.link == .offline { return "Connect to the internet before you go. Tap for details." }
        if s.link == .needsWiFi, s.bytesToGet > 0 {
            return s.comesByItself ? "Waiting for Wi-Fi. Tap to download now instead." : "Nothing is downloading. Tap to pack before you go."
        }
        if s.platesOff { return "Approach plates are switched off in Data activity. Tap for details." }
        return "Tap to pack before you go."
    }

    static func count(_ n: Int, _ what: String) -> String? { n == 0 ? nil : "\(n) \(what)\(n == 1 ? "" : "s")" }

    /// What the pilot dismissed. It stays dismissed until the flight changes, or there is something worse to say.
    struct Dismissed: Codable, Equatable {
        var key: String, missing: Int, toGet: Int
        /// Dismissed while it was still downloading: if that then ends short, it has to be said once more.
        var whileDownloading: Bool
    }

    func shows(after d: Dismissed?, key: String, inFlight: Bool) -> Bool {
        guard let d else { return true }
        if missing > d.missing || toGet > d.toGet { return true }
        if inFlight { return false }                                // an amended route is not news by itself
        return d.key != key || (d.whileDownloading && !isDownloading)
    }
}

/// Packs the filed flight: every chart of every layer the pilot's tier includes, and every plate. It works by itself
/// when a plan is filed or edited, at launch, on coming to the front and when a connection returns, and on the
/// Pack button. It also says how the flight stands.
@MainActor
final class FlightPacker: ObservableObject {
    @Published private(set) var status: FlightPackStatus?
    @Published private(set) var notice: FlightPackNotice?

    struct Hooks {
        /// The pilot's switch for packing by itself.
        var automatic: @MainActor () -> Bool = { true }
        var inFlight: @MainActor () -> Bool = { false }
        var can: @MainActor (Capability) -> Bool = { EntitlementStore.shared.can($0) }
        var platesOff: @MainActor () -> Bool = { NetworkActivity.shared.isPaused(.plates) }
        var plates: @Sendable ([String]) -> FlightPackStatus.Plates = FlightPacker.platesOnDevice
        /// How long after the last edit to begin, and how long a download may run before the notice mentions it.
        var settle = 3.0, quiet = 20.0
    }

    private let library: ChartLibrary, bag: PlateBag, defaults: UserDefaults
    private let hooks: Hooks
    private var area: FlightArea?
    private var key = ""
    private var edits: Task<Void, Never>?, pending: Task<Void, Never>?
    private var watching: Set<AnyCancellable> = []
    private var quietUntil = Date.distantPast
    /// Nothing is said until the first look at a new plan is complete.
    private var settling = false
    /// The refresh under way. The next waits for it, so an older answer never replaces a newer one.
    private var refreshing: Task<Void, Never>?

    // The plate job for this flight. One that failed is tried again on the next occasion, not at once.
    private var platesFor: String?, platesTried = "", platesCancelled = "", platesAsked = false
    /// The flight the pilot tapped Pack for. It is then finished by itself, even with the switch off.
    private var packedByHand = ""
    private var mayPack: Bool { hooks.automatic() || (packedByHand == key && !key.isEmpty) }

    private static let dismissedKey = "atc.flightPackNoticeDismissed"
    static let layers: [ChartLayer] = [.sectional, .ifrLow, .ifrHigh]

    init(library: ChartLibrary, bag: PlateBag, defaults: UserDefaults = .standard, hooks: Hooks) {
        self.library = library; self.bag = bag; self.defaults = defaults; self.hooks = hooks
        library.$packRevision.dropFirst().map { _ in }.merge(with: library.$bulk.dropFirst().map { _ in })
            .sink { [weak self] in self?.refreshSoon() }.store(in: &watching)
        bag.$job.map { $0.done / 10 }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.refreshSoon() }.store(in: &watching)
        bag.$cachedCount.removeDuplicates().dropFirst()          // plates cleared, say
            .sink { [weak self] _ in self?.refreshSoon() }.store(in: &watching)
        NetworkActivity.shared.$pausedCategories.map { $0.contains(.plates) }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.refreshSoon() }.store(in: &watching)
        EntitlementStore.shared.$gate.dropFirst().sink { [weak self] _ in self?.refreshSoon() }.store(in: &watching)
        library.$linkRevision.dropFirst().debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in Task { await self?.packAgain() } }.store(in: &watching)
        bag.$job.map(\.running).removeDuplicates().dropFirst().filter { !$0 }
            .sink { [weak self] _ in Task { @MainActor in self?.plateJobEnded() } }.store(in: &watching)
    }

    // MARK: When to pack

    /// The plan was filed, edited or cleared. A new place to go asks for charts again, even after a Cancel.
    /// `restored`: it is the plan from the last launch, not something the pilot has just done.
    func planChanged(_ plan: FlightPlan?, restored: Bool = false) {
        let new = plan.map(FlightArea.key) ?? ""
        guard new != key else { return }
        if !restored, plan != nil { library.liftStop() }
        edits?.cancel()
        key = new; settling = true
        area = nil; status = nil; notice = nil                   // all three were about the flight before
        let wait = restored ? 0 : hooks.settle
        edits = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.take(plan)
        }
    }

    /// Launch, and each time the app comes to the front. The first call takes in the plan restored at launch.
    func appBecameActive(_ plan: FlightPlan?) async {
        let before = key
        planChanged(plan, restored: true)
        await edits?.value
        if key == before { await packAgain() }
    }

    private func take(_ plan: FlightPlan?) async {
        let mine = key
        let found = await Task.detached(priority: .utility) { plan.map(FlightArea.of) }.value
        guard mine == key else { return }
        area = FlightArea.goesSomewhere(plan) ? found : nil
        beginQuiet()
        await packAutomatically()
        guard mine == key else { return }
        settling = false
        updateNotice()
        guard area != nil, mayPack else { return }
        // The next cycle's copies of these, once they are here.
        let library = self.library
        Task { await library.resumeDownloads(); await library.precacheNextCycle() }
    }

    /// Something that stopped packing may be over: a failed or refused download may be tried again.
    func packAgain() async {
        platesTried = ""
        await packAutomatically()
    }

    private func packAutomatically() async {
        await refresh()
        guard let status, status.key == key, mayPack else { return }
        library.get(Set((status.charts?.toGet ?? []).map(\.id)), ask: .automatic)
        packPlates(asked: false)
    }

    /// The Pack button. `anyLink`: the pilot agreed to mobile data. Charts that have to wait are recorded, and arrive
    /// when the connection allows. Returns what the connection said.
    @discardableResult
    func packNow(anyLink: Bool = false) async -> DownloadPolicy.Verdict {
        for _ in 0..<8 where settling { await edits?.value }     // a plan just edited: pack the new one
        packedByHand = key
        await refresh()
        guard let status, status.key == key else { return .allowed }
        library.get(Set((status.charts?.toGet ?? []).map(\.id)), ask: anyLink ? .pilotOnAnyLink : .pilot)
        packPlates(asked: true)
        return status.link
    }

    // MARK: Plates

    private func packPlates(asked: Bool) {
        guard let area, let status, status.plates.missing > 0 else { return }
        guard asked || (status.link != .offline && area.key != platesTried && area.key != platesCancelled) else { return }
        // A region bundle, say, is under way: this one follows it.
        guard !bag.isRunning else { platesAsked = platesAsked || asked; return }
        platesTried = area.key; platesCancelled = ""; platesAsked = false
        bag.download(airports: area.airports, label: "Your flight · \(area.airports.joined(separator: ", "))")
        platesFor = bag.isRunning ? area.key : nil
    }

    private func plateJobEnded() {
        let job = bag.job
        if let mine = platesFor, Self.wasCancelled(done: job.done, total: job.total) { platesCancelled = mine }
        platesFor = nil
        Task {
            await refresh()
            guard platesAsked || mayPack else { return }
            packPlates(asked: platesAsked)
        }
    }

    /// A plate job tries every plate unless the pilot stops it.
    nonisolated static func wasCancelled(done: Int, total: Int) -> Bool { done < total }

    @Sendable nonisolated static func platesOnDevice(_ airports: [String]) -> FlightPackStatus.Plates {
        var out = FlightPackStatus.Plates(), seen: Set<String> = []
        for airport in airports.prefix(128) {
            for p in Procedures.forAirport(airport) where !p.pdf.isEmpty && seen.insert(p.pdf).inserted {
                out.needed += 1
                if !PlateStore.isCached(p) { out.missing += 1 }
            }
        }
        return out
    }

    // MARK: How the flight stands

    /// At most twice a second: packs and plates land in bursts.
    private func refreshSoon() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.pending = nil
            await self?.refresh()
        }
    }

    func refresh() async {
        let before = refreshing
        let mine = Task { [weak self] in
            await before?.value
            await self?.lookAgain()
        }
        refreshing = mine
        await mine.value
    }

    private func lookAgain() async {
        guard let area else {
            if !settling { library.flightPacks = [] }
            if status != nil { status = nil }
            updateNotice(); return
        }
        _ = await library.warm()
        let count = hooks.plates
        let plates = await Task.detached(priority: .utility) { count(area.airports) }.value
        let link = await library.connection()
        guard area.key == self.area?.key else { return }           // the refresh for the new plan follows
        let new = look(area, plates: plates, link: link)
        if new != status { status = new }
        updateNotice()
    }

    private func look(_ area: FlightArea, plates: FlightPackStatus.Plates, link: DownloadPolicy.Verdict) -> FlightPackStatus {
        let mine = Self.layers.filter { $0.capability.map(hooks.can) ?? false }
        let none = ChartCoverage(needed: [], onDisk: [], cycle: "")
        let charts = mine.isEmpty ? none : library.coverage(of: area.rects, layers: mine)
        let waiting = Set((charts?.toGet ?? []).map(\.id))
        library.flightPacks = Set(((charts?.current ?? []) + (charts?.toGet ?? [])).map(\.id))
        var s = FlightPackStatus(
            charts: charts, chartDates: library.chartProvenance, plates: plates,
            plateDates: DataProvenance(source: "FAA d-TPP", cycle: Procedures.cycle, effective: Procedures.effectiveDate,
                                       expires: Procedures.expiryDate, ingestedAt: nil))
        s.key = area.key
        s.notIncluded = Self.layers.filter { !mine.contains($0) }
        s.unlocated = area.unlocated
        s.link = link
        s.platesOff = plates.missing > 0 && hooks.platesOff()
        s.isDownloading = library.isGetting(waiting) || (platesFor != nil && !s.platesOff)
        s.comesByItself = (charts == nil ? mayPack : library.comesByItself(waiting, packing: mayPack))
            && (plates.missing == 0 || (mayPack && platesCancelled != area.key))
        s.problem = problem(waiting, charts)
        return s
    }

    private func problem(_ waiting: Set<String>, _ charts: ChartCoverage?) -> String? {
        guard !waiting.isEmpty, !library.isGetting(waiting) else { return nil }
        if case .incomplete(let ids, let why) = library.bulk, !waiting.isDisjoint(with: ids) {
            return why ?? "Some charts were tried several times and did not arrive."
        }
        return library.spaceProblem(charts?.toGet ?? [])
    }

    // MARK: The notice

    private var dismissed: FlightPackNotice.Dismissed? {
        get { defaults.data(forKey: Self.dismissedKey).flatMap { try? JSONDecoder().decode(FlightPackNotice.Dismissed.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.dismissedKey) }
    }

    func dismissNotice() {
        guard let n = notice else { return }
        dismissed = .init(key: key, missing: n.missing, toGet: n.toGet, whileDownloading: n.isDownloading)
        notice = nil
    }

    /// A download just begun gets a moment to finish before anything is said.
    private func beginQuiet() {
        quietUntil = Date().addingTimeInterval(hooks.quiet)
        let wait = UInt64((hooks.quiet + 0.1) * 1_000_000_000)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: wait)
            self?.updateNotice()
        }
    }

    private func updateNotice() {
        guard !settling else { return }
        let inFlight = hooks.inFlight()
        var new = status.flatMap { FlightPackNotice.make($0, inFlight: inFlight) }
        // Packed, or another flight filed on the ground: what comes next is news, in the air as well.
        if status != nil, let d = dismissed, new == nil || (!inFlight && d.key != key) { dismissed = nil }
        if let n = new, (n.isDownloading && Date() < quietUntil)
            || !n.shows(after: dismissed, key: key, inFlight: inFlight) { new = nil }
        if new != notice { notice = new }
    }
}

/// What to call this device in a sentence.
@MainActor enum DeviceName {
    static let short = UIDevice.current.userInterfaceIdiom == .phone ? "iPhone" : "iPad"
}
