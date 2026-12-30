import Foundation

/// Owns the one `ReferenceIndex` for the FAR/AIM on this device, and keeps it in step with
/// `FARAIMLibrary` without the library having to know it exists.
///
/// IN STEP BY STAMP, NOT BY NOTIFICATION. The stamp is a string of every content version the index
/// was built from (each part's amendment and fetch dates, the AIM text edition and its download
/// time, and the version of the code that read and split them). Asking for the index compares stamps
/// and rebuilds on a mismatch, so a download, an update, a delete, or an index file left by an older
/// build can never serve stale passages.
@MainActor
final class ReferenceIndexStore: ObservableObject {
    static let shared = ReferenceIndexStore()

    @Published private(set) var building = false
    private var cached: ReferenceIndex?
    private let library: FARAIMLibrary

    init(library: FARAIMLibrary? = nil) { self.library = library ?? .shared }

    var fileURL: URL { library.dir.appendingPathComponent("reference.sqlite") }

    /// What the index must have been built from to be current. Empty when there is nothing to index.
    var currentStamp: String {
        var parts = library.downloadedParts.map { "\($0.part.id)@\($0.amendedOn)/\($0.asOf)/p\($0.parser ?? 1)" }
        if let t = library.aimText { parts.append("aim@\(t.edition)/\(Int(t.downloaded.timeIntervalSince1970))/p\(t.parser ?? 1)") }
        return parts.isEmpty ? "" : "v\(ReferenceChunker.version);" + parts.joined(separator: ";")
    }

    /// The current index, building it first (off the main thread, about a quarter of a second for
    /// the recommended set plus the AIM) when the content has changed. nil when nothing is downloaded.
    func index() async -> ReferenceIndex? {
        await library.aimTextReady()
        let stamp = currentStamp
        guard !stamp.isEmpty else { cached = nil; return nil }
        if let c = cached, c.stamp == stamp { return c }
        if let onDisk = ReferenceIndex.open(fileURL), onDisk.stamp == stamp { cached = onDisk; return onDisk }
        building = true
        defer { building = false }
        let docs = library.downloadedParts, aim = library.aimText, url = fileURL
        let built = await Task.detached(priority: .userInitiated) { () -> ReferenceIndex? in
            try? ReferenceIndex.build(ReferenceChunker.chunks(far: docs, aim: aim), stamp: stamp, at: url)
        }.value
        cached = built
        return built
    }
}
