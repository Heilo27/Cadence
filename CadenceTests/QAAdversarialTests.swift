import Testing
import Foundation
@testable import Cadence

// Worf's adversarial pass over worktree A (cb9c455, d2497fa, f695066, c73529c).
// Every test names the code change that would turn it red (the mutation it kills).
// Expected values are literals; nothing here recomputes with production expressions.

private let lq = "\u{201C}"   // left curly double quote
private let rq = "\u{201D}"   // right curly double quote

private func texts(_ text: String, _ scan: QuoteScanner.Scan) -> [String] {
    scan.segments.map { String(text[$0.range]) }
}

private func sentence(_ text: String, first: Int = 0,
                      pause: PauseShaper.Boundary = .sentence) -> Sentence {
    Sentence(text: text, firstTokenIndex: first, tokenCount: Tokenizer.tokenize(text).count,
             pauseAfter: pause)
}

// MARK: - QuoteScanner (f695066)

@MainActor
struct QAQuoteScannerTests {

    /// OC-QS-01. given a straight-quote string with "nested" quotes; when scanned; then the
    /// straight quote TOGGLES (it cannot nest) and the exact segmentation is the literal below.
    /// Red if: straight quotes stop toggling (e.g. a second `"` while open is ignored).
    @Test func straightQuotesToggleAndCannotNest() {
        let t = "He said \"she said \"no\" to me\" ok"
        let s = QuoteScanner.scan(t)
        #expect(texts(t, s) == ["He said ", "\"she said \"", "no", "\" to me\"", " ok"])
        #expect(s.segments.map(\.isDialogue) == [false, true, false, true, false])
        #expect(!s.endsInQuote)
    }

    /// OC-QS-02. given curly quotes with an inner opener; when scanned; then the inner opener is
    /// ignored and the first closer ends the dialogue; the stray later closer changes nothing.
    /// Red if: a second opener starts a new segment or counts depth.
    @Test func curlyNestedOpenerIgnoredAndStrayCloserIgnored() {
        let t = "\(lq)Outer \(lq)inner\(rq) still outer\(rq) done"
        let s = QuoteScanner.scan(t)
        #expect(texts(t, s) == ["\(lq)Outer \(lq)inner\(rq)", " still outer\(rq) done"])
        #expect(s.segments.map(\.isDialogue) == [true, false])
        #expect(!s.endsInQuote)
    }

    /// OC-QS-03. given an unbalanced opener; then the tail is dialogue and endsInQuote is true.
    /// Red if: endsInQuote is not reported (cross-sentence carry breaks).
    @Test func unbalancedOpenerEndsInQuote() {
        let t = "He said \(lq)run"
        let s = QuoteScanner.scan(t)
        #expect(texts(t, s) == ["He said ", "\(lq)run"])
        #expect(s.segments.map(\.isDialogue) == [false, true])
        #expect(s.endsInQuote)
    }

    /// OC-QS-04. given a closer with nothing open; then it is narration and no dialogue exists.
    /// Red if: a stray closer opens/flips dialogue state.
    @Test func strayCloserIsNarration() {
        let t = "Wait\(rq) she said."
        let s = QuoteScanner.scan(t)
        #expect(texts(t, s) == [t])
        #expect(!s.hasDialogueWords)
        #expect(s.hasNarrationWords)
        #expect(!s.endsInQuote)
    }

    /// OC-QS-05. given apostrophes and single quotes of every common shape; then none is dialogue.
    /// Red if: `'` or U+2019 is ever treated as a quotation mark.
    @Test(arguments: [
        "Don't go.",
        "Don\u{2019}t go.",
        "It was the '90s, and rock 'n' roll.",
        "It was the \u{2019}90s.",
        "The dogs\u{2019} bowls were empty.",
        "She said 'hello' to him.",
        "She said \u{2018}hello\u{2019} to him.",
        "'Tis the season.",
    ])
    func apostrophesAndSingleQuotesAreNarration(_ t: String) {
        let s = QuoteScanner.scan(t)
        #expect(!s.hasDialogueWords)
        #expect(s.hasNarrationWords)
        #expect(s.segments.count == 1)
        #expect(!s.endsInQuote)
    }

    /// OC-QS-06. empty input: no segments, state passes through untouched (0 case).
    /// Red if: empty text flips or loses the carried quote state.
    @Test func emptyTextKeepsCarriedState() {
        #expect(QuoteScanner.scan("").segments.isEmpty)
        #expect(QuoteScanner.scan("").endsInQuote == false)
        #expect(QuoteScanner.scan("", startingInQuote: true).endsInQuote == true)
        #expect(QuoteScanner.scan(sentences: []).isEmpty)
    }

    /// OC-QS-07. quote marks only: a dialogue segment with no words (1 case); digits ARE words.
    /// Red if: hasWords counts punctuation, or ignores digits.
    @Test func wordlessQuotesAndDigitsAsWords() {
        for t in ["\(lq)\(rq)", "\"\""] {
            let s = QuoteScanner.scan(t)
            #expect(s.segments.count == 1)
            #expect(s.segments[0].isDialogue)
            #expect(!s.segments[0].hasWords)
            #expect(!s.hasDialogueWords)
        }
        let n = QuoteScanner.scan("\(lq)1984\(rq)")
        #expect(n.hasDialogueWords)
    }

    /// OC-QS-08. segments are contiguous and lossless over awkward inputs (no text lost/duplicated).
    /// Red if: any boundary index is off by one (the quote mark dropped or doubled).
    @Test(arguments: [
        "plain narration",
        "\(lq)all dialogue\(rq)",
        "A \(lq)b\(rq) c \(lq)d\(rq) e",
        "emoji \u{1F600} \(lq)caf\u{00E9} na\u{00EF}ve\(rq) \u{1F44D}!",
        "\(lq)unclosed",
        "a\"b\"c\"d",
        "\(lq)\(lq)\(rq)\(rq)",
        "",
    ])
    func segmentsAreLosslessAndContiguous(_ t: String) {
        let s = QuoteScanner.scan(t)
        #expect(texts(t, s).joined() == t)
        var cursor = t.startIndex
        for seg in s.segments {
            #expect(seg.range.lowerBound == cursor)
            cursor = seg.range.upperBound
        }
        #expect(cursor == t.endIndex)
    }

    /// OC-QS-09. given an unclosed quote ending sentence 1, when the boundary is X, then sentence 2
    /// is dialogue only for .none/.sentence; .paragraph/.scene reset the carry.
    /// Red if: resetsAfter drops paragraph or scene, or resets on .sentence/.none.
    @Test(arguments: [
        (PauseShaper.Boundary.none, true),
        (PauseShaper.Boundary.sentence, true),
        (PauseShaper.Boundary.paragraph, false),
        (PauseShaper.Boundary.scene, false),
    ])
    func quoteCarryAcrossBoundaries(_ boundary: PauseShaper.Boundary, _ carries: Bool) {
        let a = sentence("\(lq)Run away", pause: boundary)
        let b = sentence("to the hills,\(rq) he said.")
        let scans = QuoteScanner.scan(sentences: [a, b])
        #expect(scans.count == 2)
        #expect(scans[0].endsInQuote)
        let firstSegDialogue = scans[1].segments.first?.isDialogue
        #expect(firstSegDialogue == carries)
        #expect(QuoteScanner.resetsAfter(boundary) == !carries)
    }

    /// OC-QS-10. a reset also stops a stray closer-free paragraph from leaking: after a
    /// paragraph reset the next sentence's later closer is stray, so it has NO dialogue.
    /// Red if: paragraph reset removed (the third sentence becomes dialogue).
    @Test func resetKeepsLaterSentenceNarration() {
        let a = sentence("\(lq)Never closed", pause: .paragraph)
        let b = sentence("Plain words follow.")
        let scans = QuoteScanner.scan(sentences: [a, b])
        #expect(!scans[1].hasDialogueWords)
        #expect(scans[1].hasNarrationWords)
    }
}

// MARK: - ProsodyContext (f695066)

@MainActor
struct QAProsodyContextTests {

    /// OC-PC-01. empty chapter yields no contexts; one sentence has no neighbours.
    /// Red if: build indexes out of range or invents neighbours.
    @Test func emptyAndSingle() {
        #expect(ProsodyContext.build([]).isEmpty)
        let c = ProsodyContext.build([sentence("Alone.")])
        #expect(c.count == 1)
        #expect(c[0].previous == nil)
        #expect(c[0].next == nil)
        #expect(c[0].kind == .narration)
    }

    /// OC-PC-02. scene boundary cuts both sides; paragraph and sentence do not.
    /// Red if: the scene check is dropped, or paragraph is treated as a cut.
    @Test func sceneCutsParagraphDoesNot() {
        let list = [
            sentence("One.", pause: .sentence),
            sentence("Two.", pause: .scene),
            sentence("Three.", pause: .paragraph),
            sentence("Four."),
        ]
        let c = ProsodyContext.build(list)
        #expect(c.map(\.previous) == [nil, "One.", nil, "Three."])
        #expect(c.map(\.next) == ["Two.", nil, "Four.", nil])
    }

    /// OC-PC-03. kind classification for narration / dialogue / mixed.
    /// Red if: the (dialogue, narration) switch is mis-ordered.
    @Test func kindClassification() {
        let c = ProsodyContext.build([
            sentence("He walked home."),
            sentence("\(lq)Come in.\(rq)"),
            sentence("\(lq)Come in,\(rq) she said."),
        ])
        #expect(c.map(\.kind) == [.narration, .dialogue, .mixed])
    }
}

// MARK: - DialogueSplitter (c73529c)

@MainActor
struct QADialogueSplitterTests {

    private func pieces(_ t: String, pause: PauseShaper.Boundary = .sentence) -> (Sentence, [DialogueSplitter.Piece]) {
        let s = sentence(t, pause: pause)
        return (s, DialogueSplitter.pieces(for: s, scan: QuoteScanner.scan(t)))
    }

    /// OC-DS-01. exact split of a narration-dialogue-narration sentence.
    /// Red if: any text/flag/offset/token count in the split is off by one.
    @Test func exactSplitNarrationDialogueNarration() {
        let (_, p) = pieces("She said, \(lq)Wait,\(rq) then left.")
        #expect(p.map(\.text) == ["She said, ", "\(lq)Wait,\(rq)", " then left."])
        #expect(p.map(\.isDialogue) == [false, true, false])
        #expect(p.map(\.tokenCount) == [2, 1, 2])
        #expect(p.map(\.firstTokenOffset) == [0, 2, 3])
        #expect(p.map(\.endsSentence) == [false, false, true])
    }

    /// OC-DS-02. property over awkward mixed sentences: text round-trips, tokens sum, offsets are
    /// contiguous, exactly one endsSentence and it is last. (No text lost or duplicated.)
    /// Red if: a piece drops or doubles a character, or endsSentence marks the wrong piece.
    @Test(arguments: [
        "\(lq)Come in,\(rq) she said quietly.",
        "He paused \(lq)well\(rq) and \(lq)no\(rq) again.",
        "\(lq)Hi,\(rq)she said.",
        "She said \(lq)stop\(rq)\u{2014}and left.",
        "\(lq)Wait\u{2026}\(rq) he whispered\u{2026} \(lq)please.\(rq)",
        "\(lq)Caf\u{00E9},\(rq) said Zo\u{00EB}, \u{1F600} smiling.",
        "She read \"aloud\" for him.",
        "He said \(lq)run",
    ])
    func splitIsLosslessAndConsistent(_ t: String) {
        let (s, p) = pieces(t)
        #expect(!p.isEmpty)
        #expect(p.map(\.text).joined() == t)
        #expect(p.map(\.tokenCount).reduce(0, +) == s.tokenCount)
        var expectedOffset = 0
        for piece in p {
            #expect(piece.firstTokenOffset == expectedOffset)
            expectedOffset += piece.tokenCount
        }
        #expect(p.filter(\.endsSentence).count == 1)
        #expect(p.last?.endsSentence == true)
    }

    /// OC-DS-03. pure narration and pure dialogue stay ONE piece with the right flag; a sentence
    /// of only quote marks stays one non-dialogue piece.
    /// Red if: the "both kinds present" guard is removed.
    @Test func singleKindStaysWhole() {
        let (_, n) = pieces("Plain narration here.")
        #expect(n.count == 1 && !n[0].isDialogue && n[0].endsSentence)
        let (_, d) = pieces("\(lq)All spoken words.\(rq)")
        #expect(d.count == 1 && d[0].isDialogue)
        let (_, w) = pieces("\(lq)\(rq)")
        #expect(w.count == 1 && !w[0].isDialogue)
    }

    /// OC-DS-04. unsplit(): dialogue only when pure dialogue; nil scan is never dialogue.
    /// Red if: unsplit flags a mixed sentence as dialogue or trusts a nil scan.
    @Test func unsplitDialogueFlag() {
        let m = sentence("\(lq)Come in,\(rq) she said.")
        let d = sentence("\(lq)Come in.\(rq)")
        #expect(DialogueSplitter.unsplit(m, scan: QuoteScanner.scan(m.text)).isDialogue == false)
        #expect(DialogueSplitter.unsplit(d, scan: QuoteScanner.scan(d.text)).isDialogue == true)
        #expect(DialogueSplitter.unsplit(d, scan: nil).isDialogue == false)
        #expect(DialogueSplitter.unsplit(m, scan: nil).tokenCount == m.tokenCount)
    }

    /// OC-DS-05. a mixed sentence splits only when the scan is supplied (toggle-off behaviour in the
    /// engine feeds no scans); with a carried-in quote the opening is dialogue.
    /// Red if: pieces() ignores a carried-in quote state.
    @Test func carriedQuoteSplitsLeadingDialogue() {
        let two = [
            sentence("\(lq)I came. I saw", first: 0),
            sentence("I left,\(rq) he said.", first: 4),
        ]
        let scans = QuoteScanner.scan(sentences: two)
        let p = DialogueSplitter.pieces(for: two[1], scan: scans[1])
        #expect(p.map(\.isDialogue) == [true, false])
        #expect(p.map(\.text) == ["I left,\(rq)", " he said."])
    }

    /// OC-DS-06. scans(for:within:): matched by first token index AND identical text; a changed
    /// text or unknown index yields nil, and the count is one per spoken sentence.
    /// Red if: the text equality check or index lookup is removed.
    @Test func scansMatchByIdentity() {
        let whole = [sentence("\(lq)Hi,\(rq) she said.", first: 0), sentence("He left.", first: 3)]
        let same = DialogueSplitter.scans(for: whole, within: whole)
        #expect(same.count == 2 && same.allSatisfy { $0 != nil })

        let altered = Sentence(text: "Hi, she said.", firstTokenIndex: 0, tokenCount: 3)
        let moved = Sentence(text: "He left.", firstTokenIndex: 99, tokenCount: 2)
        let r = DialogueSplitter.scans(for: [altered, moved], within: whole)
        #expect(r.count == 2)
        #expect(r[0] == nil)
        #expect(r[1] == nil)
        #expect(DialogueSplitter.scans(for: [], within: whole).isEmpty)
    }
}

// MARK: - Baker caching rules (d2497fa)

@MainActor
struct QABakerCachingTests {

    private static let good = "<speak>Hello <emphasis level=\"moderate\">there</emphasis>, friend.</speak>"
    private static let s = "Hello there, friend."

    /// OC-BK-01. many consecutive failures cache NOTHING, then one success sticks; each call
    /// made its own session (11 sessions for 10 fails + 1 success).
    /// Red if: .failed is ever stored, or a failure stops the next call from reaching the model.
    @Test func tenFailuresCacheNothingThenSuccessSticks() async {
        let store = ProsodyStore(bookID: UUID())
        let model = ScriptedModel([.fail, .fail, .fail, .fail, .fail,
                                   .fail, .fail, .fail, .fail, .fail, .reply(Self.good)])
        let baker = ProsodyBaker(makeSession: model.makeSession)
        for _ in 0..<10 {
            let r = await baker.bake(Self.s, store: store)
            #expect(r.failed)
            #expect(!r.enriched)
            #expect(!(await store.contains(Self.s)))
        }
        let ok = await baker.bake(Self.s, store: store)
        #expect(!ok.failed)
        #expect(ok.enriched)
        #expect(await store.contains(Self.s))
        #expect(model.sessionsMade == 11)
    }

    /// OC-BK-02. a failed bake reports failed:true with the plain wrapped text (no emphasis).
    /// Red if: failure returns the raw model text or loses the sentence.
    @Test func failedBakeReturnsPlainSpeak() async {
        let model = ScriptedModel([.fail])
        let r = await ProsodyBaker(makeSession: model.makeSession).bake(Self.s, store: nil)
        #expect(r.failed)
        #expect(r.ssml == "<speak>Hello there, friend.</speak>")
    }

    /// OC-BK-03. a whitespace-only sentence never reaches the model and is never stored.
    /// Red if: the empty guard is removed (a session is made / a verdict stored).
    @Test func whitespaceSentenceNeverCallsModelOrStores() async {
        let store = ProsodyStore(bookID: UUID())
        let model = ScriptedModel([.reply(Self.good)])
        let r = await ProsodyBaker(makeSession: model.makeSession).bake("  \n ", store: store)
        #expect(!r.failed && !r.enriched)
        #expect(model.sessionsMade == 0)
        #expect(!(await store.contains("  \n ")))
    }

    /// OC-BK-04. 1200 characters (max) goes to the model, 1201 (max+1) is declined and cached
    /// with zero sessions; surrounding whitespace is not counted.
    /// Red if: the limit comparison changes (<= to <), or untrimmed length is measured.
    @Test func targetLengthBoundary() async {
        let store = ProsodyStore(bookID: UUID())
        let model = ScriptedModel([.fail])
        let baker = ProsodyBaker(makeSession: model.makeSession)

        let atMax = String(repeating: "a", count: 1200)
        _ = await baker.bake("  " + atMax + "  ", store: store)
        #expect(model.sessionsMade == 1)

        let over = String(repeating: "b", count: 1201)
        let r = await baker.bake(over, store: store)
        #expect(!r.failed)
        #expect(model.sessionsMade == 1)             // unchanged: declined without a session
        #expect(await store.contains(over))
        #expect(!(await store.contains("  " + atMax + "  ")))   // the failure was not cached
    }

    /// OC-BK-05. a decline is cached with failed:false and the model is not asked again, while
    /// a DIFFERENT sentence after it still reaches the model (cache is per sentence).
    /// Red if: .declined is treated as .failed, or the cache is not keyed by sentence.
    @Test func declineCachedPerSentence() async {
        let store = ProsodyStore(bookID: UUID())
        let model = ScriptedModel([.decline, .reply(Self.good)])
        let baker = ProsodyBaker(makeSession: model.makeSession)
        let first = await baker.bake("Declined sentence here.", store: store)
        #expect(!first.failed && !first.enriched)
        _ = await baker.bake("Declined sentence here.", store: store)
        #expect(model.sessionsMade == 1)
        let other = await baker.bake(Self.s, store: store)
        #expect(other.enriched)
        #expect(model.sessionsMade == 2)
    }

    /// OC-BK-06. a cached verdict round-trips through a FRESH store instance (persistence read
    /// where the user reads it), and a failure does not appear there.
    /// Red if: the store write is skipped or the failure is stored.
    @Test func verdictsPersistThroughFreshStore() async {
        let id = UUID()
        let store = ProsodyStore(bookID: id)
        let model = ScriptedModel([.reply(Self.good), .fail])
        let baker = ProsodyBaker(makeSession: model.makeSession)
        _ = await baker.bake(Self.s, store: store)
        _ = await baker.bake("This one fails to bake.", store: store)
        await store.flush()

        let fresh = ProsodyStore(bookID: id)
        #expect(await fresh.contains(Self.s))
        #expect(await fresh.ssml(for: Self.s) == Self.good)
        #expect(!(await fresh.contains("This one fails to bake.")))
    }
}

// MARK: - promptVersion invalidation (d2497fa)

@MainActor
struct QAPromptVersionTests {

    private func file(_ id: UUID, _ suffix: String) -> URL {
        URL.prosodyDirectory.appendingPathComponent("\(id.uuidString)\(suffix).json")
    }

    /// OC-PV-01. the version is 7 and the live cache file is named for it.
    /// Red if: promptVersion changes without the cache key changing, or the name drops it.
    @Test func versionEightFileName() async {
        let id = UUID()
        let store = ProsodyStore(bookID: id)
        await store.store(ssml: "<speak>x y</speak>", for: "x y")
        await store.flush()
        #expect(ProsodyStore.promptVersion == 8)
        #expect(FileManager.default.fileExists(atPath: file(id, "-v8").path))
        #expect(!FileManager.default.fileExists(atPath: file(id, "-v7").path))
    }

    /// OC-PV-02. a poisoned v4 cache is NOT loaded and is deleted; same for v1-v3 and unversioned.
    /// Red if: the loader reads an older version, or the cleanup range stops short of v4.
    @Test func staleCachesAreDiscardedAndDeleted() async throws {
        let id = UUID()
        // Produce a real, valid cache payload via a store, then re-home it under old names.
        let seed = ProsodyStore(bookID: id)
        await seed.store(ssml: "<speak>poisoned plain</speak>", for: "Poisoned sentence.")
        await seed.flush()
        let payload = try Data(contentsOf: file(id, "-v8"))
        try FileManager.default.removeItem(at: file(id, "-v8"))
        for suffix in ["", "-v1", "-v2", "-v3", "-v4", "-v5", "-v6", "-v7"] {
            try payload.write(to: file(id, suffix))
        }

        let fresh = ProsodyStore(bookID: id)
        #expect(!(await fresh.contains("Poisoned sentence.")))
        for suffix in ["", "-v1", "-v2", "-v3", "-v4", "-v5", "-v6", "-v7"] {
            #expect(!FileManager.default.fileExists(atPath: file(id, suffix).path), "stale file \(suffix) survived")
        }
    }

    /// OC-PV-03. cleanup is per book: another book's v4 file is untouched.
    /// Red if: cleanup deletes by directory wildcard instead of this book's id.
    @Test func cleanupLeavesOtherBooksAlone() async throws {
        let mine = UUID(), other = UUID()
        let seed = ProsodyStore(bookID: other)
        await seed.store(ssml: "<speak>k l</speak>", for: "k l")
        await seed.flush()
        let payload = try Data(contentsOf: file(other, "-v8"))
        try payload.write(to: file(other, "-v4"))

        _ = ProsodyStore(bookID: mine)
        #expect(FileManager.default.fileExists(atPath: file(other, "-v4").path))
        try? FileManager.default.removeItem(at: file(other, "-v4"))
    }
}

// MARK: - Voice ordering / lookup (cb9c455, c73529c)

@Suite(.serialized)
@MainActor
struct QAVoiceOrderingTests {

    private func v(_ id: String, _ name: String, _ lang: String, _ q: Int) -> SpeechTuning.VoiceDescriptor {
        SpeechTuning.VoiceDescriptor(identifier: id, name: name, language: lang, qualityRank: q)
    }

    /// OC-VO-01. empty and single-element lists are returned as-is.
    /// Red if: the sort assumes at least two voices.
    @Test func emptyAndSingle() {
        #expect(SpeechTuning.orderVoices([], bookLanguage: "en").isEmpty)
        let one = v("a", "Ann", "en-US", 1)
        #expect(SpeechTuning.orderVoices([one], bookLanguage: nil).map(\.identifier) == ["a"])
    }

    /// OC-VO-02. book language first, then quality desc, then name asc, then identifier asc.
    /// Red if: any tie-break level is dropped or reversed.
    @Test func fullTieBreakChain() {
        let voices = [
            v("fr1", "Zed", "fr-FR", 3),
            v("en-c", "Bob", "en-GB", 1),
            v("en-p-b", "Bob", "en-US", 3),
            v("en-p-a", "Bob", "en-US", 3),
            v("en-e", "Amy", "en-AU", 2),
            v("en-p-ann", "Ann", "en-US", 3),
        ]
        let out = SpeechTuning.orderVoices(voices, bookLanguage: "en-US")
        #expect(out.map(\.identifier) == ["en-p-ann", "en-p-a", "en-p-b", "en-e", "en-c", "fr1"])
    }

    /// OC-VO-03. a French book puts French first; nil language means English first.
    /// Red if: bookLanguage is ignored or the nil default is not "en".
    @Test func bookLanguageSelectsGroup() {
        let voices = [v("e", "E", "en-US", 3), v("f", "F", "fr-CA", 1)]
        #expect(SpeechTuning.orderVoices(voices, bookLanguage: "fr_FR").map(\.identifier) == ["f", "e"])
        #expect(SpeechTuning.orderVoices(voices, bookLanguage: nil).map(\.identifier) == ["e", "f"])
    }

    /// OC-VO-04. primaryLanguage normalisation including empty.
    /// Red if: separator handling or lowercasing changes.
    @Test func primaryLanguageCases() {
        #expect(SpeechTuning.primaryLanguage("en-US") == "en")
        #expect(SpeechTuning.primaryLanguage("EN_gb") == "en")
        #expect(SpeechTuning.primaryLanguage("fr") == "fr")
        #expect(SpeechTuning.primaryLanguage("") == "")
    }

    /// OC-VO-05. quality labels for 3/2/other.
    /// Red if: the rank-to-label table shifts.
    @Test func qualityLabels() {
        #expect(v("a", "A", "en", 3).qualityLabel == "Premium")
        #expect(v("a", "A", "en", 2).qualityLabel == "Enhanced")
        #expect(v("a", "A", "en", 1).qualityLabel == "Compact")
        #expect(v("a", "A", "en", 0).qualityLabel == "Compact")
    }

    /// OC-VO-06. an identifier that is absent resolves to nil (never a stand-in voice).
    /// Red if: voice(identifier:) falls back to a default voice for an unknown id.
    @Test func missingIdentifierResolvesToNil() {
        #expect(SpeechTuning.voice(identifier: nil) == nil)
        #expect(SpeechTuning.voice(identifier: "") == nil)
        #expect(SpeechTuning.voice(identifier: "com.example.no-such-voice") == nil)
    }

    /// OC-VO-07. toggle default is OFF (no dialogue voice, no scans), engine unchanged.
    /// Red if: the default flips on or the engine defaults to a dialogue voice.
    @Test func dialogueVoiceDefaultsOff() {
        #expect(QuietAudio.appleEngine().dialogueVoice == nil)
    }
}
