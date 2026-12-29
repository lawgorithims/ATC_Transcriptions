import Foundation

/// One learned engine-sound baseline per aircraft, as a small JSON file (64 bins × 2 features,
/// about 10 KB) under Application Support. Kept out of the aircraft profile's UserDefaults blob on
/// purpose: it changes every few minutes in flight, and the profile list should not be rewritten
/// that often.
///
/// A baseline is tied to the aircraft AND to its powerplant description: if the pilot edits the
/// cylinders, blades or gear ratio, the orders it measured are different orders, so the stored
/// baseline is discarded rather than mis-scored. Corrupt or wrong-shape files load as empty
/// (`PowerplantBaseline.init(from:)` already guards the shape).
struct PowerplantBaselineStore {
    private struct Record: Codable {
        var spec: PowerplantSpec
        var baseline: PowerplantBaseline
    }

    let directory: URL

    init(directory: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directory = directory ?? base.appendingPathComponent("EngineBaselines", isDirectory: true)
        assert(self.directory.hasDirectoryPath)
    }

    private func url(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    /// The stored baseline for this aircraft, or an empty one when none exists or the spec changed.
    func load(aircraft id: UUID, spec: PowerplantSpec) -> PowerplantBaseline {
        guard let data = try? Data(contentsOf: url(id)),
              let r = try? JSONDecoder().decode(Record.self, from: data) else { return PowerplantBaseline() }
        guard r.spec == spec else { return PowerplantBaseline() }
        return r.baseline
    }

    /// Save atomically. Returns false when it could not be written (the caller keeps the in-memory
    /// baseline and tries again at the next save point).
    @discardableResult
    func save(_ b: PowerplantBaseline, aircraft id: UUID, spec: PowerplantSpec) -> Bool {
        guard spec.isValid else { return false }
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil,
              let data = try? JSONEncoder().encode(Record(spec: spec, baseline: b)) else { return false }
        return (try? data.write(to: url(id), options: [.atomic])) != nil
    }

    /// Forget an aircraft's baseline (the pilot asked to relearn, e.g. after engine work).
    func remove(aircraft id: UUID) {
        guard FileManager.default.fileExists(atPath: url(id).path) else { return }
        _ = try? FileManager.default.removeItem(at: url(id))
    }
}
