import Foundation

/// Heuristic on-device speaker diarization for ATC radio. **Not** a neural speaker-embedding model
/// — it leans on how ATC actually works (push-to-talk, one transmitter at a time per frequency):
///
///  1. **Split** a VAD segment at push-to-talk / squelch breaks — the brief near-silence when one
///     radio unkeys before the next keys.
///  2. **Fingerprint** each piece (via the shared `SpeakerModel`): level, brightness, pitch.
///  3. **Merge** adjacent pieces that sound like the same speaker — so a mid-sentence pause isn't a
///     false split.
///  4. **Cluster** pieces across the session into stable speaker ids (nearest-centroid).
///
/// The fingerprint + centroid math lives in `SpeakerModel`, shared with the streaming speaker-aware
/// VAD path so both agree on speaker ids. This class keeps only the segment-SPLITTING heuristics.
///
/// LIMITATION (documented for honesty): this cannot separate **simultaneous** talkers (true
/// overtalk) — that needs source separation. It targets the common alternating-transmission case.
final class Diarizer {
    /// One speaker-homogeneous slice of a segment. `distance` is the nearest-centroid distance at
    /// assignment (how tight the voice match was; `.greatestFiniteMagnitude` for a newly-opened
    /// speaker) — consumed by the fusion fill-guard.
    struct Piece { var audio: [Float]; var startSample: Int; var speaker: Int; var distance: Float = .greatestFiniteMagnitude }

    // Split tunables (mono 16 kHz).
    private let frame = 320               // 20 ms analysis frame
    private let silenceRms: Float = 0.02  // below this RMS = near-silence
    private let minGapFrames = 7          // ~140 ms of silence = a candidate PTT break → split
    private let minPieceFrames = 10       // ~200 ms — below this, don't bother splitting
    private let minEmitFrames = 14        // ~280 ms — fold shorter pieces into a neighbor (no decode)
    private let maxPieces = 8             // cap decodes per VAD segment (a busy frequency safeguard)
    // Same-speaker merge distance comes from the SpeakerModel so it tracks the active backend's scale
    // (MFCC ~0.03 vs ECAPA ~0.50) — see `speaker.mergeDist`.

    /// Shared session speaker clustering (fingerprint + centroids). Injected so this post-hoc
    /// diarizer and the streaming speaker-aware VAD number the same voice identically.
    private let speaker: SpeakerModel

    init(speaker: SpeakerModel = SpeakerModel()) { self.speaker = speaker }

    /// Split + label a VAD segment's audio into speaker-homogeneous pieces (always ≥ 1).
    func diarize(_ audio: [Float]) -> [Piece] {
        guard audio.count >= frame * minPieceFrames else {
            let (id, d) = speaker.assignReporting(speaker.fingerprint(audio))
            return [Piece(audio: audio, startSample: 0, speaker: id, distance: d)]
        }

        // 1. Per-frame RMS → carve speech runs separated by silence gaps ≥ minGapFrames.
        let rms = frameRms(audio)
        let runs = speechRuns(rms)
        guard runs.count > 1 else {
            let (id, d) = speaker.assignReporting(speaker.fingerprint(audio))
            return [Piece(audio: audio, startSample: 0, speaker: id, distance: d)]
        }

        // 2. Cut the segment into spans that meet, one per run, and fingerprint the loud part of each.
        var spans = Self.spans(runs: runs, rms: rms, frame: frame, count: audio.count).map { s in
            Span(start: s.start, end: s.end, loud: Array(audio[s.loud]), fp: [])
        }
        for k in spans.indices { spans[k].fp = speaker.fingerprint(spans[k].loud) }    // bounded by the runs

        // 3. Merge adjacent spans that sound like the same speaker (a mid-sentence pause, not a turn).
        var merged: [Span] = []
        for span in spans {
            if let last = merged.last, speaker.dist(last.fp, span.fp) < speaker.mergeDist {
                merged[merged.count - 1] = joined(last, span)
            } else {
                merged.append(span)
            }
        }
        // Bound the work: a sub-threshold fragment isn't worth a full Whisper decode, and a busy
        // frequency mustn't explode into dozens of serial decodes — fold short pieces into a
        // neighbor and cap the total (each piece = one decode).
        let pieces = boundPieces(merged, minEmit: frame * minEmitFrames, maxPieces: maxPieces)

        // 4. Assign stable session speaker ids (carrying the match tightness for the fusion guard).
        // Explicit bounded loop (≤ maxPieces) per the Power-of-Ten style used in the fusion path.
        assert(pieces.count <= maxPieces)
        assert(pieces.reduce(0) { $0 + $1.end - $1.start } == audio.count, "diarizer lost audio")
        var out: [Piece] = []
        out.reserveCapacity(pieces.count)
        for p in pieces {
            let (id, d) = speaker.assignReporting(p.fp)
            out.append(Piece(audio: Array(audio[p.start..<p.end]), startSample: p.start, speaker: id, distance: d))
        }
        return out
    }

    /// RMS of each 20 ms frame.
    private func frameRms(_ audio: [Float]) -> [Float] {
        let nFrames = (audio.count + frame - 1) / frame   // round up so the tail isn't dropped
        var rms = [Float](repeating: 0, count: nFrames)
        for f in 0..<nFrames {
            let base = f * frame
            let end = min(base + frame, audio.count)
            var s: Float = 0
            for i in base..<end { let v = audio[i]; s += v * v }
            rms[f] = (s / Float(max(1, end - base))).squareRoot()
        }
        return rms
    }

    /// Frame ranges louder than `silenceRms`, separated by at least `minGapFrames` of near-silence.
    private func speechRuns(_ rms: [Float]) -> [(start: Int, end: Int)] {
        let nFrames = rms.count
        var runs: [(start: Int, end: Int)] = []   // frame ranges [start, end)
        var i = 0
        while i < nFrames {
            while i < nFrames && rms[i] < silenceRms { i += 1 }   // skip leading silence
            if i >= nFrames { break }
            let start = i
            var end = i + 1
            var silenceRun = 0
            while i < nFrames {
                if rms[i] < silenceRms {
                    silenceRun += 1
                    if silenceRun >= minGapFrames { break }       // real gap → close the run
                } else {
                    silenceRun = 0
                    end = i + 1
                }
                i += 1
            }
            runs.append((start, end))
        }
        return runs
    }

    /// One stretch of the segment. `loud` is only its speech run: the voice is judged on that, while the
    /// whole of `start..<end` is what gets transcribed.
    private struct Span { var start: Int; var end: Int; var loud: [Float]; var fp: [Float] }

    private func joined(_ a: Span, _ b: Span) -> Span {
        let loud = a.loud + b.loud
        return Span(start: a.start, end: b.end, loud: loud, fp: speaker.fingerprint(loud))
    }

    /// Spans that together cover ALL the audio, one per run.
    ///
    /// ⚠️ NOTHING BETWEEN THE RUNS IS THROWN AWAY. The squelch passes speech from 0.008 RMS and a run needs
    /// 0.02, so words spoken quietly between two louder phrases were dropped before the decode, and nothing
    /// showed that they were missing. The runs only say WHERE to cut.
    static func spans(runs: [(start: Int, end: Int)], rms: [Float], frame: Int,
                      count: Int) -> [(start: Int, end: Int, loud: Range<Int>)] {
        var out: [(start: Int, end: Int, loud: Range<Int>)] = []
        var from = 0
        for (k, r) in runs.enumerated() {                             // bounded by the runs
            let to = k + 1 < runs.count ? quietestFrame(rms, r.end..<runs[k + 1].start) * frame : count
            out.append((from, to, (r.start * frame)..<min(r.end * frame, count)))
            from = to
        }
        return out
    }

    /// The best frame in a gap to cut at: the quietest 100 ms, and the middle when it is all alike, so that
    /// a cut does not land in quiet speech.
    static func quietestFrame(_ rms: [Float], _ gap: Range<Int>) -> Int {
        let middle = (gap.lowerBound + gap.upperBound) / 2
        guard gap.count > 5 else { return middle }
        var best = middle
        var bestLevel = Float.greatestFiniteMagnitude
        for f in (gap.lowerBound + 2)..<(gap.upperBound - 2) {        // bounded by the gap
            let level = rms[(f - 2)...(f + 2)].reduce(0, +)
            if level < bestLevel || (level == bestLevel && abs(f - middle) < abs(best - middle)) {
                best = f; bestLevel = level
            }
        }
        return best
    }

    /// Fold pieces with less than `minEmit` of speech into a neighbor, then cap the total at `maxPieces` by
    /// repeatedly merging the shortest piece into an adjacent one. Keeps audio time-ordered.
    private func boundPieces(_ input: [Span], minEmit: Int, maxPieces: Int) -> [Span] {
        var pieces = input
        func merge(_ keep: Int, _ drop: Int) {   // keep < drop, adjacent
            pieces[keep] = joined(pieces[keep], pieces[drop])
            pieces.remove(at: drop)
        }
        var i = 0
        while pieces.count > 1, i < pieces.count {
            if pieces[i].loud.count < minEmit {
                let j = i > 0 ? i - 1 : i + 1
                merge(Swift.min(i, j), Swift.max(i, j))
                i = Swift.max(0, Swift.min(i, pieces.count - 1))
            } else { i += 1 }
        }
        while pieces.count > maxPieces {
            var shortest = 0
            for (k, p) in pieces.enumerated() where p.loud.count < pieces[shortest].loud.count { shortest = k }
            let j = shortest > 0 ? shortest - 1 : shortest + 1
            merge(Swift.min(shortest, j), Swift.max(shortest, j))
        }
        return pieces
    }
}
