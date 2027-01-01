import Foundation

/// Where the text boxes go: every label beside its anchor, none over another, none under the chrome.
///
/// The layout runs in the draw tick, from the same matrix as the frame it labels, so a label is never a
/// frame behind its symbol. Three rules keep that from costing a SwiftUI update per frame:
/// positions are whole points, so a label only "changes" when it has moved a point; a label keeps the side
/// of its anchor it had last frame while that side is free, so two labels that pass each other do not swap
/// sides back and forth; and nothing is allocated, so the layout can run at the frame rate.
///
/// ⚠️ The box arithmetic here is the screen's. The label canvas draws each box at
/// `ceil(count x labelCharWidthPt) + labelBoxPadPt` by `labelLineHeightPt` from the `xPt`, `yPt` this file
/// writes. If either side changes a term alone, boxes that this layout calls clear will overlap on screen.
enum Flight3DLabelLayout {
    struct Candidate: Equatable, Sendable {
        var id: String
        var text: String
        var kind: Flight3DLabelKind
        var anchorXPt: Double
        var anchorYPt: Double
    }

    /// One pass per kind, most important first. `rangeRing` is the last kind; a kind added after it must
    /// move this bound, or its labels are never placed (asserted in `place`).
    private static let kindPassCount = Flight3DLabelKind.rangeRing.rawValue + 1
    /// A remembered slot first, then each slot in order.
    private static let attemptCount = Flight3DLimits.labelSlotCount + 1

    /// A rectangle in view points, y down. Edges that touch do not overlap.
    private struct Box {
        var minX: Double
        var minY: Double
        var maxX: Double
        var maxY: Double

        func overlaps(_ o: Box) -> Bool { minX < o.maxX && o.minX < maxX && minY < o.maxY && o.minY < maxY }
        func holds(_ o: Box) -> Bool { o.minX >= minX && o.maxX <= maxX && o.minY >= minY && o.maxY <= maxY }
        func holds(x: Double, y: Double) -> Bool { x >= minX && x <= maxX && y >= minY && y <= maxY }
    }

    /// Greedy placement in kind order then input order. A label keeps the slot it had in `previous` when that
    /// slot is still free; positions are rounded to whole points; at most maxLabels survive; non-critical kinds
    /// are dropped when screenSpeedPtPerS > labelHideAboveSpeedPtPerS. Writes into `out` (capacity kept).
    ///
    /// A candidate is dropped, never moved somewhere misleading, when its text is empty, when its anchor is
    /// off the view or under an inset (the symbol it names is not visible), or when none of its four slots
    /// lies wholly in the visible band clear of every box already placed. A view with no visible band (not
    /// laid out yet, or all chrome) gets no labels.
    static func place(_ candidates: [Candidate], previous: [Flight3DLabel], viewport: Flight3DViewport,
                      screenSpeedPtPerS: Double, into out: inout [Flight3DLabel]) {
        out.removeAll(keepingCapacity: true)
        assert(candidates.allSatisfy { $0.kind.rawValue >= 0 && $0.kind.rawValue < kindPassCount },
               "a label kind outside the passes would never be placed")
        let band = Box(minX: 0, minY: max(viewport.topInsetPt, 0), maxX: viewport.widthPt,
                       maxY: viewport.heightPt - max(viewport.bottomInsetPt, 0))
        guard band.maxX > band.minX, band.maxY > band.minY, !candidates.isEmpty else { return }
        let hideNonCritical = screenSpeedPtPerS > Flight3DLimits.labelHideAboveSpeedPtPerS

        // The boxes already placed, kept on the stack beside `out`: widths come from counting characters,
        // which is too slow to redo for every pair.
        // ⚠️ 28 boxes of four Doubles are 896 bytes. The standard library only promises the stack up to 1,024;
        // a much larger maxLabels may turn this into a heap allocation in every frame.
        withUnsafeTemporaryAllocation(of: Box.self, capacity: Flight3DLimits.maxLabels) { placed in
            for pass in 0 ..< kindPassCount {
                for candidate in candidates where candidate.kind.rawValue == pass {
                    if hideNonCritical && !candidate.kind.isCritical { continue }
                    guard let spot = spot(for: candidate, previous: previous, band: band, placed: placed,
                                          placedCount: out.count) else { continue }
                    placed.initializeElement(at: out.count, to: spot.box)
                    out.append(Flight3DLabel(id: candidate.id, text: candidate.text, kind: candidate.kind,
                                             xPt: spot.xPt, yPt: spot.yPt, slot: spot.slot))
                    if out.count >= Flight3DLimits.maxLabels { return }
                }
            }
        }
        assert(out.count <= Flight3DLimits.maxLabels, "the cap on labels holds")
    }

    /// The first free slot for one candidate, its remembered slot first; nil when it has to be dropped.
    private static func spot(for candidate: Candidate, previous: [Flight3DLabel], band: Box,
                             placed: UnsafeMutableBufferPointer<Box>, placedCount: Int)
        -> (slot: Int, xPt: Int, yPt: Int, box: Box)? {
        assert(placedCount >= 0 && placedCount < placed.count, "there is room for one more placed box")
        assert(band.maxX > band.minX && band.maxY > band.minY, "the caller has found a visible band")
        guard placedCount >= 0, placedCount < placed.count, !candidate.text.isEmpty,
              band.holds(x: candidate.anchorXPt, y: candidate.anchorYPt) else { return nil }
        let widthPt = (Double(candidate.text.count) * Flight3DLimits.labelCharWidthPt).rounded(.up)
            + Flight3DLimits.labelBoxPadPt
        let kept = keptSlot(of: candidate.id, in: previous)
        for attempt in 0 ..< attemptCount {
            let slot: Int
            if attempt == 0 {
                guard let kept else { continue }
                slot = kept
            } else {
                slot = attempt - 1
                if slot == kept { continue }
            }
            let box = slotBox(slot, anchorXPt: candidate.anchorXPt, anchorYPt: candidate.anchorYPt, widthPt: widthPt)
            guard band.holds(box), let xPt = Int(exactly: box.minX), let yPt = Int(exactly: box.minY) else { continue }
            var free = true
            for i in 0 ..< placedCount where placed[i].overlaps(box) {
                free = false
                break
            }
            if free { return (slot, xPt, yPt, box) }
        }
        return nil
    }

    /// The slot the label with this id had in the previous frame, when it had one.
    private static func keptSlot(of id: String, in previous: [Flight3DLabel]) -> Int? {
        for label in previous where label.id == id {
            return label.slot >= 0 && label.slot < Flight3DLimits.labelSlotCount ? label.slot : nil
        }
        return nil
    }

    /// The box of one slot, its top-left already rounded to whole points: what is tested for overlap is what
    /// is drawn. 0 right, 1 left, 2 above, 3 below.
    private static func slotBox(_ slot: Int, anchorXPt: Double, anchorYPt: Double, widthPt: Double) -> Box {
        let gap = Flight3DLimits.labelGapPt, height = Flight3DLimits.labelLineHeightPt
        assert(slot >= 0 && slot < Flight3DLimits.labelSlotCount, "there are four slots")
        assert(widthPt > 0, "a box has a width")
        let x: Double, y: Double
        switch slot {
        case 0: (x, y) = (anchorXPt + gap, anchorYPt - height / 2)
        case 1: (x, y) = (anchorXPt - gap - widthPt, anchorYPt - height / 2)
        case 2: (x, y) = (anchorXPt - widthPt / 2, anchorYPt - gap - height)
        default: (x, y) = (anchorXPt - widthPt / 2, anchorYPt + gap)
        }
        let left = x.rounded(), top = y.rounded()
        return Box(minX: left, minY: top, maxX: left + widthPt, maxY: top + height)
    }
}
