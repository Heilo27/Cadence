import Foundation
import os
#if canImport(FoundationModels)
import FoundationModels
#endif

/// One model conversation. The seam between the baker and FoundationModels so tests
/// can inject generation errors without a device model.
///
/// Contract: `respond` returns the model's text, throws `ProsodyModelError.declined`
/// when the model will deterministically never answer THIS input (guardrail,
/// refusal, unsupported language, context overflow on a fresh session), and throws
/// anything else for a transient failure (assets unavailable, rate limit,
/// cancellation) that a later attempt may well get past.
@MainActor
protocol ProsodyModelSession {
    func respond(to prompt: String) async throws -> String
}

/// Thrown by a `ProsodyModelSession` for a deterministic refusal of one input.
enum ProsodyModelError: Error, Equatable {
    case declined(String)
}

/// The single, shared enrich→verify→store path for one sentence.
///
/// Both the reader's `ProsodyEnricher` (just-ahead warming) and the background
/// `ProsodyPassCoordinator` (whole-library pre-pass) bake through this, so there
/// is exactly ONE place the on-device model is called, the `ProsodyGuard` safety
/// check is applied, and results are written to the per-book `ProsodyStore`.
///
/// Every model call uses a FRESH `LanguageModelSession` (see `makeSession`), so
/// the session transcript can never accumulate across sentences.
@MainActor
final class ProsodyBaker {

    /// The ONE app-wide baker. There must be a single serialization gate across the
    /// whole app: the on-device model handles one `respond` at a time, and two
    /// sessions calling it concurrently traps (SIGTRAP inside FoundationModels,
    /// crashing mid-read). Both the reader's just-ahead warming and the background
    /// pre-pass bake through this instance.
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

    CONTEXT: the input may also show the PREVIOUS and NEXT sentence, and says whether \
    the target is narration, dialogue (a character speaking) or mixed. They are for \
    understanding only, so you can pick the word a speaker or narrator would really \
    stress. The sentence to mark is ONLY the text between [TARGET START] and \
    [TARGET END]: mark only inside it, and return only that sentence. Never include, \
    repeat or reword the context sentences or the [TARGET] labels.

    Return only the <speak> markup, nothing else.
    """

    /// Longest context line (previous / next sentence) put in the prompt, in characters.
    /// Context is a hint, not payload: a long run-on neighbour must not crowd out the
    /// ~4096-token window shared with the target.
    static let maxContextCharacters = 240

    /// The ONE prompt builder: the live path, the background pass and the PauseLab harness
    /// all send exactly this. The target sits between `[TARGET START]`/`[TARGET END]`; the
    /// context lines are book text, so they are sanitized (one line, delimiter look-alikes
    /// neutralized, control characters dropped) and truncated.
    static func prompt(target: String, context: ProsodyContext) -> String {
        var lines: [String] = []
        if let previous = contextLine(context.previous, keepEnd: true) {
            lines.append("PREVIOUS SENTENCE (context only, never output): \(previous)")
        }
        lines.append("The target is: \(context.kind.rawValue)")
        lines.append("[TARGET START]")
        lines.append(neutralizeLabels(target.trimmingCharacters(in: .whitespacesAndNewlines)))
        lines.append("[TARGET END]")
        if let next = contextLine(context.next, keepEnd: false) {
            lines.append("NEXT SENTENCE (context only, never output): \(next)")
        }
        return lines.joined(separator: "\n")
    }

    /// A context sentence as one clean line, or nil when nothing is left. Truncation keeps the
    /// part nearest the target: the END of the previous sentence, the START of the next.
    private static func contextLine(_ text: String?, keepEnd: Bool) -> String? {
        guard let text else { return nil }
        let cleaned = neutralizeLabels(text)
            .unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !cleaned.isEmpty else { return nil }
        guard cleaned.count > maxContextCharacters else { return cleaned }
        return keepEnd ? "…" + cleaned.suffix(maxContextCharacters) : cleaned.prefix(maxContextCharacters) + "…"
    }

    /// Book text must not be able to forge the target delimiters. Only the brackets change,
    /// so no word of the sentence does (the guard compares words).
    private static func neutralizeLabels(_ text: String) -> String {
        text.replacingOccurrences(of: "[TARGET", with: "(TARGET").replacingOccurrences(of: "TARGET START]", with: "TARGET START)")
            .replacingOccurrences(of: "TARGET END]", with: "TARGET END)")
    }

    /// Longest target sentence we will hand the model, in characters. The on-device
    /// context window is ~4096 tokens shared by instructions, prompt and output; a
    /// target past this cannot fit (a run-on with no sentence punctuation). That is a
    /// property of the sentence, so it is treated as a deterministic decline: speak
    /// plain and cache that verdict, without spending a model call.
    static let maxTargetCharacters = 1200

    /// Makes a model session, or nil when the on-device model is unavailable. Called
    /// ONCE PER MODEL CALL: sessions are never reused. Why a fresh session per call
    /// rather than recycling every N:
    ///   - Each prompt is self-contained (instructions + target + neighbouring context),
    ///     so conversation history has no value, and stale history would bleed one
    ///     sentence's emphasis choices into the next.
    ///   - The old single long-lived session appended every request and response to its
    ///     transcript, overflowed the ~4096-token window after a few dozen sentences,
    ///     and from then on every `respond` threw (`exceededContextWindowSize`).
    ///     A fresh session makes overflow structurally impossible instead of merely rare.
    ///   - Per-session setup is small next to the generation itself, and the pass is
    ///     throttled anyway.
    /// Tests inject their own factory; the default builds the real `LanguageModelSession`.
    private let makeSession: @MainActor () -> (any ProsodyModelSession)?

    init(makeSession: @escaping @MainActor () -> (any ProsodyModelSession)? = ProsodyBaker.systemSession) {
        self.makeSession = makeSession
    }

    /// Serializes model calls. `LanguageModelSession.respond` TRAPS (SIGTRAP inside
    /// FoundationModels — not a catchable throw) if the model is already generating.
    /// Two callers share this baker — the reader's just-ahead warming and the
    /// background pre-pass — and each `await`s across the MainActor, so without a
    /// gate their `respond` calls interleave and crash the app mid-read. We chain
    /// every generate onto the previous one so at most one is ever in flight. (A fresh
    /// session per call does not remove this: the model itself is the shared resource.)
    private var inFlight: Task<Generation, Never>?
    private var chainToken = 0

    /// Whether the on-device model is usable: the ONE home for this answer. It is read from SwiftUI
    /// bodies and on every model session, so it is a cached value, never a live probe: touching
    /// `SystemLanguageModel.availability` repeatedly woke the OS GenerativeModels telemetry daemon
    /// (it loops on a lockfile it cannot open on devices where Apple Intelligence is not
    /// provisioned, e.g. the simulator), and on a phone a per-body probe was the hot path of two
    /// background CPU-limit kills (TASK-013). The probe runs once, lazily, and again only through
    /// `refreshModelAvailability()` (the app calls it when it returns to the foreground, the
    /// moment a model download or an Apple Intelligence switch could have changed the answer).
    static var isModelAvailable: Bool { availabilityCache.withLock { $0 } }

    /// Probes the model again and returns the fresh answer.
    @discardableResult
    static func refreshModelAvailability() -> Bool {
        let fresh = probeModelAvailability()
        availabilityCache.withLock { $0 = fresh }
        return fresh
    }

    private static let availabilityCache = OSAllocatedUnfairLock(initialState: probeModelAvailability())

    /// How many live probes have run this process (tests assert reads never add to it).
    static var availabilityProbeCount: Int { probeCounter.withLock { $0 } }
    private static let probeCounter = OSAllocatedUnfairLock(initialState: 0)

    private static func probeModelAvailability() -> Bool {
        probeCounter.withLock { $0 += 1 }
        #if canImport(FoundationModels)
        if #available(iOS 26, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// The production factory: a new `LanguageModelSession`, or nil when the model is unavailable.
    static func systemSession() -> (any ProsodyModelSession)? {
        #if canImport(FoundationModels)
        if #available(iOS 26, *), isModelAvailable { return SystemModelSession() }
        #endif
        return nil
    }

    /// What one model attempt produced.
    enum Generation: Equatable {
        /// Raw model text (not yet guard-checked).
        case output(String)
        /// The model deterministically will not answer this input. Cacheable as "speaks plain".
        case declined
        /// A transient or environmental failure (model unavailable, assets, rate limit,
        /// cancellation, unknown). NEVER cacheable: the sentence is retried on a later pass.
        case failed
    }

    /// Result of a bake: the SSML to speak, and whether it was truly enriched.
    struct Baked: Equatable {
        let ssml: String
        let enriched: Bool
        /// True when generation FAILED (as opposed to the guard rejecting the output, or the
        /// model declining). The SSML is plain text for this time only: it was not stored and
        /// callers must not pin it, so the sentence is attempted again on a later pass.
        let failed: Bool

        init(ssml: String, enriched: Bool, failed: Bool = false) {
            self.ssml = ssml
            self.enriched = enriched
            self.failed = failed
        }
    }

    /// Enrich ONE sentence: return cached SSML if the store already has it, else
    /// call the model, verify with `ProsodyGuard`, persist, and return it. On any
    /// failure returns the plain sentence wrapped in `<speak>`. Never throws,
    /// never cancels an in-flight model call from the caller's side.
    ///
    /// What gets cached as "speaks plain" (permanent until `promptVersion` changes):
    /// a `ProsodyGuard` rejection, a deterministic model decline, an over-long target.
    /// What does NOT: a generation failure of any other kind (see `Generation.failed`).
    /// Caching those poisoned whole books: once the old shared session overflowed, every
    /// remaining sentence "failed" and was stored plain forever.
    func bake(_ sentence: String, store: ProsodyStore?, context: ProsodyContext = .standalone) async -> Baked {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Baked(ssml: Self.wrap(sentence), enriched: false) }

        if let store, let cached = await store.ssml(for: sentence) {
            return Baked(ssml: cached, enriched: true)
        }

        let plain = Self.wrap(sentence)
        guard trimmed.count <= Self.maxTargetCharacters else {
            await store?.store(ssml: plain, for: sentence)
            return Baked(ssml: plain, enriched: false)
        }

        switch await generateOutcome(sentence, context: context) {
        case .output(let raw):
            guard let ssml = Self.finalize(raw: raw, original: sentence) else {
                // ProsodyGuard rejected the output: a real, cacheable answer, "this
                // sentence speaks plain". Without recording it the store never learns
                // the attempt happened and every launch re-runs the model on it.
                await store?.store(ssml: plain, for: sentence)
                return Baked(ssml: plain, enriched: false)
            }
            await store?.store(ssml: ssml, for: sentence)
            return Baked(ssml: ssml, enriched: true)
        case .declined:
            await store?.store(ssml: plain, for: sentence)
            return Baked(ssml: plain, enriched: false)
        case .failed:
            return Baked(ssml: plain, enriched: false, failed: true)
        }
    }

    /// Raw (unvalidated) model output for one sentence, or nil when the model is
    /// unavailable, declined or failed. Internal so the PauseLab harness can record it
    /// and replay `finalize` offline.
    func generate(_ sentence: String, context: ProsodyContext = .standalone) async -> String? {
        if case .output(let raw) = await generateOutcome(sentence, context: context) { return raw }
        return nil
    }

    /// Model attempts in progress, by sentence. The reader's look-ahead and the background
    /// pass can both miss the cache for the same sentence; the second caller awaits the first
    /// one's attempt instead of spending a second model call on it. An entry lives only while
    /// its attempt runs, so a failed sentence is retried by the next caller, not remembered.
    /// Keyed by sentence text alone, like the store: the same sentence in a different context
    /// reuses the first result.
    private var attempts: [String: (token: Int, task: Task<Generation, Never>)] = [:]

    /// One serialized model attempt on a fresh session, classified.
    func generateOutcome(_ sentence: String, context: ProsodyContext = .standalone) async -> Generation {
        let key = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        if let running = attempts[key] { return await running.task.value }

        // Chain onto any in-flight generation so the model is never re-entered
        // (which would SIGTRAP). Each call waits for the prior one to finish, then
        // runs; the chain advances one at a time.
        chainToken += 1
        let myToken = chainToken
        let previous = inFlight
        let task = Task { @MainActor [weak self] () -> Generation in
            _ = await previous?.value      // wait for the prior generation to end
            guard let self else { return .failed }
            defer { if self.attempts[key]?.token == myToken { self.attempts[key] = nil } }
            guard let session = self.makeSession() else { return .failed }
            do {
                let raw = try await session.respond(to: Self.prompt(target: sentence, context: context))
                return .output(Self.unfence(Self.dropEchoedLabels(raw)))
            } catch let ProsodyModelError.declined(reason) {
                Log.prosody.notice("model declined sentence: \(reason, privacy: .public)")
                return .declined
            } catch {
                Log.prosody.error("bake failed (will retry later): \(error.localizedDescription, privacy: .public)")
                return .failed
            }
        }
        inFlight = task
        attempts[key] = (myToken, task)
        let result = await task.value
        // Clear the gate only if we're still the tail of the chain.
        if myToken == chainToken { inFlight = nil }
        return result
    }

    /// A model that echoes the `[TARGET START]`/`[TARGET END]` labels would fail the guard on
    /// two extra "words". Dropping the literal labels is a normalization, not a loosening: the
    /// guard still compares every remaining word with the target.
    private static func dropEchoedLabels(_ raw: String) -> String {
        raw.replacingOccurrences(of: "[TARGET START]", with: "").replacingOccurrences(of: "[TARGET END]", with: "")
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

    nonisolated static func xmlEscape(_ s: String) -> String {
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

#if canImport(FoundationModels)
/// The real session: a new `LanguageModelSession` per instance (one per call, see
/// `ProsodyBaker.makeSession`), with Foundation Models errors mapped onto the baker's
/// declined / transient split.
@available(iOS 26, *)
@MainActor
private final class SystemModelSession: ProsodyModelSession {
    private let session = LanguageModelSession(instructions: { ProsodyBaker.instructions })

    func respond(to prompt: String) async throws -> String {
        do {
            return try await session.respond(to: prompt).content
        } catch {
            throw Self.classify(error)
        }
    }

    /// Deterministic refusals of this input -> declined. Everything else (assets not
    /// ready, rate limiting, concurrent requests, decoding hiccups, cancellation) is
    /// transient and is rethrown untouched. A context-size overflow is a decline because
    /// the session is fresh: the prompt itself cannot fit. iOS 27 replaced
    /// `GenerationError` with `LanguageModelError`; either may surface, so both are mapped.
    static func classify(_ error: Error) -> Error {
        if let e = error as? LanguageModelSession.GenerationError {
            switch e {
            case .exceededContextWindowSize, .guardrailViolation, .refusal,
                 .unsupportedLanguageOrLocale, .unsupportedGuide:
                return ProsodyModelError.declined(e.localizedDescription)
            default:
                return error
            }
        }
        if #available(iOS 27, *), let e = error as? LanguageModelError {
            switch e {
            case .contextSizeExceeded, .guardrailViolation, .refusal,
                 .unsupportedLanguageOrLocale, .unsupportedGenerationGuide:
                return ProsodyModelError.declined(e.localizedDescription)
            default:
                return error
            }
        }
        return error
    }
}
#endif
