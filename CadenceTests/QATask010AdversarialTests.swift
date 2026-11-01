import Foundation
import SwiftData
import Testing
@testable import Cadence

// Adversarial QA of TASK-010 (QA-1..7 extraction fixes + the versioned v1/v2 -> v3 saved-place
// migration), written blind from the ticket's acceptance criteria. Expected values are literals.
// Every test names the behavior it guards and the change that would turn it red.

private typealias T10Pos = PositionMigration.Position

private let t10Xhtml = "application/xhtml+xml"

private func t10Item(_ id: String, _ href: String) -> String {
    "<item id=\"\(id)\" href=\"\(href)\" media-type=\"\(t10Xhtml)\"/>"
}

private func t10Text(_ html: String) -> String {
    HTMLText.extract(from: html).trimmingCharacters(in: .whitespacesAndNewlines)
}

private func t10Zip(_ files: [(String, String)]) throws -> ZipArchive {
    try #require(ZipArchive(data: EPUBFixture.zip(files.map { ($0.0, Data($0.1.utf8)) })))
}

private func t10Resolve(_ files: [(String, String)], _ href: String, opfDir: String = "") throws -> String? {
    let zip = try t10Zip(files)
    return EPUBPath.data(in: zip, href: href, relativeTo: opfDir).map { String(decoding: $0, as: UTF8.self) }
}

// MARK: - A. Zip / href resolution (QA-3 case-insensitive fallback, QA-4 ?query)

struct QAT10HrefTests {
    // Red if the case-insensitive fallback is removed (the chapter would be dropped).
    @Test func caseVariantResolvesWhenNoExactEntryExists() throws {
        // given only a lowercase entry, and an href spelled with capitals
        // when resolved, then the variant's bytes come back
        #expect(try t10Resolve([("OEBPS/text/ch1.xhtml", "variant")], "Text/Ch1.xhtml", opfDir: "OEBPS") == "variant")
    }

    // Red if the fallback runs before (or instead of) the exact match, in either archive order.
    @Test func exactEntryBeatsCaseVariantWhicheverComesFirstInTheArchive() throws {
        let variantFirst = [("OEBPS/text/ch1.xhtml", "variant"), ("OEBPS/Text/Ch1.xhtml", "exact")]
        let exactFirst = [("OEBPS/Text/Ch1.xhtml", "exact"), ("OEBPS/text/ch1.xhtml", "variant")]
        #expect(try t10Resolve(variantFirst, "Text/Ch1.xhtml", opfDir: "OEBPS") == "exact")
        #expect(try t10Resolve(exactFirst, "Text/Ch1.xhtml", opfDir: "OEBPS") == "exact")
    }

    // Red if exact and case-insensitive lookups are interleaved per candidate: the decoded candidate
    // "A B.xhtml" has a case-variant entry "a b.xhtml", but the RAW candidate "A%20B.xhtml" is an
    // exact entry and must win.
    @Test func anExactMatchOnALaterCandidateBeatsACaseVariantOnAnEarlierOne() throws {
        let files = [("a b.xhtml", "spaced-variant"), ("A%20B.xhtml", "literal-exact")]
        #expect(try t10Resolve(files, "A%20B.xhtml") == "literal-exact")
    }

    // Red if the fallback prefers the LAST entry (documented: first in archive order wins).
    @Test func severalCaseVariantsResolveToTheFirstInArchiveOrder() throws {
        #expect(try t10Resolve([("x.XHTML", "first"), ("X.xhtml", "second")], "x.xhtml") == "first")
        #expect(try t10Resolve([("X.xhtml", "second"), ("x.XHTML", "first")], "x.xhtml") == "second")
    }

    // Red if the query is not cut before lookup.
    @Test func queryIsStrippedBeforeLookup() throws {
        let files = [("c.xhtml", "plain")]
        #expect(try t10Resolve(files, "c.xhtml?v=1") == "plain")
        #expect(try t10Resolve(files, "c.xhtml?v=1#frag") == "plain")      // query then fragment
        #expect(try t10Resolve(files, "c.xhtml#frag?x=1") == "plain")      // the fragment ends the path first
        #expect(try t10Resolve(files, "C.xhtml?v=1") == "plain")           // query + case-fold
        #expect(try t10Resolve([("a b.xhtml", "spaced")], "a%20b.xhtml?v=1") == "spaced") // query + percent-decode
    }

    // Red if an archive that really contains a '?' in an entry name stops resolving, or if the literal
    // is preferred over the stripped name.
    @Test func literalQuestionMarkEntryStillResolvesAndStrippedNameWinsWhenBothExist() throws {
        #expect(try t10Resolve([("c.xhtml?v=1", "literal")], "c.xhtml?v=1") == "literal")
        #expect(try t10Resolve([("c.xhtml?v=1", "literal"), ("c.xhtml", "stripped")], "c.xhtml?v=1") == "stripped")
        #expect(try t10Resolve([("c.xhtml", "stripped"), ("c.xhtml?v=1", "literal")], "c.xhtml?v=1") == "stripped")
    }

    // Red if candidates() reorders (stripped-decoded, stripped-raw, then the query-kept pair).
    @Test func candidateListOrderIsStrippedFirstThenQueryKept() {
        #expect(EPUBPath.candidates(for: "c.xhtml?v=1", relativeTo: "") == ["c.xhtml", "c.xhtml?v=1"])
        #expect(EPUBPath.candidates(for: "a%20b.xhtml?v=1", relativeTo: "")
                == ["a b.xhtml", "a%20b.xhtml", "a b.xhtml?v=1", "a%20b.xhtml?v=1"])
    }

    // Negatives: nothing to find must be nil, not a crash or a wrong entry.
    @Test func hrefsThatNameNothingResolveToNil() throws {
        let files = [("c.xhtml", "plain"), ("x.com/a.xhtml", "external-lookalike")]
        #expect(try t10Resolve(files, "missing.xhtml") == nil)
        #expect(try t10Resolve(files, "") == nil)
        #expect(try t10Resolve(files, "#frag") == nil)
        #expect(try t10Resolve(files, "https://x.com/a.xhtml") == nil)
        #expect(EPUBPath.candidates(for: "https://x.com/a.xhtml", relativeTo: "").isEmpty)
    }

    // Red if '..' handling breaks when combined with the case fallback.
    @Test func parentSegmentsStillResolveWithTheCaseFallback() throws {
        #expect(try t10Resolve([("Text/ch1.xhtml", "up")], "../text/CH1.xhtml", opfDir: "OEBPS") == "up")
    }
}

// MARK: - B. Headings (QA-5)

struct QAT10HeadingTests {
    // Red if headings are searched h1-first instead of in document order.
    @Test func firstHeadingInDocumentOrderWinsWhateverItsLevel() {
        #expect(HTMLText.firstHeading(from: "<h3>Third</h3><p>x</p><h1>First</h1>") == "Third")
        #expect(HTMLText.firstHeading(from: "<h6>Six</h6><h2>Two</h2>") == "Six")
    }

    // Red if any level h1..h6 is missing from the pattern.
    @Test func everyLevelFromH1ToH6IsAHeading() {
        for level in 1...6 {
            #expect(HTMLText.firstHeading(from: "<p>x</p><h\(level)>Level \(level)</h\(level)>") == "Level \(level)")
        }
    }

    // Red if an empty / image-only heading ends the search.
    @Test func emptyAndImageOnlyHeadingsAreSkipped() {
        #expect(HTMLText.firstHeading(from: "<h2></h2><h3><img src=\"x.png\"/></h3><h4>  </h4><h5>Real</h5>") == "Real")
    }

    // Red if the heading pattern is loosened to a prefix match (<header>, <h7>, <hr>).
    @Test func lookalikeTagsAreNotHeadings() {
        #expect(HTMLText.firstHeading(from: "<header>Banner</header><hr/><h7>Seven</h7><p>x</p>") == nil)
        #expect(HTMLText.firstHeading(from: "<header>Banner</header><h2>Real</h2>") == "Real")
    }

    // Red if commented-out or scripted heading markup is considered.
    @Test func headingsInCommentsAndScriptsAreIgnored() {
        #expect(HTMLText.firstHeading(from: "<!-- <h1>Old</h1> --><h2>New</h2>") == "New")
        #expect(HTMLText.firstHeading(from: "<script>var h = \"<h1>Js</h1>\";</script><h2>Real</h2>") == "Real")
        #expect(HTMLText.firstHeading(from: "<style>/* <h1>Css</h1> */</style><h2>Real</h2>") == "Real")
    }

    // Red if a '>' inside an attribute ends the heading's open tag early.
    @Test func closingAngleInsideAHeadingAttribute() {
        #expect(HTMLText.firstHeading(from: "<h1 title=\"a>b\">Heading</h1>") == "Heading")
        #expect(HTMLText.firstHeading(from: "<h1 data-x='1>2'>Single</h1>") == "Single")
    }

    // Red if nested markup / entities / case are not folded.
    @Test func nestedMarkupEntitiesAndUpperCaseTagsFoldIntoOneLine() {
        #expect(HTMLText.firstHeading(from: "<h1><span>Hello</span> &amp; <em>World</em></h1>") == "Hello & World")
        #expect(HTMLText.firstHeading(from: "<H2>Up</H2>") == "Up")
        #expect(HTMLText.firstHeading(from: "<h1>Two\n   lines</h1>") == "Two lines")
    }

    // Red if a self-closing <h1/> swallows the next heading, or mismatched levels pair up.
    @Test func selfClosingAndMismatchedHeadingsDoNotPair() {
        #expect(HTMLText.firstHeading(from: "<h1/><h2>Next</h2>") == "Next")
        #expect(HTMLText.firstHeading(from: "<h1>One</h2><h3>Three</h3>") == "Three")
    }

    // Red if the title fallback is lost, or if a heading stops beating it.
    @Test func titleIsTheFallbackAndAHeadingBeatsIt() {
        #expect(HTMLText.firstHeading(from: "<head><title>Only Title</title></head><body><p>x</p></body>") == "Only Title")
        #expect(HTMLText.firstHeading(from: "<head><title>Title</title></head><body><h3>Heading</h3></body>") == "Heading")
        #expect(HTMLText.firstHeading(from: "<head><title lang=\"a>b\">T</title></head><body><p>x</p></body>") == "T")
        #expect(HTMLText.firstHeading(from: "<p>nothing here</p>") == nil)
    }

    // A commented-out <title> is not the title. KNOWN ISSUE (QAT10-A, Minor): firstHeading runs the title
    // fallback on un-stripped html, so the comment's <title> wins. Pin: goes red-as-"unexpected pass"
    // the day it is fixed, which is the cue to delete the wrapper.
    @Test func commentedOutTitleIsNotTheFallback() {
        withKnownIssue("QAT10-A: commented-out <title> wins the title fallback") {
            #expect(HTMLText.firstHeading(from: "<head><!-- <title>Old</title> --><title>Real</title></head><body><p>x</p></body>") == "Real")
        }
    }

    // End to end: the parsed chapter carries the document-order heading as its title.
    @Test func parsedChapterTitleIsTheFirstHeadingInDocumentOrder() throws {
        let epub = EPUBFixture.epub(manifest: t10Item("c1", "c1.xhtml"), spine: #"<itemref idref="n0" linear="no"/><itemref idref="c1"/>"#,
                                    files: [("c1.xhtml", EPUBFixture.xhtml("<h3>Third</h3><p>body words</p><h1>First</h1>",
                                                                          head: "<title>Leak</title>"))])
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.chapters.count == 1)
        #expect(doc.chapters[0].title == "Third")
    }
}

// MARK: - C. Tag / comment / script / CDATA removal (QA-1, QA-2, QA-6, QA-7)

struct QAT10RemovalTests {
    // Red if '>' inside a quoted attribute ends the tag, leaving `b">` residue in the text.
    @Test func closingAngleInsideQuotedAttributesLeavesNoResidue() {
        #expect(t10Text("<p>Say <a title=\"a>b\">hi</a> now</p>") == "Say hi now")
        #expect(t10Text("<p><span data-x='1>2'>x</span></p>") == "x")
        #expect(t10Text("<p><img alt=\"a>b\"/>After</p>") == "After")
        #expect(t10Text("<p>one<br title=\"a>b\">two</p>") == "one\ntwo")
    }

    // Red if an apostrophe inside a double-quoted attribute (or the reverse) unbalances the scan.
    @Test func quotesOfTheOtherKindInsideAnAttributeAreLiteral() {
        #expect(t10Text("<p title=\"it's\">Hi</p>") == "Hi")
        #expect(t10Text("<p title='say \"x\"'>Hi</p>") == "Hi")
    }

    // Red if scene-break detection stops at a '>' inside the marker's own attributes.
    @Test func sceneBreaksWithAClosingAngleInAnAttribute() {
        #expect(t10Text("<p>A</p><p class=\"break\" title=\"a>b\"/><p>B</p>") == "A\n\n\(HTMLText.sceneBreak)\n\nB")
        #expect(t10Text("<p>A</p><hr title=\"a>b\"/><p>B</p>") == "A\n\n\(HTMLText.sceneBreak)\n\nB")
        #expect(t10Text("<p>A</p><img alt=\"* * *\" title=\"x>y\"/><p>B</p>") == "A\n\n\(HTMLText.sceneBreak)\n\nB")
    }

    // Boundary: one unbalanced quote must not eat the text after it.
    @Test func anUnbalancedQuoteDoesNotEatFollowingText() {
        #expect(t10Text("<p title=\"oops>First</p><p>Second</p>") == "First\n\nSecond")
    }

    // Boundary: TWO broken tags in a row. The stray-quote fallback must not make this worse than
    // leaving only the tag stub behind.
    // KNOWN ISSUE (QAT10-B, Minor): the first paragraph is swallowed (reproduced: "One" is lost).
    @Test func twoUnbalancedQuotesInARowKeepBothParagraphs() {
        let result = t10Text("<p title=\"a>One</p><p title=\"b>Two</p>")
        withKnownIssue("QAT10-B: two stray-quote tags in a row swallow the first paragraph") {
            #expect(result.contains("One"))
        }
        #expect(result.contains("Two"))
    }

    // Red if the "<!--" inside a script pairs with a later real "-->" and eats the body between.
    @Test func commentMarkersInsideScriptAndStyleDoNotSwallowTheBody() {
        #expect(t10Text("<script>// <!-- hi\n</script><p>Kept</p>") == "Kept")
        #expect(t10Text("<style>/* <!-- */</style><p>Kept</p><!-- tail -->") == "Kept")
        #expect(t10Text("<script>var s=\"<!--\";</script><p>Alpha</p><p>Beta</p><!-- end -->") == "Alpha\n\nBeta")
        #expect(t10Text("<script>var s=\"-->\";</script><p>Kept</p>") == "Kept")
    }

    // Red if a script open tag inside a comment starts a block that eats the body.
    @Test func scriptOpenInsideACommentIsInert() {
        #expect(t10Text("<!-- <script> --><p>Kept</p><p>Also</p>") == "Kept\n\nAlso")
    }

    // Boundary: several comments, none eating the text between them.
    @Test func multipleCommentsKeepTheTextBetween() {
        #expect(t10Text("<p>A</p><!-- x --><p>B</p><!-- y --><p>C</p>") == "A\n\nB\n\nC")
    }

    // Red if a self-closed script (no close tag) starts a block that eats everything.
    @Test func selfClosedScriptDoesNotStartABlock() {
        #expect(t10Text("<script src=\"a.js\"/><p>Kept</p><p>Also</p>") == "Kept\n\nAlso")
    }

    // Red if <head> matching becomes a prefix match (<header>) or case-sensitive.
    @Test func headerIsNotHeadAndUpperCaseCloseTagsWork() {
        #expect(t10Text("<header><p>Banner</p></header><p>Body</p>") == "Banner\n\nBody")
        #expect(t10Text("<SCRIPT>var x;</SCRIPT><p>Kept</p>") == "Kept")
    }

    // Red if CDATA content is stripped as tags, or its markup characters are not escaped/decoded once.
    @Test func cdataContentIsLiteralText() {
        #expect(t10Text("<p>A</p><![CDATA[x < y && z]]>") == "A\n\nx < y && z")
        #expect(t10Text("<p><![CDATA[<b>bold</b>]]></p>") == "<b>bold</b>")
        #expect(t10Text("<p><![CDATA[line1\nline2]]></p>") == "line1\nline2")
        #expect(t10Text("<p><![CDATA[a]b]]></p>") == "a]b")
        #expect(t10Text("<p><![CDATA[<!-- not a comment -->]]></p>") == "<!-- not a comment -->")
    }

    // Red if CDATA text is entity-decoded twice (its "&amp;" is literal, ordinary text "&amp;" is "&").
    @Test func cdataIsNotDecodedTwiceButOrdinaryEntitiesAre() {
        #expect(t10Text("<p>AT&amp;T <![CDATA[AT&amp;T]]></p>") == "AT&T AT&amp;T")
    }

    // Red if CDATA inside a script or head block leaks out of the removal.
    @Test func cdataInsideScriptAndHeadIsRemoved() {
        #expect(t10Text("<script><![CDATA[ var x = \"leak\"; ]]></script><p>Kept</p>") == "Kept")
        #expect(t10Text("<head><title>T</title><![CDATA[ leak ]]></head><p>Kept</p>") == "Kept")
    }
}

// MARK: - D. Marker (v2 / v3 stamps and migrated sets) with injected defaults

struct QAT10MarkerTests {
    private func defaults() -> (UserDefaults, String) {
        let name = "qa.t10.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    private let id = UUID()

    // Red if the dispatch order or any boundary is wrong. Stamps: v2 = 1000, v3 = 2000.
    @Test func sourceMatrixForEveryEra() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        d.set(1000.0, forKey: "epub.extraction.v2.since")
        d.set(2000.0, forKey: "epub.extraction.v3.since")
        let m = PositionMigration.Marker(defaults: d)
        func source(_ t: Double) -> PositionMigration.ExtractionVersion? {
            m.migrationSource(bookID: id, addedAt: Date(timeIntervalSince1970: t))
        }
        #expect(source(0) == .v1)
        #expect(source(500) == .v1)
        #expect(source(999) == .v1)
        #expect(source(1000) == .v2)     // boundary: added exactly when v2 first ran
        #expect(source(1500) == .v2)
        #expect(source(1999) == .v2)
        #expect(source(2000) == nil)     // boundary: added exactly when v3 first ran
        #expect(source(9999) == nil)
    }

    // Red if a book recorded as migrated to v2 is routed as v1, or if v3-migrated is ignored.
    @Test func migratedSetsOverrideTheDates() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        d.set(1000.0, forKey: "epub.extraction.v2.since")
        d.set(2000.0, forKey: "epub.extraction.v3.since")
        let m = PositionMigration.Marker(defaults: d)
        let old = Date(timeIntervalSince1970: 0)
        d.set([id.uuidString], forKey: "epub.extraction.v2.migrated")
        #expect(m.migrationSource(bookID: id, addedAt: old) == .v2)
        #expect(m.migrationSource(bookID: UUID(), addedAt: old) == .v1)      // someone else's entry does not count
        d.set([id.uuidString], forKey: "epub.extraction.v3.migrated")
        #expect(m.migrationSource(bookID: id, addedAt: old) == nil)          // v3 beats v2
        #expect(!m.needsMigration(bookID: id, addedAt: old))
    }

    // Red if an unstamped defaults store treats any book as current.
    @Test func nothingStampedMeansEveryStoredBookIsV1() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let m = PositionMigration.Marker(defaults: d)
        #expect(m.migrationSource(bookID: id, addedAt: Date(timeIntervalSince1970: 0)) == .v1)
        #expect(m.migrationSource(bookID: id, addedAt: Date(timeIntervalSince1970: 9_999_999_999)) == .v1)
    }

    // The TASK-007 build left only a v2 stamp: books added after it are v2 until a v3 build stamps.
    @Test func onlyAV2StampMeansNewerBooksAreV2() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        d.set(1000.0, forKey: "epub.extraction.v2.since")
        let m = PositionMigration.Marker(defaults: d)
        #expect(m.migrationSource(bookID: id, addedAt: Date(timeIntervalSince1970: 500)) == .v1)
        #expect(m.migrationSource(bookID: id, addedAt: Date(timeIntervalSince1970: 5000)) == .v2)
    }

    // Red if markMigrated writes the v2 key, drops earlier entries, duplicates, or does not persist.
    @Test func markMigratedWritesOnlyTheV3KeyAndPersists() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let other = UUID()
        d.set([other.uuidString], forKey: "epub.extraction.v2.migrated")
        d.set(1000.0, forKey: "epub.extraction.v2.since")
        d.set(2000.0, forKey: "epub.extraction.v3.since")
        PositionMigration.Marker(defaults: d).markMigrated(bookID: id)
        PositionMigration.Marker(defaults: d).markMigrated(bookID: id)   // idempotent
        PositionMigration.Marker(defaults: d).markMigrated(bookID: other)

        #expect(d.stringArray(forKey: "epub.extraction.v2.migrated") == [other.uuidString])   // untouched
        #expect(d.stringArray(forKey: "epub.extraction.v3.migrated")?.sorted() == [id.uuidString, other.uuidString].sorted())
        // read back through a fresh Marker
        let fresh = PositionMigration.Marker(defaults: d)
        #expect(fresh.migrationSource(bookID: id, addedAt: Date(timeIntervalSince1970: 0)) == nil)
        #expect(fresh.migrationSource(bookID: UUID(), addedAt: Date(timeIntervalSince1970: 0)) == .v1)
    }

    // Red if stampIfNeeded overwrites an existing stamp, skips v3 when v2 exists, or is not idempotent.
    @Test func stampIfNeededSetsOnlyMissingStampsAndNeverOverwrites() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let m = PositionMigration.Marker(defaults: d)
        m.stampIfNeeded(now: Date(timeIntervalSince1970: 5000))
        #expect(d.double(forKey: "epub.extraction.v2.since") == 5000)
        #expect(d.double(forKey: "epub.extraction.v3.since") == 5000)
        m.stampIfNeeded(now: Date(timeIntervalSince1970: 9000))
        #expect(d.double(forKey: "epub.extraction.v2.since") == 5000)
        #expect(d.double(forKey: "epub.extraction.v3.since") == 5000)

        let (d2, name2) = defaults()
        defer { d2.removePersistentDomain(forName: name2) }
        d2.set(1000.0, forKey: "epub.extraction.v2.since")
        PositionMigration.Marker(defaults: d2).stampIfNeeded(now: Date(timeIntervalSince1970: 7000))
        #expect(d2.double(forKey: "epub.extraction.v2.since") == 1000)   // the v2 build's stamp survives
        #expect(d2.double(forKey: "epub.extraction.v3.since") == 7000)
    }
}

// MARK: - E. ReadingSession.load(): v1, v2 and fresh-v3 books all land on the same word

enum QAT10Era: String, CaseIterable, Sendable { case v1, v2, v3 }

/// c1: heading, 20 words, a script holding "<!--", 10 more words, a trailing real comment.
/// c2: href `Text/Two.xhtml`, archive entry `text/two.xhtml` (needs the case fallback).
/// c3: leaky head, heading "Gamma", 30 words with a `>` inside an attribute.
private enum ThreeEraBook {
    static let pre = (0..<20).map { "pre\($0)" }.joined(separator: " ")
    static let mid = (0..<10).map { "mid\($0)" }.joined(separator: " ")
    static let two = (0..<15).map { "two\($0)" }.joined(separator: " ")
    static var gamma: String {
        (0..<30).map { $0 == 1 ? "<a title=\"x>y\">gamma1</a>" : "gamma\($0)" }.joined(separator: " ")
    }

    static func epub() -> Data {
        EPUBFixture.epub(
            manifest: t10Item("n0", "n0.xhtml") + t10Item("c1", "c1.xhtml") + t10Item("c2", "Text/Two.xhtml") + t10Item("c3", "c3.xhtml"),
            spine: #"<itemref idref="n0" linear="no"/><itemref idref="c1"/><itemref idref="c2"/><itemref idref="c3"/>"#,
            files: [
                ("n0.xhtml", EPUBFixture.xhtml("<h1>Notes</h1><p>aux0 aux1 aux2 aux3 aux4</p>")),
                ("c1.xhtml", EPUBFixture.xhtml("<h1>One</h1><p>\(pre)</p><script>var s=\"<!--\";</script><p>\(mid)</p><!-- end -->")),
                ("text/two.xhtml", EPUBFixture.xhtml("<h1>Two</h1><p>\(two)</p>")),
                ("c3.xhtml", EPUBFixture.xhtml("<h1>Gamma</h1><p>\(gamma)</p>",
                                               head: "<title>Leaky Three</title><style>p{margin:0}</style>")),
            ])
    }
}

/// First (chapter, word) whose normalized text is `word`, searching `chapters` in order.
private func t10Locate(_ word: String, in chapters: [ChapterWords]) -> T10Pos? {
    for (c, chapter) in chapters.enumerated() {
        if let w = chapter.words.firstIndex(where: { PositionMigration.normalize($0) == word }) {
            return T10Pos(chapter: c, word: w)
        }
    }
    return nil
}

@MainActor
@Suite(.serialized)
struct QAT10SessionTests {
    private static let v2Key = "epub.extraction.v2.migrated"
    private static let v3Key = "epub.extraction.v3.migrated"

    private struct Env {
        let container: ModelContainer
        let book: Book
        let file: URL
        let context: ModelContext
        let era: QAT10Era
        let gamma7: T10Pos      // the saved place, in the era's own coordinates
        let pre10: T10Pos       // the bookmark, in the era's own coordinates
        let cleanup: () -> Void
    }

    private func makeEnv(_ era: QAT10Era, withPlace: Bool = true, placeWord: String = "gamma7") throws -> Env {
        PositionMigration.Marker.standard.stampIfNeeded()
        try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
        let name = "qa10-\(UUID().uuidString).epub"
        let file = URL.booksDirectory.appendingPathComponent(name)
        try ThreeEraBook.epub().write(to: file)

        let chapters: [ChapterWords]
        switch era {
        case .v1: chapters = LegacyExtraction.chapters(url: file)
        case .v2: chapters = LegacyExtractionV2.chapters(url: file)
        case .v3: chapters = try EPUBParser.parse(url: file).chapters.map(ChapterWords.init)
        }
        let gamma7 = try #require(t10Locate(placeWord, in: chapters), "\(placeWord) missing from \(era) text")
        let pre10 = try #require(t10Locate("pre10", in: chapters), "pre10 missing from \(era) text")

        let container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let book = Book(title: "Three Eras", author: "QA", storedFilename: name)
        book.addedAt = era == .v3 ? Date().addingTimeInterval(3600) : Date(timeIntervalSince1970: 0)
        context.insert(book)
        if withPlace {
            let p = ReadingProgress(book: book, chapterIndex: gamma7.chapter, wordIndex: gamma7.word)
            book.progress = p
            context.insert(p)
            let m = Bookmark(book: book, chapterIndex: pre10.chapter, wordIndex: pre10.word, label: "pre10")
            context.insert(m)
            book.bookmarks = [m]
        }
        try context.save()

        let bookID = book.id.uuidString
        if era == .v2 {
            var ids = UserDefaults.standard.stringArray(forKey: Self.v2Key) ?? []
            ids.append(bookID)
            UserDefaults.standard.set(ids, forKey: Self.v2Key)
        }
        let cleanup: () -> Void = {
            try? FileManager.default.removeItem(at: file)
            for key in [Self.v2Key, Self.v3Key] {
                let ids = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { $0 != bookID }
                UserDefaults.standard.set(ids, forKey: key)
            }
        }
        return Env(container: container, book: book, file: file, context: context, era: era,
                   gamma7: gamma7, pre10: pre10, cleanup: cleanup)
    }

    private func saved(_ env: Env) throws -> (progress: T10Pos?, marks: [String: T10Pos]) {
        let fresh = ModelContext(env.container)   // a FRESH context: what the next launch reads
        let book = try #require(try fresh.fetch(FetchDescriptor<Book>()).first { $0.id == env.book.id })
        return (book.progress.map { T10Pos(chapter: $0.chapterIndex, word: $0.wordIndex) },
                Dictionary(uniqueKeysWithValues: book.bookmarks.map { ($0.label, T10Pos(chapter: $0.chapterIndex, word: $0.wordIndex)) }))
    }

    private func session(_ env: Env, readOnly: Bool = false) -> ReadingSession {
        ReadingSession(book: env.book, context: env.context,
                       library: LibraryStore(access: LibraryWriteAccess(isReadOnly: readOnly)))
    }

    // The fixture must actually make the three extractors disagree; otherwise every other test here
    // proves nothing about routing.
    @Test func fixtureMakesTheThreeEraCoordinatesDifferent() throws {
        let envs = try QAT10Era.allCases.map { try makeEnv($0) }
        defer { envs.forEach { $0.cleanup() } }
        let places = envs.map(\.gamma7)
        #expect(places[2] == T10Pos(chapter: 2, word: 8))
        #expect(places[0] != places[2])
        #expect(places[1] != places[2])
        #expect(places[0] != places[1])
    }

    // The core guarantee. v1 -> v3, v2 -> v3 and a fresh v3 book each end on the word "gamma7" at the
    // v3 coordinates (chapter 2, word 8), the bookmark on "pre10" at (0, 11), through a fresh context.
    // Red if migrationSource is always .v1 or always .v2, or v3 books are migrated at all.
    @Test(arguments: QAT10Era.allCases)
    func everyEraLandsOnTheSameWord(era: QAT10Era) async throws {
        let env = try makeEnv(era)
        defer { env.cleanup() }
        let s = session(env)

        await s.load()

        #expect(s.loadError == nil)
        #expect(s.chapterIndex == 2)
        #expect(s.highlightedTokenIndex == 8)
        let after = try saved(env)
        #expect(after.progress == T10Pos(chapter: 2, word: 8))
        #expect(after.marks.count == 1)
        #expect(after.marks["pre10"] == T10Pos(chapter: 0, word: 11))
        #expect(s.document?.chapters[2].words[8].text == "gamma7")
        #expect(s.document?.chapters[0].words[11].text == "pre10")
        #expect(!PositionMigration.Marker.standard.needsMigration(bookID: env.book.id, addedAt: env.book.addedAt))
    }

    // v2 -> v3 on places away from the book start. The fixture's linear="no" notes chapter exists in v1
    // text only, so v1 and v2 chapter indexes differ: a v2 place read through the v1 map lands on the
    // wrong word. Red if v2 books are routed through the v1 map or not migrated; a (0,0)-only check
    // cannot see that. (mid/two words are absent from v2 text itself, so not usable as v2 places.)
    @Test(arguments: ["pre3", "pre19", "gamma20", "gamma29"])
    func aV2PlaceMidBookLandsOnTheSameWordInV3(word: String) async throws {
        let env = try makeEnv(.v2, placeWord: word)
        defer { env.cleanup() }
        let v3 = try EPUBParser.parse(url: env.file).chapters.map(ChapterWords.init)
        let expected = try #require(t10Locate(word, in: v3))

        let s = session(env)
        await s.load()

        #expect(s.loadError == nil)
        #expect(s.document?.chapters[expected.chapter].words[expected.word].text == word)
        #expect(try saved(env).progress == expected)
    }

    // No book migrates twice: after the first load the reader saves a v3-coordinate place; two more
    // loads must leave it exactly there, from a v1 start and from a v2 start.
    @Test(arguments: [QAT10Era.v1, QAT10Era.v2])
    func aMigratedBookIsNeverMigratedAgain(era: QAT10Era) async throws {
        let env = try makeEnv(era)
        defer { env.cleanup() }
        await session(env).load()
        #expect(try saved(env).progress == T10Pos(chapter: 2, word: 8))

        let progress = try #require(env.book.progress)
        progress.chapterIndex = 1
        progress.wordIndex = 3
        let mark = try #require(env.book.bookmarks.first)
        mark.chapterIndex = 1
        mark.wordIndex = 4
        try env.context.save()
        await session(env).load()
        await session(env).load()

        let after = try saved(env)
        #expect(after.progress == T10Pos(chapter: 1, word: 3))
        #expect(after.marks["pre10"] == T10Pos(chapter: 1, word: 4))
        #expect(after.marks.count == 1)
    }

    // Read-only mode skips migration entirely: nothing is written and nothing is marked, so a later
    // writable open still migrates from the untouched legacy coordinates.
    @Test(arguments: [QAT10Era.v1, QAT10Era.v2])
    func readOnlyOpenWritesNothingAndALaterWritableOpenMigrates(era: QAT10Era) async throws {
        let env = try makeEnv(era)
        defer { env.cleanup() }
        let legacyPlace = env.gamma7
        let legacyMark = env.pre10

        await session(env, readOnly: true).load()

        let during = try saved(env)
        #expect(during.progress == legacyPlace)
        #expect(during.marks["pre10"] == legacyMark)
        #expect(PositionMigration.Marker.standard.needsMigration(bookID: env.book.id, addedAt: env.book.addedAt))
        #expect(env.book.chapterCount == 0)       // read-only does not write chapterCount either
        #expect(env.book.lastOpenedAt == nil)

        let s = session(env)
        await s.load()
        let after = try saved(env)
        #expect(after.progress == T10Pos(chapter: 2, word: 8))
        #expect(after.marks["pre10"] == T10Pos(chapter: 0, word: 11))
        #expect(!PositionMigration.Marker.standard.needsMigration(bookID: env.book.id, addedAt: env.book.addedAt))
        #expect(env.book.chapterCount == 3)
    }

    // Empty: an old book with nothing saved is marked migrated whichever era it is from, so a later
    // new-coordinate save is never re-mapped.
    @Test(arguments: [QAT10Era.v1, QAT10Era.v2])
    func aBookWithNothingSavedIsMarkedMigrated(era: QAT10Era) async throws {
        let env = try makeEnv(era, withPlace: false)
        defer { env.cleanup() }
        #expect(PositionMigration.Marker.standard.needsMigration(bookID: env.book.id, addedAt: env.book.addedAt))

        await session(env).load()

        #expect(!PositionMigration.Marker.standard.needsMigration(bookID: env.book.id, addedAt: env.book.addedAt))
        #expect(try saved(env).marks.isEmpty)
    }

    // A file that cannot be parsed reports the error, leaves the saved places exactly as they were and
    // does NOT mark the book migrated (the next open must still be able to try).
    @Test(arguments: [QAT10Era.v1, QAT10Era.v2])
    func aBrokenFileDoesNotMarkOrMovePlaces(era: QAT10Era) async throws {
        let env = try makeEnv(era)
        defer { env.cleanup() }
        let before = try saved(env)
        try Data("not a zip".utf8).write(to: env.file)

        let s = session(env)
        await s.load()

        #expect(s.loadError != nil)
        let after = try saved(env)
        #expect(after.progress == before.progress)
        #expect(after.marks == before.marks)
        #expect(PositionMigration.Marker.standard.needsMigration(bookID: env.book.id, addedAt: env.book.addedAt))
    }
}

// MARK: - F. The seven real books (read-only), v1 -> v3 and v2 -> v3

struct QAT10RealBooksTests {
    private static func books() -> [URL] {
        let home = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"] ?? NSHomeDirectory()
        let dir = URL(fileURLWithPath: home).appendingPathComponent("Documents/Development/Playwrite/the-second-time/final/epub")
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "epub" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // Every sampled saved place (every 5th word of every chapter) lands on the same word, or on a
    // chapter that v3 no longer has / a head word the v1 extractor leaked. Anything else is WRONG.
    @Test(.enabled(if: !QAT10RealBooksTests.books().isEmpty, "real books not present on this machine"),
          arguments: ["v1", "v2"])
    func everySampledPlaceKeepsItsWord(from version: String) throws {
        let all = Self.books()
        #expect(all.count == 7)
        var total = 0
        for url in all {
            let legacy = version == "v1" ? LegacyExtraction.chapters(url: url) : LegacyExtractionV2.chapters(url: url)
            let new = try EPUBParser.parse(url: url).chapters.map(ChapterWords.init)
            #expect(!new.isEmpty, "\(url.lastPathComponent)")
            let newSources = Set(new.map(\.sourceID))
            var checked = 0, same = 0, headWord = 0, dropped = 0, wrong = 0
            for (c, chapter) in legacy.enumerated() {
                for w in stride(from: 0, to: chapter.words.count, by: 5) {
                    let moved = PositionMigration.map(T10Pos(chapter: c, word: w), legacy: legacy, new: new)
                    checked += 1
                    let landed = new.indices.contains(moved.chapter) && new[moved.chapter].words.indices.contains(moved.word)
                    if landed, PositionMigration.normalize(new[moved.chapter].words[moved.word]) == PositionMigration.normalize(chapter.words[w]) {
                        same += 1
                    } else if !newSources.contains(chapter.sourceID) {
                        dropped += 1
                    } else if landed, new[moved.chapter].sourceID == chapter.sourceID, w < 25 {
                        headWord += 1
                    } else {
                        wrong += 1
                        if wrong <= 3 { print("QAT10-WRONG \(version) \(url.lastPathComponent) legacy(\(c),\(w))='\(chapter.words[w])' -> \(moved)") }
                    }
                }
            }
            total += checked
            print("QAT10-REAL \(version) \(url.lastPathComponent): legacy \(legacy.count)ch new \(new.count)ch sampled \(checked) same \(same) headWord \(headWord) dropped \(dropped) WRONG \(wrong)")
            #expect(checked > 0)
            #expect(wrong == 0, "\(version) \(url.lastPathComponent): \(wrong) of \(checked) places moved to a different word")
        }
        #expect(total > 1000)
    }
}
