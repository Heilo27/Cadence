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

    /// The ONE app-wide baker. There must be a single `LanguageModelSession` and a
    /// single serialization gate across the whole app: the on-device model handles
    /// one `respond` at a time, and two sessions calling it concurrently traps
    /// (SIGTRAP inside FoundationModels, crashing mid-read). Both the reader's
    /// just-ahead warming and the background pre-pass bake through this instance.
    static let shared = ProsodyBaker()

    /// The instruction prompt. Kept here as the canonical copy; `ProsodyStore.promptVersion`
    /// must be bumped whenever this changes so stale cached SSML is discarded.
    static let instructions = """
    You add light emphasis markup to one sentence so a text-to-speech voice reads \
    it naturally. Be CONSERVATIVE — a good sentence often needs no markup at all. \
    Over-marking sounds worse than plain reading.

    ABSOLUTE RULES — follow exactly:
    • Output the SAME words as the input, in the SAME order. Do NOT add, remove, \
    reword, translate, summarize, or correct ANY word.
    • Wrap the whole thing in a single <speak>…</speak> element.
    • Inside, the ONLY tag you may insert is \
    <emphasis level="moderate">word</emphasis> — at most ONE per sentence, only for \
    a genuinely pivotal word.
    • Do NOT insert <break> tags. Pauses at commas, periods and between sentences \
    are handled automatically, and a break you add would replace a better one.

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

    /// Serializes model calls. `LanguageModelSession.respond` TRAPS (SIGTRAP inside
    /// FoundationModels — not a catchable throw) if invoked while the same session
    /// is already generating. Two callers share this baker — the reader's
    /// just-ahead warming and the background pre-pass — and each `await`s across
    /// the MainActor, so without a gate their `respond` calls interleave and crash
    /// the app mid-read. We chain every generate onto the previous one so at most
    /// one is ever in flight.
    private var inFlight: Task<String?, Never>?
    private var chainToken = 0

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
              let ssml = Self.finalize(raw: raw, original: sentence) else {
            // The model failed or the guard rejected the output. Cache the plain
            // sentence anyway: without this the store never learns the attempt
            // happened, so every launch re-runs the model on every rejected
            // sentence forever. A rejection is a real, cacheable answer —
            // "this sentence speaks plain". Prompt changes bump promptVersion,
            // which discards the whole cache, so this can't pin a bad verdict.
            let plain = Self.wrap(sentence)
            await store?.store(ssml: plain, for: sentence)
            return Baked(ssml: plain, enriched: false)
        }
        await store?.store(ssml: ssml, for: sentence)
        return Baked(ssml: ssml, enriched: true)
    }

    /// Raw (unvalidated) model output for one sentence, or nil when the model is
    /// unavailable or failed. Internal so the PauseLab harness can record it and
    /// replay `finalize` offline.
    func generate(_ sentence: String) async -> String? {
        #if canImport(FoundationModels)
        guard #available(iOS 26, *), Self.isModelAvailable else { return nil }
        // Chain onto any in-flight generation so `respond` is never re-entrant on
        // the shared session (which would SIGTRAP). Each call waits for the prior
        // one to finish, then runs; the chain advances one at a time.
        chainToken += 1
        let myToken = chainToken
        let previous = inFlight
        let task = Task { @MainActor [weak self] () -> String? in
            _ = await previous?.value      // wait for the prior generation to end
            guard let self else { return nil }
            do {
                let response = try await self.session.respond(to: sentence)
                return Self.unfence(response.content)
            } catch {
                Log.prosody.error("bake failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        inFlight = task
        let result = await task.value
        // Clear the gate only if we're still the tail of the chain.
        if myToken == chainToken { inFlight = nil }
        return result
        #else
        return nil
        #endif
    }

    /// Raw model output -> the SSML we will speak, or nil when it must be rejected
    /// (the caller then speaks the sentence plain). The ONE validate+normalize step
    /// shared by the live path, the background pre-pass and the PauseLab harness.
    static func finalize(raw: String, original: String) -> String? {
        guard ProsodyGuard.isValidAnnotation(original: original, enriched: raw) else { return nil }
        // Pauses are deterministic (PauseShaper): model-authored breaks are dropped.
        return PauseShaper.shape(ensureSpeakWrapped(raw))
    }

    // MARK: SSML helpers (shared)

    /// Plain sentence -> `<speak>` SSML with Cadence's canonical pauses (PauseShaper).
    static func wrap(_ text: String) -> String {
        PauseShaper.shape("<speak>\(xmlEscape(text))</speak>")
    }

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
