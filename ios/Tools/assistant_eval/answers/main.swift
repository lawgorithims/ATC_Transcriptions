// Runs the app's own retrieval, prompts, Apple on-device model and checks over a question set.
//   answers <corpus dir> <questions.json> <passages for the model | 0 = retrieval only>
import Foundation
setvbuf(stdout, nil, _IOLBF, 0)

struct Question: Decodable { let q: String; let expect: [String] }
let args = CommandLine.arguments
let corpus = URL(fileURLWithPath: args[1]), dec = JSONDecoder()
let docs = try FileManager.default.contentsOfDirectory(atPath: corpus.path).sorted().filter { $0.hasPrefix("cfr-") }
    .map { try dec.decode(CFRDocument.self, from: Data(contentsOf: corpus.appendingPathComponent($0))) }
let aim = try dec.decode(AIMTextIndex.self, from: Data(contentsOf: corpus.appendingPathComponent("aim_html/index.json")))
let index = try ReferenceIndex.build(ReferenceChunker.chunks(far: docs, aim: aim), stamp: "eval",
                                     at: FileManager.default.temporaryDirectory.appendingPathComponent("eval-\(getpid()).sqlite"))
let questions = try dec.decode([Question].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
let passages = Int(args[3])!

func matches(_ cite: String, _ expect: String) -> Bool {
    let key = expect.hasPrefix("AIM ") ? expect : "CFR " + expect
    guard let r = cite.range(of: key) else { return false }
    if key.hasSuffix("-") || key.hasSuffix(".") { return true }
    return cite[r.upperBound...].first.map { !$0.isNumber } ?? true
}
func pct(_ a: [Double], _ p: Double) -> Double { let s = a.sorted(); return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * p))] }
func s1(_ d: Double) -> String { String(format: "%.1f", d) }
final class First: @unchecked Sendable { var at: Date? }

if passages == 0 {
    var ok = [1: 0, 3: 0, 5: 0]
    for g in questions {
        let cites = index.search(g.q, limit: 6).map(\.chunk.citation)
        let rank = cites.firstIndex { c in g.expect.contains { matches(c, $0) } }
        for k in ok.keys where (rank ?? 99) < k { ok[k]! += 1 }
        if args.count > 4 { for h in index.search(g.q, limit: 2) { print("  \(g.q) → [\(h.chunk.citation)] \(ReferenceHighlight.best(in: h.chunk, for: ReferenceQuery(g.q)) ?? "-")") } }
        if (rank ?? 99) >= 3 { print(rank.map { "rank \($0 + 1)" } ?? "MISS  ", g.q, "want", g.expect, "got", cites.prefix(4)) }
    }
    print("N \(questions.count) recall@1 \(ok[1]!) @3 \(ok[3]!) @5 \(ok[5]!)")
    exit(0)
}

let engine = makeAppleAnswerEngine()!
var firsts: [Double] = [], dones: [Double] = [], shown = 0, right = 0, found = 0
for g in questions {
    engine.warmUp()
    try await Task.sleep(nanoseconds: 2_000_000_000)    // the pilot typing
    let t0 = Date()
    let hits = index.search(g.q, limit: 6)
    let req = AnswerRequest(question: g.q, passages: hits.prefix(passages).map(\.chunk), context: .empty)
    let had = req.passages.contains { p in g.expect.contains { matches(p.citation, $0) } }
    if had { found += 1 }
    let first = First()
    var line: String
    do {
        let raw = try await PilotAssistant.withTimeout(PilotAssistant.answerTimeout) {
            try await engine.answer(req) { p in
                if first.at == nil, case .answered = PilotAssistant.judge(p, request: req, final: false) { first.at = Date() }
            }
        }
        switch PilotAssistant.judge(raw, request: req) {
        case .answered(let summary, let quotes, _):
            let ok = quotes.contains { q in g.expect.contains { matches(q.source.citation, $0) } }
            shown += 1; if ok { right += 1 }
            line = "\(ok ? "OK   " : "WRONG") \(quotes.map(\.source.citation)) “\(quotes[0].text.prefix(110))” | \(summary ?? "-")"
        case .notCovered: line = "NOTCOVERED"
        case .passagesOnly(let why): line = "PASSAGES \(why)"
        }
    } catch { line = "ERROR \(error)" }
    let total = Date().timeIntervalSince(t0); dones.append(total)
    let f = first.at.map { $0.timeIntervalSince(t0) }; if let f { firsts.append(f) }
    print("\(s1(total))s first \(f.map(s1) ?? "-") \(had ? "had" : "NO ") | \(g.q)\n      \(line)")
}
print("passages \(passages) N \(questions.count) had-rule \(found) shown \(shown) right \(right)"
      + " | first quote median \(s1(pct(firsts, 0.5))) p90 \(s1(pct(firsts, 0.9))) | done median \(s1(pct(dones, 0.5))) p90 \(s1(pct(dones, 0.9)))")
