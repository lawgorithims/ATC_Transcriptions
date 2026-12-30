import Foundation

/// The names chart packs are saved under.
///
/// `<id>-<cycle>.mbtiles`, and `<id>-<cycle>.r<start of its sha256>.mbtiles` for one the server's list gives a hash
/// for. A pack can be corrected within its cycle, so the cycle alone does not say which file this is. The corrected
/// one needs a name of its own because the old one may be on the map: a file replaced under an open reader stops
/// answering it, and the map and its tile caches tell packs apart by name.
enum ChartPackFile {
    static let tagLength = 12

    /// The part of a hash that goes in the name. nil for anything that is not a SHA-256.
    static func tag(_ sha256: String?) -> String? {
        guard let s = sha256?.lowercased(), s.count == 64, s.allSatisfy(isHex) else { return nil }
        return String(s.prefix(tagLength))
    }

    static func name(_ id: String, cycle: String, tag: String? = nil) -> String {
        "\(id)-\(cycle)\(tag.map { ".r\($0)" } ?? "").mbtiles"
    }

    /// A name without its hash, which is all that the pack's id and cycle are read from, and the hash.
    static func split(_ name: String) -> (plain: String, tag: String?) {
        let ext = ".mbtiles"
        guard name.hasSuffix(ext) else { return (name, nil) }
        let stem = name.dropLast(ext.count), end = stem.suffix(tagLength + 2)
        guard end.count == tagLength + 2, end.hasPrefix(".r"), end.dropFirst(2).allSatisfy(isHex) else { return (name, nil) }
        return (stem.dropLast(tagLength + 2) + ext, String(end.dropFirst(2)))
    }

    private static func isHex(_ c: Character) -> Bool { ("0"..."9").contains(c) || ("a"..."f").contains(c) }

    /// What a pack saved without a hash in its name is: its hash, or `builtHere` for one this device compiled from
    /// the FAA's files, which never matches the server's and is not a mistake. nil if it cannot be read.
    static let builtHere = "built here"
    static func identify(_ file: URL) -> String? {
        if MBTilesReader(path: file.path)?.metadata["built_by"] == "device" { return builtHere }
        return NavDataLibrary.sha256(of: file)
    }
}
