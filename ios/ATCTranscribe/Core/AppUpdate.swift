import Foundation

/// A newer Obelisk that this device can install now.
struct AppUpdateOffer: Equatable, Sendable {
    enum Source: Equatable, Sendable { case appStore, testFlight }
    var source: Source
    /// "1.0.2", or "build 122" for a tester.
    var name: String
    /// What the maker says about it, when they said anything: "Fixes approach minimums".
    var note: String?

    var url: URL {
        switch source {
        // Never an address from the network. A wrong answer may name a version, not send the pilot somewhere.
        case .appStore:   return URL(string: "https://apps.apple.com/app/id6784833874")!
        case .testFlight: return URL(string: "itms-beta://")!
        }
    }
}

/// Whether the app is out of date. Pure: two answers from the network and what is installed go in.
///
/// Two sources, because neither knows everything. Apple's lookup says which version anybody can install from the
/// App Store, and needs no upkeep. It has never heard of TestFlight, so for a tester the build number comes from
/// our own site, which has to be updated with each release. An App Store pilot is never told about a version
/// from our site alone: they would be sent to a store that does not have it.
enum AppUpdateRule {

    /// https://itunes.apple.com/lookup
    struct Store: Codable, Equatable, Sendable {
        var version: String
        var minimumOsVersion: String?
    }
    /// https://obeliskaerospace.com/api/version
    struct Site: Codable, Equatable, Sendable {
        var version: String
        var build: Int
        var minIOS: String?
        var channel: String?
        var releaseNotes: String?
    }
    struct Installed: Equatable, Sendable {
        var version: String
        var build: Int
        var isTestFlight: Bool
        var os: String
    }

    static func offer(installed i: Installed, store: Store?, site: Site?) -> AppUpdateOffer? {
        let note = site?.releaseNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
        func said(_ version: String) -> String? {
            guard let note, !note.isEmpty, site?.version == version else { return nil }
            return String(note.prefix(160))
        }
        // 1 is what a build made in Xcode calls itself.
        if i.isTestFlight, i.build > 1, let site, site.channel == "TestFlight", site.build > i.build,
           !isNewer(i.version, than: site.version), runs(site.minIOS, on: i.os) {
            return AppUpdateOffer(source: .testFlight, name: "build \(site.build)", note: said(site.version))
        }
        if let store, isNewer(store.version, than: i.version), runs(store.minimumOsVersion, on: i.os) {
            return AppUpdateOffer(source: .appStore, name: store.version, note: said(store.version))
        }
        return nil
    }

    /// "1.0.10" is newer than "1.0.9", and "1.0" is the same as "1.0.0". Anything that is not numbers is not newer.
    static func isNewer(_ a: String, than b: String) -> Bool {
        guard let x = parts(a), let y = parts(b) else { return false }
        for k in 0..<max(x.count, y.count) {                    // at most 6
            let l = k < x.count ? x[k] : 0, r = k < y.count ? y[k] : 0
            if l != r { return l > r }
        }
        return false
    }

    private static func runs(_ minimum: String?, on os: String) -> Bool { minimum.map { !isNewer($0, than: os) } ?? true }

    private static func parts(_ s: String) -> [Int]? {
        let p = s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...6).contains(p.count), p.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
        return p.compactMap { $0 }
    }

    /// nil: no answer. `.some(nil)`: Apple says the app is not in the store, and that is an answer.
    static func store(from data: Data) -> Store?? {
        struct Reply: Decodable { var results: [Store] }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        return .some(reply.results.first)
    }
    static func site(from data: Data) -> Site? { try? JSONDecoder().decode(Site.self, from: data) }
}

/// Asks once a day, quietly, when the app comes on screen. The answer is kept, so the mark is there without a
/// signal too, and it is judged against the running version each time, so installing the update takes it away.
///
/// ⚠️ IT ONLY EVER SHOWS A SMALL MARK. No popup and nothing over the map: an update is for the ground.
@MainActor
final class AppUpdateChecker: ObservableObject {
    static let shared = AppUpdateChecker()

    @Published private(set) var offer: AppUpdateOffer?

    private struct Saved: Codable {
        var store: AppUpdateRule.Store?
        var site: AppUpdateRule.Site?
        var storeAt: Date?
        var siteAt: Date?
    }
    nonisolated static let everyS: TimeInterval = 24 * 3600
    /// Whoever did not answer is asked again after this.
    nonisolated static let retryS: TimeInterval = 3600
    nonisolated static let maxBytes = 512 * 1024
    private static let key = "atc.appUpdate"
    private static let storeURL = URL(string: "https://itunes.apple.com/lookup?bundleId=com.flycommsight.atctranscribe")!
    private static let siteURL = URL(string: "https://obeliskaerospace.com/api/version")!

    private let installed: AppUpdateRule.Installed
    private let defaults: UserDefaults
    private let fetch: (URL) async -> Data?
    private var saved: Saved
    private var triedAt: Date?
    private var isAsking = false

    init(installed: AppUpdateRule.Installed = AppUpdateChecker.running, defaults: UserDefaults = .standard,
         fetch: @escaping (URL) async -> Data? = AppUpdateChecker.get) {
        self.installed = installed
        self.defaults = defaults
        self.fetch = fetch
        saved = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        judge()
    }

    /// In a task of its own, so that leaving the app for a moment does not cut the question short.
    func check() { Task { await checkIfDue() } }

    func checkIfDue(now: Date = Date()) async {
        // A clock that was set back must not stop the checks for good.
        func due(_ since: Date?, _ s: TimeInterval) -> Bool { since.map { abs(now.timeIntervalSince($0)) >= s } ?? true }
        guard !isAsking, due(triedAt, Self.retryS) else { return }
        let askStore = due(saved.storeAt, Self.everyS), askSite = due(saved.siteAt, Self.everyS)
        guard askStore || askSite else { return }
        isAsking = true
        defer { isAsking = false }
        triedAt = now
        // One of them not answering says nothing: what it said last still holds, and it is asked again sooner.
        if askStore, let store = await fetch(Self.storeURL).flatMap({ AppUpdateRule.store(from: $0) }) {
            saved.store = store
            saved.storeAt = now
        }
        if askSite, let site = await fetch(Self.siteURL).flatMap(AppUpdateRule.site(from:)) {
            saved.site = site
            saved.siteAt = now
        }
        if let d = try? JSONEncoder().encode(saved) { defaults.set(d, forKey: Self.key) }
        judge()
    }

    private func judge() {
        var next = AppUpdateRule.offer(installed: installed, store: saved.store, site: saved.site)
        #if DEBUG
        // `--force-app-update` puts the mark on screen, to look at it.
        if CommandLine.arguments.contains("--force-app-update") {
            next = AppUpdateOffer(source: .appStore, name: "9.9", note: "Fixes a problem with approach minimums.")
        }
        #endif
        if offer != next { offer = next }
    }

    nonisolated static var running: AppUpdateRule.Installed {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return .init(version: WhatsNew.currentVersion(), build: WhatsNew.currentBuild(),
                     isTestFlight: Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt",
                     os: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
    }

    /// Nothing about the pilot or the device goes with the request.
    nonisolated static func get(_ url: URL) async -> Data? {
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        guard let (data, response) = try? await NetworkActivity.data(for: req, "App version", .other, .background, whenPaused: .giveUp),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= maxBytes else { return nil }
        return data
    }
}
