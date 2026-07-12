import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The single, shared enrich→verify→store path for one sentence.
///
/// Both the reader's `ProsodyEnricher` (just-ahead warming) and the background
/// `ProsodyPassCoordinator` (whole-library pre-pass) bake through this, so there
/// is exactly ONE place the on-device model is called, the `ProsodyGuard` safety
/// check is applied, and results are written to the per-book `ProsodyStore`.
///
/// A baker keeps a warm `LanguageModelSession` so repeated calls don't re-init.
@MainActor
final class ProsodyBaker {

    /// The instruction prompt. Kept here as the canonical copy; `ProsodyStore.promptVersion`
    /// must be bumped whenever this changes so stale cached SSML is discarded.
    static let instructions = """
    You add light speech prosody markup to one sentence so a text-to-speech voice \
    reads it naturally. Be CONSERVATIVE — a good sentence often needs no markup at \
    all. Over-marking sounds worse than plain reading.

    ABSOLUTE RULES — follow exactly:
    • Output the SAME words as the input, in the SAME order. Do NOT add, remove, \
    reword, translate, summarize, or correct ANY word.
    • Wrap the whole thing in a single <speak>…</speak> element.
    • Inside, you may ONLY insert these tags between existing words:
      – <break time="250ms"/> — ONLY at a period, semicolon, colon, or a comma \
    that joins two full independent clauses. NEVER at every comma.
      – <emphasis level="moderate">word</emphasis> — at most ONE per sentence, \
    only for a genuinely pivotal word.

    NEVER break the natural flow of a phrase:
    • A dialogue attribution reads as ONE breath with its speech — do NOT put a \
    break before or after "said X", "she asked", "he replied", etc. \
    Example: <speak>"And I wonder how that happened," said mom.</speak> — NO break \
    before "said".
    • Do not break between a subject and its verb, or before a short trailing \
    phrase. When in doubt, insert nothing.

    Do not use <prosody> or any other tag. Do not wrap output in code fences. If \
    unsure, return just <speak>the sentence</speak> with no marks.

    Return only the <speak> markup, nothing else.
    """

    #if canImport(FoundationModels)
    private var _session: Any?
    @available(iOS 26, *)
    private var session: LanguageModelSession {
        if let s = _session as? LanguageModelSession { return s }
        let s = LanguageModelSession(instructions: { Self.instructions })
        _session = s
        return s
    }
    #endif

    /// Whether the on-device model is usable. Probed once.
    static var isModelAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// Result of a bake: the SSML to speak, and whether it was truly enriched.
    struct Baked {
        let ssml: String
        let enriched: Bool
    }

    /// Enrich ONE sentence: return cached SSML if the store already has it, else
    /// call the model, verify with `ProsodyGuard`, persist, and return it. On any
    /// failure returns the plain sentence wrapped in `<speak>`. Never throws,
    /// never cancels an in-flight model call from the caller's side.
    func bake(_ sentence: String, store: ProsodyStore?) async -> Baked {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Baked(ssml: Self.wrap(sentence), enriched: false) }

        if let store, let cached = await store.ssml(for: sentence) {
            return Baked(ssml: cached, enriched: true)
        }

        guard let raw = await generate(sentence),
              ProsodyGuard.isValidAnnotation(original: sentence, enriched: raw) else {
            return Baked(ssml: Self.wrap(sentence), enriched: false)
        }
        let ssml = Self.ensureSpeakWrapped(raw)
        await store?.store(ssml: ssml, for: sentence)
        return Baked(ssml: ssml, enriched: true)
    }

    private func generate(_ sentence: String) async -> String? {
        #if canImport(FoundationModels)
        guard #available(iOS 26, *), Self.isModelAvailable else { return nil }
        do {
            let response = try await session.respond(to: sentence)
            return Self.unfence(response.content)
        } catch {
            Log.prosody.error("bake failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        #else
        return nil
        #endif
    }

    // MARK: SSML helpers (shared)

    static func wrap(_ text: String) -> String { "<speak>\(xmlEscape(text))</speak>" }

    static func ensureSpeakWrapped(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("<speak") { return t }
        return "<speak>\(t)</speak>"
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func unfence(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            if let firstNewline = t.firstIndex(of: "\n") { t = String(t[t.index(after: firstNewline)...]) }
            if let fence = t.range(of: "```", options: .backwards) { t = String(t[..<fence.lowerBound]) }
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
