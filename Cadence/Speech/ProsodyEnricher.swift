import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The prosody-enrichment engine — the "make the read sound human" feature.
///
/// Concept (validated by research): raw ebook prose read by any TTS engine is
/// flat because the engine doesn't know where emphasis, pauses, and beats fall.
/// Apple's on-device Foundation Models (~3B, iOS 26+) annotate the text with
/// prosody hints *before* it reaches the voice, giving a more natural pace and
/// inflection — all on-device, no network, no per-book cost.
///
/// Safety: the on-device model is known to hallucinate, so we NEVER trust its
/// output blindly. `ProsodyGuard` verifies the model only inserted allowed SSML
/// markup and preserved every word; anything else is discarded and the original
/// text is spoken. That check is what makes this safe to ship on by default.
enum ProsodyMode {
    case passthrough        // speak text exactly as written
    case foundationModel    // enrich via on-device Foundation Models, verified
}

struct EnrichedText: Equatable {
    let text: String
    let wasEnriched: Bool
}

@MainActor
final class ProsodyEnricher {
    /// Default to on-device enrichment; the enricher self-checks availability and
    /// falls back to passthrough when the model isn't usable on this device.
    var mode: ProsodyMode = .foundationModel

    /// In-memory cache for this session (fast path for re-reads within a run).
    private var cache: [String: EnrichedText] = [:]

    /// On-disk cache for the current book, so a completed prosody pass survives
    /// relaunch and is never recomputed. Set when a book is opened.
    var store: ProsodyStore?

    /// User pronunciation corrections, applied to the final SSML so mispronounced
    /// names/words read right. Set when a book is opened.
    var lexicon: PronunciationLexicon?

    /// Reused session so the model keeps warm across sentences.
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

    /// Enrich a SINGLE sentence into `<speak>`-wrapped SSML, ready for
    /// `AVSpeechUtterance(ssmlRepresentation:)`. This is the streaming path: one
    /// short model call, verified by `ProsodyGuard`, cached in memory and on disk.
    /// On any failure or when disabled, returns the plain sentence wrapped in
    /// `<speak>` so the caller can uniformly build an SSML utterance.
    func enrichSentence(_ sentence: String) async -> EnrichedText {
        let base = await enrichSentenceRaw(sentence)
        return applyLexiconIfNeeded(to: base, sentence: sentence)
    }

    /// Non-blocking enrichment for streaming playback.
    ///
    /// Returns the enriched SSML ONLY if it's already in the in-memory cache
    /// (instant). Otherwise it returns the plain sentence immediately AND kicks
    /// off enrichment in the background (fire-and-forget, never cancelled) so the
    /// result is cached for next time. This is what keeps playback from starving:
    /// we never block the audio queue on the on-device model, and we never cancel
    /// an in-flight model call (cancellation was corrupting it — CancellationError
    /// / unsafeForcedSync — and causing play/pause stutter).
    func enrichSentenceNonBlocking(_ sentence: String) -> EnrichedText {
        if mode == .foundationModel, let cached = cache[sentence] {
            return applyLexiconIfNeeded(to: cached, sentence: sentence)
        }
        // Not ready → warm it in the background for next time, speak plain now.
        if mode == .foundationModel, isModelAvailable, cache[sentence] == nil {
            Task { [weak self] in _ = await self?.enrichSentenceRaw(sentence) }
        }
        let plain = EnrichedText(text: Self.wrap(sentence), wasEnriched: false)
        return applyLexiconIfNeeded(to: plain, sentence: sentence)
    }

    private func applyLexiconIfNeeded(to base: EnrichedText, sentence: String) -> EnrichedText {
        // Apply pronunciation corrections LAST — they're user state independent of
        // the book, so they're never baked into the disk cache, and they operate
        // on text outside existing SSML tags.
        guard let lexicon, lexicon.hasMatches(in: sentence) else { return base }
        let subbed = Self.applyLexicon(lexicon, to: base.text)
        return EnrichedText(text: subbed, wasEnriched: base.wasEnriched)
    }

    /// Enrich (or passthrough), cached, WITHOUT lexicon substitution.
    private func enrichSentenceRaw(_ sentence: String) async -> EnrichedText {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return EnrichedText(text: Self.wrap(sentence), wasEnriched: false) }

        if let cached = cache[sentence] { return cached }

        // Disk cache: a prior pass already enriched this exact sentence.
        if let ssml = await store?.ssml(for: sentence) {
            let result = EnrichedText(text: ssml, wasEnriched: true)
            cache[sentence] = result
            return result
        }

        guard mode == .foundationModel else {
            return EnrichedText(text: Self.wrap(sentence), wasEnriched: false)
        }

        let raw = await generateSentence(sentence)
        // Verify against the ORIGINAL sentence; keep markup only if it's a valid
        // annotation, else speak the plain sentence.
        if let raw, ProsodyGuard.isValidAnnotation(original: sentence, enriched: raw) {
            let ssml = Self.ensureSpeakWrapped(raw)
            let result = EnrichedText(text: ssml, wasEnriched: true)
            cache[sentence] = result
            await store?.store(ssml: ssml, for: sentence)
            return result
        }
        let plain = EnrichedText(text: Self.wrap(sentence), wasEnriched: false)
        cache[sentence] = plain
        return plain
    }

    /// Apply pronunciation `<sub>` substitutions to SSML, only on text OUTSIDE
    /// existing tags (so we don't corrupt `<break/>`/`<emphasis>` markup).
    static func applyLexicon(_ lexicon: PronunciationLexicon, to ssml: String) -> String {
        var out = ""
        var insideTag = false
        var textRun = ""
        for ch in ssml {
            if ch == "<" {
                if !textRun.isEmpty { out += lexicon.applySSML(to: textRun); textRun = "" }
                insideTag = true
                out.append(ch)
            } else if ch == ">" {
                insideTag = false
                out.append(ch)
            } else if insideTag {
                out.append(ch)
            } else {
                textRun.append(ch)
            }
        }
        if !textRun.isEmpty { out += lexicon.applySSML(to: textRun) }
        return out
    }

    private func generateSentence(_ sentence: String) async -> String? {
        #if canImport(FoundationModels)
        guard #available(iOS 26, *), isModelAvailable else { return nil }
        do {
            let response = try await session.respond(to: sentence)
            return Self.unfence(response.content)
        } catch {
            Log.prosody.error("sentence enrich failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        #else
        return nil
        #endif
    }

    /// Wrap plain text as minimal SSML so every utterance is built the same way.
    static func wrap(_ text: String) -> String {
        "<speak>\(xmlEscape(text))</speak>"
    }

    /// Ensure model output is `<speak>`-wrapped (it's instructed to wrap, but be safe).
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

    private static let instructions = """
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

    /// Enrich a chapter's text. ALWAYS returns something safe to speak: either
    /// verified markup, or the untouched original.
    ///
    /// `onProgress` reports 0…1 across the paragraph groups so the UI can show a
    /// determinate bar during the (potentially long) first pass. A cache hit or
    /// passthrough reports `1.0` immediately, so the UI won't flash a bar.
    func enrich(_ text: String, onProgress: ((Double) -> Void)? = nil) async -> EnrichedText {
        if let cached = cache[text] {
            onProgress?(1.0)
            return cached
        }

        let result: EnrichedText
        switch mode {
        case .passthrough:
            onProgress?(1.0)
            result = EnrichedText(text: text, wasEnriched: false)
        case .foundationModel:
            let raw = await generate(for: text, onProgress: onProgress)
            let safe = ProsodyGuard.safeText(original: text, enriched: raw)
            result = EnrichedText(text: safe.text, wasEnriched: safe.enriched)
        }
        cache[text] = result
        return result
    }

    /// Cached availability. We probe the Foundation Models framework at most
    /// ONCE per process: touching `SystemLanguageModel.availability` repeatedly
    /// on a device where Apple Intelligence isn't provisioned (e.g. the
    /// simulator) wakes the OS GenerativeModels telemetry daemon, which then
    /// loops on a lockfile it can't open. Probe once, remember the answer.
    private static let cachedAvailability: Bool = {
        #if canImport(FoundationModels)
        if #available(iOS 26, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }()

    var isModelAvailable: Bool { Self.cachedAvailability }

    /// The single integration point with the Foundation Models framework.
    /// Enrichment runs sentence-group at a time to stay inside the model's
    /// comfortable context window and to keep any single hallucination local
    /// (a rejected group falls back to its original text, not the whole chapter).
    private func generate(for text: String, onProgress: ((Double) -> Void)? = nil) async -> String? {
        #if canImport(FoundationModels)
        guard #available(iOS 26, *), isModelAvailable else { return nil }

        let groups = Self.segment(text)
        guard !groups.isEmpty else { onProgress?(1.0); return text }
        var out = ""
        let session = LanguageModelSession(instructions: { Self.instructions })
        for (i, group) in groups.enumerated() {
            do {
                let response = try await session.respond(to: group)
                let candidate = Self.unfence(response.content)
                // Per-group verification: keep the markup only if it's a valid
                // annotation of THIS group; otherwise emit the group verbatim.
                if ProsodyGuard.isValidAnnotation(original: group, enriched: candidate) {
                    out += candidate
                } else {
                    out += group
                }
            } catch {
                out += group   // model refused/failed → original text for this group
            }
            out += " "
            onProgress?(Double(i + 1) / Double(groups.count))
        }
        return out
        #else
        onProgress?(1.0)
        return nil
        #endif
    }

    /// Break a chapter into paragraph-sized groups for enrichment.
    static func segment(_ text: String) -> [String] {
        text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Sonnet/Foundation models sometimes wrap output in ``` fences despite
    /// instructions; strip them so verification sees clean markup.
    static func unfence(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("```") {
            if let firstNewline = t.firstIndex(of: "\n") { t = String(t[t.index(after: firstNewline)...]) }
            if let fence = t.range(of: "```", options: .backwards) { t = String(t[..<fence.lowerBound]) }
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
