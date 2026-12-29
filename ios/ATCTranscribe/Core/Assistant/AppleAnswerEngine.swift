import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Whether Apple's on-device model can answer right now, and if not, why — in words a pilot can act on.
enum AppleModelStatus {
    static func current() -> (available: Bool, reason: String?) {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return (true, nil)
            case .unavailable(.appleIntelligenceNotEnabled):
                return (false, "Apple Intelligence is turned off (Settings › Apple Intelligence & Siri), so answers are passages only.")
            case .unavailable(.modelNotReady):
                return (false, "Apple's on-device model is still downloading, so answers are passages only for now.")
            case .unavailable(.deviceNotEligible):
                return (false, "This device doesn't support Apple's on-device model, so answers are passages only.")
            case .unavailable:
                return (false, "Apple's on-device model isn't available, so answers are passages only.")
            }
        }
        #endif
        return (false, "Written answers need iOS 26 with Apple Intelligence, so answers are passages only.")
    }
}

#if canImport(FoundationModels)

@available(iOS 26.0, macOS 26.0, *)
@Generable
struct ModelPickedAnswer {
    @Guide(description: "True only if the numbered sentences directly answer the question.")
    let answerable: Bool
    @Guide(description: "The numbers of the one to three sentences that answer the question, e.g. [4, 5].")
    let sentences: [Int]
    @Guide(description: "One short plain sentence answering the question, using only what those sentences say. Empty if not answerable.")
    let summary: String
}

/// Sessions created and prewarmed when the pilot opens Ask, handed to the next question. A session
/// carries its transcript, so each is used once.
@available(iOS 26.0, macOS 26.0, *)
final class WarmSessions: @unchecked Sendable {
    static let shared = WarmSessions()
    private let lock = NSLock()
    private var ready: [String: LanguageModelSession] = [:]

    func warm(_ instructions: String) {
        lock.lock(); defer { lock.unlock() }
        guard ready[instructions] == nil else { return }
        let s = LanguageModelSession(instructions: instructions)
        s.prewarm()
        ready[instructions] = s
    }

    func take(_ instructions: String) -> LanguageModelSession {
        lock.lock(); defer { lock.unlock() }
        if let s = ready.removeValue(forKey: instructions) { return s }
        return LanguageModelSession(instructions: instructions)
    }
}

/// Apple's on-device model, used in one short, tool-free call: pick numbered sentences. The app, not the
/// model, decides what gets searched.
@available(iOS 26.0, macOS 26.0, *)
struct AppleAnswerEngine: AnswerEngine {
    let displayName = "Apple on-device model"

    func warmUp() {
        WarmSessions.shared.warm(AssistantPrompt.answerInstructions)
    }

    func answer(_ r: AnswerRequest, partial: @escaping @Sendable (EngineAnswer) -> Void) async throws -> EngineAnswer {
        do {
            return try await run(r, partial: partial)
        } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
            throw AssistantError.tooLong
        } catch LanguageModelSession.GenerationError.guardrailViolation {
            throw AssistantError.declined
        } catch LanguageModelSession.GenerationError.refusal {
            // Measured: Apple's model refuses some legitimate pilot questions ("blood alcohol limit for
            // pilots", "who do I call after a crash"). The passages still answer them.
            throw AssistantError.declined
        } catch let e as AssistantError {
            throw e
        } catch {
            throw AssistantError.failed("The on-device model could not answer (\(error.localizedDescription)).")
        }
    }

    private func run(_ r: AnswerRequest, partial: @escaping @Sendable (EngineAnswer) -> Void) async throws -> EngineAnswer {
        // One session per question: no chat history to carry a previous answer's assumptions forward.
        let session = WarmSessions.shared.take(AssistantPrompt.answerInstructions)
        // Streamed: `sentences` is generated before `summary`, so the quotes can go on screen while
        // the summary is still being written.
        let stream = session.streamResponse(to: AssistantPrompt.prompt(r), generating: ModelPickedAnswer.self,
                                            options: GenerationOptions(temperature: 0, maximumResponseTokens: 200))
        var last: ModelPickedAnswer.PartiallyGenerated?
        for try await snap in stream {
            let c = snap.content
            last = c
            // The last number may still be half-written ("1" of "12") until the summary starts.
            if let picks = c.sentences.map({ c.summary == nil ? Array($0.dropLast()) : $0 }), !picks.isEmpty {
                partial(EngineAnswer(answerable: c.answerable ?? true, summary: "", sentences: picks))
            }
        }
        guard let a = last else { throw AssistantError.failed("The on-device model returned nothing.") }
        return EngineAnswer(answerable: a.answerable ?? false, summary: a.summary ?? "", sentences: a.sentences ?? [])
    }
}

func makeAppleAnswerEngine() -> AnswerEngine? {
    if #available(iOS 26.0, macOS 26.0, *) { return AppleAnswerEngine() }
    return nil
}

#else

func makeAppleAnswerEngine() -> AnswerEngine? { nil }

#endif
