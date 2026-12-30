import Foundation

/// The two forms an American airport's identifier takes across Obelisk's bundled data, and the rule
/// for trying both.
///
/// ⚠️ THE APP'S OWN DATA IS NOT IN ONE NAMESPACE. `nav_coords.json` and the UI layer key an airport by
/// its ICAO identifier ("K00R"); `cifp.sqlite` and `procedures.json` key the same field by its bare FAA
/// code ("00R"). Measured on the shipped cycle, 707 charted airports exist ONLY as K+code in the first
/// and ONLY as the bare code in the second, and a lookup with either alone returns nothing — silently,
/// which is the dangerous part: an empty result is indistinguishable from an honest "this airport
/// publishes no procedures". Between them those 707 hold 3,760 IAP rows (1,251 distinct approaches),
/// 1,804 coded runway thresholds and 1,271 approach plates, none of it reachable.
///
/// Tapping Elizabethton (K0A9) filled in the Info tab normally, then reported "No runway data — no
/// coded runways for K0A9 in this cycle" while both thresholds sat in `cifp.runway`, showed no charts,
/// and offered no Activate button for any of its published approaches.
enum AirportKey {

    /// `(asGiven, alternate)` — the identifier as supplied, and the other form to try if it misses.
    /// The two are equal when there is no alternate, which is the caller's signal not to query twice.
    ///
    /// ⚠️ ONLY A K CODE IS "PREFIX + FAA CODE". Dropping a two-letter prefix turned PANC into "NC", and
    /// the field is ANC: 309 of the 417 airports whose ICAO code does not start with K came out wrong,
    /// so their alternate minimums read as "not listed". Those pairs are now read from the airport
    /// table, in both directions, and a code the table does not know has no alternate.
    static func forms(_ ident: String) -> (asGiven: String, alternate: String) {
        let s = ident.trimmingCharacters(in: .whitespaces).uppercased()
        if s.count == 4, s.hasPrefix("K") { return (s, String(s.dropFirst())) }
        return (s, AirportData.pairedIdent(s) ?? s)
    }

    /// Run `lookup` on the identifier as given, and only if that finds nothing, on the alternate form.
    ///
    /// FALLBACK, never preference: the ICAO form is tried first and a hit ends it, so this can only ever
    /// find rows that were previously unreachable. It cannot silently redirect an airport that already
    /// resolves — which is the property that makes widening the lookup safe.
    static func resolving<T>(_ ident: String, _ lookup: (String) -> [T]) -> [T] {
        let (given, alternate) = forms(ident)
        let first = lookup(given)
        guard first.isEmpty, alternate != given else { return first }
        return lookup(alternate)
    }
}
