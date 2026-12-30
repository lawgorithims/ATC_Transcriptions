import Foundation
import MapKit

/// Which chart packs an area needs, and which of them are on this device. An older cycle's pack is not a current one:
/// the map can draw it, labeled as old, but it does not count as packed.
struct ChartCoverage: Equatable {
    let current: [ChartCatalog.Entry]
    let older: [ChartCatalog.Entry]
    let missing: [ChartCatalog.Entry]

    /// `onDisk` is the names of the files in the charts folder. A pack for a cycle not yet in force is not counted.
    init(needed: [ChartCatalog.Entry], onDisk: [String], cycle: String, asOf now: Date = Date()) {
        let inForce = Set(onDisk.filter { !ChartLibrary.isFuturePack($0, asOf: now) })
        let usable = Set(inForce.compactMap(ChartLibrary.packID))
        func isCurrent(_ e: ChartCatalog.Entry) -> Bool { onDisk.contains("\(e.id)-\(cycle).mbtiles") }
        current = needed.filter(isCurrent)
        older = needed.filter { !isCurrent($0) && usable.contains($0.id) }
        missing = needed.filter { !isCurrent($0) && !usable.contains($0.id) }
    }

    /// The packs that touch any of `rects`, or all of them when nil. Each once.
    static func needed(_ list: [ChartCatalog.Entry], over rects: [MKMapRect]?) -> [ChartCatalog.Entry] {
        var seen: Set<String> = []
        return list.filter { e in
            let touches = rects.map { all in all.contains { e.mapRect.intersects($0) } } ?? true
            return touches && seen.insert(e.id).inserted
        }
    }

    var needed: Int { current.count + older.count + missing.count }
    /// Still to download for this cycle.
    var toGet: [ChartCatalog.Entry] { older + missing }
    var bytesToGet: Int { toGet.reduce(0) { $0 + $1.bytes } }
    /// Nothing left to get. True also when nothing is needed, so check `needed` before saying "packed".
    var isComplete: Bool { toGet.isEmpty }
}
