// The few app types the assistant's source files mention but this Mac tool never exercises.
import Foundation

enum NetworkActivity {
    enum Kind { case other }
    enum Level { case normal }
    static func data(for r: URLRequest, _ label: String, _ k: Kind, _ l: Level) async throws -> (Data, URLResponse) { throw URLError(.notConnectedToInternet) }
    static func download(for r: URLRequest, _ label: String, _ k: Kind, _ l: Level) async throws -> (URL, URLResponse) { throw URLError(.notConnectedToInternet) }
}
@MainActor final class DownloadPolicy {
    static let shared = DownloadPolicy()
    enum Intent { case userInitiated }
    struct Verdict { var explanation: String? }
    func verdict(_ i: Intent) async -> Verdict { Verdict(explanation: "offline") }
}
struct CockpitFact: Hashable, Sendable, Identifiable { let label: String; let value: String; var id: String { label } }
struct CockpitContext: Sendable, Equatable {
    let facts: [CockpitFact]; let takenAt: Date
    static let empty = CockpitContext(facts: [], takenAt: .distantPast)
    var promptBlock: String { facts.map { "- \($0.label): \($0.value)" }.joined(separator: "\n") }
    @MainActor static func snapshot(model: AppModel) -> CockpitContext { .empty }
}
@MainActor final class AppModel { var thermalSerious = false }
