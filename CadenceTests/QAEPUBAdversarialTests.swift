import Foundation
import SwiftData
import Testing
@testable import Cadence

// Adversarial QA of TASK-007 (EPUB text extraction + saved-position migration), written blind from
// the ticket's acceptance criteria. Expected values are literals. Each test names the AC (OC) it
// guards and the change that would turn it red.

private typealias QPos = PositionMigration.Position

private let xhtmlType = "application/xhtml+xml"

private func manifestItem(_ id: String, _ href: String, type: String = xhtmlType, props: String? = nil) -> String {
    let p = props.map { " properties=\"\($0)\"" } ?? ""
    return "<item id=\"\(id)\" href=\"\(href)\" media-type=\"\(type)\"\(p)/>"
}

/// A one-chapter EPUB around raw bytes.
private func singleChapter(_ body: Data, href: String = "c1.xhtml") -> Data {
    EPUBFixture.epub(manifest: manifestItem("c1", href), spine: #"<itemref idref="c1"/>"#, files: [(href, body)])
}

private func chapter(html body: String, head: String = "") throws -> Chapter {
    let doc = try EPUBFixture.parse(singleChapter(EPUBFixture.xhtml(body, head: head)))
    return try #require(doc.chapters.first)
}

private func text(_ html: String) -> String {
    HTMLText.extract(from: html).trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - AC1: blocks never reach the text; the title is the real first heading

struct QAHeadAndBlockTests {
    // OC AC1. Red if removeNonContent loses the dotall flag (multi-line head/style/script/title leak).
    @Test func multiLineHeadStyleScriptAndTitleNeverReachTheText() throws {
        // given a head with a multi-line title, style and script, and a body with one heading
        let head = "<title>\n  Secret\n  Title\n</title>\n<style>\n  p { color: red; }\n  .x { margin: 0 }\n</style>\n<script>\n  var leak = 1;\n</script>"
        // when parsed
        let c = try chapter(html: "<h1>Real Heading</h1><p>Hello world.</p>", head: head)
        // then only body text is displayed, and the title is the heading
        #expect(c.plainText == "Real Heading\n\nHello world.")
        #expect(c.title == "Real Heading")
        #expect(c.words.map(\.text) == ["Real", "Heading", "Hello", "world"])
    }

    // OC AC1. Red if tag matching is case-sensitive.
    @Test func upperCaseTagsAreRemovedToo() throws {
        let c = try chapter(html: "<H1>Up</H1><P>Body</P>", head: "<STYLE>\n.a { }\n</STYLE><TITLE>Leak</TITLE>")
        #expect(c.plainText == "Up\n\nBody")
        #expect(c.title == "Up")
    }

    // OC AC1. Red if a style/script open tag with attributes and newlines is not removed.
    @Test func styleAndScriptOpenTagsWithAttributesAreRemoved() {
        let html = "<style type=\"text/css\"\n media=\"all\">\n.a { }\n</style><script type=\"text/javascript\">\nvar x;\n</script><p>Kept</p>"
        #expect(text(html) == "Kept")
    }

    // OC AC1. A comment holding a closing tag must not end a real block early or leak.
    @Test func commentHoldingCloseStyleDoesNotLeakOrEatText() {
        let html = "<!-- </style> --><style>\n.a { }\n</style><p>Visible</p>"
        #expect(text(html) == "Visible")
    }

    // OC AC1. Red if comments are not removed.
    @Test func commentTextNeverReachesTheText() {
        #expect(text("<p>One</p><!-- hidden\nacross lines --><p>Two</p>") == "One\n\nTwo")
    }

    // OC AC1. A script that mentions "<!--" in a string must not swallow body paragraphs up to the
    // next real comment end.
    @Test func openCommentMarkerInsideScriptDoesNotSwallowTheBody() {
        let html = "<script>var s = \"<!--\";</script><p>Alpha</p><p>Beta</p><!-- real comment -->"
        // DEFECT QA-1 (Minor, contrived): comments are cut before scripts, so the "<!--" inside the script
        // pairs with the next real "-->" and everything between, the body text, is deleted. Turns red
        // (known issue no longer recorded) the day removeNonContent cuts script/style before comments.
        withKnownIssue("QA-1 comment marker inside a script swallows the body") {
            #expect(text(html) == "Alpha\n\nBeta")
        }
    }

    // OC AC1. A '>' inside a quoted attribute is legal HTML; the tag must be removed whole.
    @Test func greaterThanInsideAnAttributeDoesNotLeak() {
        // DEFECT QA-2 (Minor, rare): "<[^>]+>" ends the tag at the '>' inside the quoted attribute, so
        // 'b">' leaks into the text. Pre-existing in the legacy extractor, not a regression.
        withKnownIssue("QA-2 '>' inside a quoted attribute leaks tag remnants") {
            #expect(text("<p><a title=\"a>b\">link</a> text</p>") == "link text")
        }
    }

    // OC AC1. CDATA in an XHTML body carries its text verbatim and must not leak markup.
    @Test func cdataInBodyKeepsItsTextWithoutMarkup() {
        let out = text("<p>a <![CDATA[x > y]]> b</p>")
        #expect(!out.contains("CDATA"))
        // DEFECT QA-3 (Minor, contrived): the CDATA section is not understood; the tag regex stops at the
        // first '>' inside it and the CDATA text is lost ("a y]]> b"). Real XHTML books rarely put
        // CDATA in the body (it is for script/style, which are cut whole).
        withKnownIssue("QA-3 CDATA in the body leaks 'y]]>' and loses the text") {
            #expect(out == "a x > y b")
        }
    }

    // OC AC1. Title = real first heading, for every heading level the HTML allows.
    @Test(arguments: [("h1", "One"), ("h2", "Two"), ("h3", "Three")])
    func headingOfAnyLevelBecomesTheTitle(tag: String, name: String) throws {
        let c = try chapter(html: "<\(tag)>\(name)</\(tag)><p>body words</p>", head: "<title>Leaky Book Title</title>")
        #expect(c.title == name)
        #expect(!c.plainText.contains("Leaky"))
    }

    // OC AC1. DEFECT QA-4 (Minor, uncommon): only h1-h3 are title candidates, so a chapter whose first
    // heading is h4-h6 gets the head <title> (usually the BOOK title) as its chapter title in the
    // contents list. The text itself is still clean.
    @Test(arguments: [("h4", "Four"), ("h5", "Five"), ("h6", "Six")])
    func deepHeadingBecomesTheTitle(tag: String, name: String) throws {
        let c = try chapter(html: "<\(tag)>\(name)</\(tag)><p>body words</p>", head: "<title>Leaky Book Title</title>")
        #expect(!c.plainText.contains("Leaky"))
        withKnownIssue("QA-4 h4-h6 heading is ignored for the title") {
            #expect(c.title == name)
        }
    }

    // OC AC1. The FIRST heading wins, not the highest-ranked tag later in the chapter.
    @Test func earlierLowerRankHeadingBeatsLaterH1() throws {
        let c = try chapter(html: "<h2>Part Opener</h2><p>x</p><h1>Chapter Name</h1><p>y</p>")
        // DEFECT QA-5 (Minor, rare): the code ranks h1 over h2 over h3 anywhere in the chapter instead of
        // taking the first heading in document order, so a Part opener h2 before the chapter h1 loses.
        // AC1 says "the real first heading"; DEV-NOTES says "first real heading in the body".
        withKnownIssue("QA-5 later h1 outranks earlier h2") {
            #expect(c.title == "Part Opener")
        }
        #expect(c.title == "Chapter Name") // pins today's behavior so a silent change is noticed
    }

    // OC AC1. Nested spans inside a heading are joined into one title with the author's spacing.
    @Test func headingWithNestedSpansReadsAsOneTitle() throws {
        let c = try chapter(html: "<h1><span class=\"n\">Chapter</span> <span class=\"t\">One</span></h1><p>body</p>")
        #expect(c.title == "Chapter One")
        let glued = try chapter(html: "<h1><span>C</span>hapter</h1><p>body</p>")
        #expect(glued.title == "Chapter")
    }

    // OC AC1. An empty leading heading is skipped for the first non-empty one.
    @Test func emptyHeadingIsSkipped() throws {
        let c = try chapter(html: "<h1>  </h1><h1>Actual</h1><p>body</p>")
        #expect(c.title == "Actual")
    }

    // OC AC1 (boundary). With no heading the head <title> is not displayed.
    @Test func noHeadingFallsBackWithoutShowingTheHeadTitle() throws {
        let c = try chapter(html: "<p>Just prose here.</p>")
        #expect(c.plainText == "Just prose here.")
        #expect(c.title == "Chapter 1")
    }
}

// MARK: - AC2: entities

struct QAEntityTests {
    // OC AC2. Red if the decoder re-scans its own output (double decode).
    @Test func ampersandLtDecodesExactlyOnce() {
        #expect(text("<p>&amp;lt;</p>") == "&lt;")
        #expect(text("<p>&amp;amp;amp;</p>") == "&amp;amp;")
        #expect(text("<p>&amp;#65;</p>") == "&#65;")
        #expect(text("<p>&amp;quot;x&amp;quot;</p>") == "&quot;x&quot;")
    }

    // OC AC2. Deterministic over 100 runs.
    @Test func decodingIsIdenticalOverOneHundredRuns() {
        let outputs = Set((0..<100).map { _ in text("<p>&amp;lt; &amp;gt; &lt;i&gt; &amp;amp; &quot;q&quot;</p>") })
        #expect(outputs == ["&lt; &gt; <i> &amp; \"q\""])
    }

    // OC AC2. Named entities well beyond the old 14.
    @Test func namedEntitiesBeyondTheOldTableDecode() {
        let cases: [(String, String)] = [
            ("&eacute;", "é"), ("&Aacute;", "Á"), ("&mdash;", "\u{2014}"), ("&ndash;", "\u{2013}"),
            ("&hellip;", "\u{2026}"), ("&rsquo;", "\u{2019}"), ("&ldquo;", "\u{201C}"), ("&copy;", "\u{A9}"),
            ("&hearts;", "\u{2665}"), ("&euro;", "\u{20AC}"), ("&szlig;", "\u{DF}"), ("&alpha;", "\u{3B1}"),
            ("&NotEqualTilde;", "\u{2242}\u{338}"), ("&fjlig;", "fj"), ("&apos;", "'"),
        ]
        for (entity, expected) in cases {
            #expect(text("<p>[\(entity)]</p>") == "[\(expected)]", "entity \(entity)")
        }
    }

    // OC AC2. Numeric references, decimal and hex, either case of x, astral, and the cp1252 C1 range.
    @Test func numericReferencesDecode() {
        let cases: [(String, String)] = [
            ("&#65;", "A"), ("&#x41;", "A"), ("&#X41;", "A"), ("&#128512;", "\u{1F600}"), ("&#x1F600;", "\u{1F600}"),
            ("&#150;", "\u{2013}"), ("&#147;", "\u{201C}"), ("&#233;", "é"),
        ]
        for (entity, expected) in cases {
            #expect(text("<p>[\(entity)]</p>") == "[\(expected)]", "reference \(entity)")
        }
    }

    // OC AC2 (negative). Malformed references stay literal and never swallow neighbouring text.
    @Test func malformedReferencesStayLiteral() {
        let cases = ["&foo;", "&#xZZ;", "&#;", "&;", "&#x;", "&#0;", "&#xD800;", "&#x110000;", "&#99999999999999999999;"]
        for raw in cases {
            #expect(text("<p>a \(raw) b</p>") == "a \(raw) b", "malformed \(raw)")
        }
        #expect(text("<p>AT&T and Q & A</p>") == "AT&T and Q & A")
        #expect(text("<p>trailing &</p>") == "trailing &")
    }

    // OC AC2. A decoded "&lt;" is text, never a tag to strip afterwards.
    @Test func decodedAngleBracketsAreNotTreatedAsTags() {
        #expect(text("<p>1 &lt; 2 &lt;b&gt;bold&lt;/b&gt;</p>") == "1 < 2 <b>bold</b>")
    }
}

// MARK: - AC3: hrefs

struct QAHrefTests {
    private func parse(opf: String = "content.opf", href: String, file: String) throws -> EPUBDocument {
        let dir = (opf as NSString).deletingLastPathComponent
        let second = dir.isEmpty ? "second.xhtml" : "\(dir)/second.xhtml"
        let epub = EPUBFixture.epub(opfPath: opf, manifest: manifestItem("c1", href) + manifestItem("c2", "second.xhtml"),
                                    spine: #"<itemref idref="c1"/><itemref idref="c2"/>"#,
                                    files: [(file, EPUBFixture.xhtml("<h1>First</h1><p>one</p>")),
                                            (second, EPUBFixture.xhtml("<h1>Second</h1><p>two</p>"))])
        return try EPUBFixture.parse(epub)
    }

    // OC AC3. Red if %20 is not decoded: chapter 1 would be dropped, leaving ["Second"].
    @Test func percentEncodedSpaceResolves() throws {
        let doc = try parse(href: "My%20Chapter.xhtml", file: "My Chapter.xhtml")
        #expect(doc.chapters.map(\.title) == ["First", "Second"])
    }

    // OC AC3. UTF-8 percent encoding.
    @Test func utf8PercentEncodingResolves() throws {
        let doc = try parse(href: "caf%C3%A9.xhtml", file: "café.xhtml")
        #expect(doc.chapters.map(\.title) == ["First", "Second"])
    }

    // OC AC3. Red if the fragment is not cut.
    @Test func fragmentIsStripped() throws {
        let doc = try parse(href: "c1.xhtml#sec2", file: "c1.xhtml")
        #expect(doc.chapters.map(\.title) == ["First", "Second"])
    }

    // OC AC3. Fragment is cut BEFORE decoding, so an encoded '#' in a file name survives.
    @Test func encodedHashInAFileNameIsNotAFragment() throws {
        let doc = try parse(href: "Part%231.xhtml", file: "Part#1.xhtml")
        #expect(doc.chapters.map(\.title) == ["First", "Second"])
    }

    // OC AC3. OPF in a subdirectory, href climbing out of it.
    @Test func dotDotFromAnOPFInASubdirectoryResolves() throws {
        let doc = try parse(opf: "OEBPS/content.opf", href: "../Text/c1.xhtml", file: "Text/c1.xhtml")
        #expect(doc.chapters.map(\.title) == ["First", "Second"])
    }

    // OC AC3. "./" and "x/.." segments fold away.
    @Test func dotAndSubdirectorySegmentsNormalize() throws {
        let doc = try parse(opf: "OEBPS/content.opf", href: "./Text/../c1.xhtml", file: "OEBPS/c1.xhtml")
        #expect(doc.chapters.map(\.title) == ["First", "Second"])
    }

    // OC AC3. An invalid percent sequence falls back to the raw name.
    @Test func invalidPercentSequenceFallsBackToTheRawName() throws {
        let doc = try parse(href: "50%.xhtml", file: "50%.xhtml")
        #expect(doc.chapters.map(\.title) == ["First", "Second"])
    }

    // OC AC3 (security boundary). A '..' above the zip root neither crashes nor reads outside the
    // archive: the other chapter still loads and the count is exact.
    @Test func dotDotAboveTheRootStaysInsideTheArchive() throws {
        let epub = EPUBFixture.epub(
            manifest: manifestItem("a", "../../../etc/passwd") + manifestItem("b", "ok.xhtml"),
            spine: #"<itemref idref="a"/><itemref idref="b"/>"#,
            files: [("ok.xhtml", EPUBFixture.xhtml("<h1>Fine</h1><p>safe text</p>"))])
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.chapters.map(\.title) == ["Fine"])
        #expect(doc.chapters.map(\.plainText) == ["Fine\n\nsafe text"])
    }

    // OC AC3. A scheme href (remote resource) is not resolved against the zip.
    @Test func remoteHrefIsIgnored() throws {
        let epub = EPUBFixture.epub(
            manifest: manifestItem("a", "https://example.com/c.xhtml") + manifestItem("b", "ok.xhtml"),
            spine: #"<itemref idref="a"/><itemref idref="b"/>"#,
            files: [("ok.xhtml", EPUBFixture.xhtml("<h1>Fine</h1><p>safe text</p>"))])
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.chapters.map(\.title) == ["Fine"])
    }

    // OC AC3 (observation beyond the AC wording): an href whose case differs from the zip entry.
    // Windows-authored EPUBs carry such mismatches and mainstream readers resolve them.
    @Test func caseMismatchedHrefStillFindsTheChapter() throws {
        let doc = try parse(href: "Chapter1.xhtml", file: "chapter1.xhtml")
        // DEFECT QA-6 (Minor, real-world but uncommon): zip lookup is case-sensitive, so the chapter is
        // silently dropped (AC3 "no chapter silently dropped"). Mainstream readers resolve the mismatch.
        withKnownIssue("QA-6 case-mismatched href drops the chapter") {
            #expect(doc.chapters.map(\.title) == ["First", "Second"])
        }
        #expect(doc.chapters.map(\.title) == ["Second"])
    }

    // OC AC3. A '?query' on a manifest href names no different archive entry.
    @Test func queryOnAnHrefIsIgnored() throws {
        let doc = try parse(href: "c1.xhtml?v=2", file: "c1.xhtml")
        withKnownIssue("QA-7 '?query' is not cut from an href") {
            #expect(doc.chapters.map(\.title) == ["First", "Second"])
        }
    }

    // OC AC3. Cover href is decoded the same way.
    @Test func percentEncodedCoverHrefResolves() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        let epub = EPUBFixture.epub(
            manifest: manifestItem("c1", "c1.xhtml") + manifestItem("cv", "images/my%20cover.png", type: "image/png", props: "cover-image"),
            spine: #"<itemref idref="c1"/>"#,
            files: [("c1.xhtml", EPUBFixture.xhtml("<p>x</p>")), ("images/my cover.png", png)])
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.coverImageData == png)
    }
}

// MARK: - AC4: cover

struct QACoverTests {
    private let a = Data([0xFF, 0xD8, 0xFF, 1])
    private let b = Data([0xFF, 0xD8, 0xFF, 2])
    private let c = Data([0xFF, 0xD8, 0xFF, 3])

    private func cover(manifest: String, meta: String = "", files: [(String, Data)]) throws -> Data? {
        let epub = EPUBFixture.epub(metadata: "<dc:title>T</dc:title>\(meta)",
                                    manifest: manifestItem("c1", "c1.xhtml") + manifest,
                                    spine: #"<itemref idref="c1"/>"#,
                                    files: [("c1.xhtml", EPUBFixture.xhtml("<p>hello</p>"))] + files)
        return try EPUBFixture.parse(epub).coverImageData
    }

    // OC AC4. EPUB3 properties="cover-image" beats an earlier image whose id/href merely says "cover".
    @Test func epub3CoverImagePropertyWins() throws {
        let data = try cover(manifest: manifestItem("coverart", "img/coverart.jpg", type: "image/jpeg")
                             + manifestItem("real", "img/real.jpg", type: "image/jpeg", props: "cover-image"),
                             files: [("img/coverart.jpg", a), ("img/real.jpg", b)])
        #expect(data == b)
    }

    // OC AC4. properties is a token list.
    @Test func coverImageTokenAmongOthersIsFound() throws {
        let data = try cover(manifest: manifestItem("first", "img/first.jpg", type: "image/jpeg")
                             + manifestItem("real", "img/real.jpg", type: "image/jpeg", props: "svg cover-image remote-resources"),
                             files: [("img/first.jpg", a), ("img/real.jpg", b)])
        #expect(data == b)
    }

    // OC AC4 (negative). A meta cover pointing at the cover XHTML page is never image data.
    @Test func metaCoverPointingAtXHTMLIsNotUsedAsImage() throws {
        let page = Data("<html><body><img src=\"img/real.jpg\"/></body></html>".utf8)
        let data = try cover(manifest: manifestItem("cover-page", "cover.xhtml") + manifestItem("img1", "img/real.jpg", type: "image/jpeg"),
                             meta: #"<meta name="cover" content="cover-page"/>"#,
                             files: [("cover.xhtml", page), ("img/real.jpg", b)])
        #expect(data == b)
        #expect(data != page)
    }

    // OC AC4 (negative). XHTML cover meta and no image anywhere: no cover at all.
    @Test func metaCoverToXHTMLWithNoImageGivesNoCover() throws {
        let data = try cover(manifest: manifestItem("cover-page", "cover.xhtml"),
                             meta: #"<meta name="cover" content="cover-page"/>"#,
                             files: [("cover.xhtml", Data("<html/>".utf8))])
        #expect(data == nil)
    }

    // OC AC4 (negative). No cover of any kind.
    @Test func noCoverIsNil() throws {
        #expect(try cover(manifest: "", files: []) == nil)
    }

    // OC AC4. A meta cover that is an image is honoured over the "any image" fallback.
    @Test func metaCoverImageIsHonoured() throws {
        let data = try cover(manifest: manifestItem("a", "img/a.jpg", type: "image/jpeg") + manifestItem("pic", "img/b.jpg", type: "image/jpeg"),
                             meta: #"<meta name="cover" content="pic"/>"#,
                             files: [("img/a.jpg", a), ("img/b.jpg", b)])
        #expect(data == b)
    }

    // OC AC4 (determinism). With several equally plausible images the manifest order decides, every time.
    @Test func severalCandidateImagesPickTheFirstInManifestOrderEveryTime() throws {
        for _ in 0..<30 {
            let data = try cover(manifest: manifestItem("zz", "img/zz.jpg", type: "image/jpeg")
                                 + manifestItem("mm", "img/mm.jpg", type: "image/jpeg")
                                 + manifestItem("aa", "img/aa.jpg", type: "image/jpeg"),
                                 files: [("img/zz.jpg", a), ("img/mm.jpg", b), ("img/aa.jpg", c)])
            #expect(data == a)
        }
    }

    // OC AC4. An image named "cover" beats other images that merely come first.
    @Test func imageNamedCoverBeatsEarlierPlainImages() throws {
        let data = try cover(manifest: manifestItem("p1", "img/p1.jpg", type: "image/jpeg") + manifestItem("front", "img/cover.jpg", type: "image/jpeg"),
                             files: [("img/p1.jpg", a), ("img/cover.jpg", b)])
        #expect(data == b)
    }

    // OC AC4 (boundary). A cover item whose file is missing falls through to the next image.
    @Test func missingCoverFileFallsThrough() throws {
        let data = try cover(manifest: manifestItem("gone", "img/gone.jpg", type: "image/jpeg", props: "cover-image")
                             + manifestItem("ok", "img/ok.jpg", type: "image/jpeg"),
                             files: [("img/ok.jpg", b)])
        #expect(data == b)
    }
}

// MARK: - AC5: metadata, spine, encodings

struct QAMetadataSpineEncodingTests {
    // OC AC5. Blank (whitespace-only) title and empty author use the fallbacks.
    @Test func blankTitleAndAuthorUseTheFallbacks() throws {
        let epub = EPUBFixture.epub(metadata: "<dc:title>   \n </dc:title><dc:creator></dc:creator>",
                                    manifest: manifestItem("c1", "c1.xhtml"), spine: #"<itemref idref="c1"/>"#,
                                    files: [("c1.xhtml", EPUBFixture.xhtml("<p>x</p>"))])
        let doc = try EPUBFixture.parse(epub, fileName: "Fallback Name")
        #expect(doc.title == "Fallback Name")
        #expect(doc.author == "Unknown Author")
    }

    // OC AC5 (negative control). Real metadata is trimmed and kept.
    @Test func realTitleAndAuthorAreKept() throws {
        let epub = EPUBFixture.epub(metadata: "<dc:title> Real &amp; True </dc:title><dc:creator>Jane Doe</dc:creator>",
                                    manifest: manifestItem("c1", "c1.xhtml"), spine: #"<itemref idref="c1"/>"#,
                                    files: [("c1.xhtml", EPUBFixture.xhtml("<p>x</p>"))])
        let doc = try EPUBFixture.parse(epub, fileName: "file")
        #expect(doc.title == "Real & True")
        #expect(doc.author == "Jane Doe")
    }

    // OC AC5. Fallback chapter numbers count the chapters actually kept.
    @Test func fallbackNumbersCountKeptChaptersOnly() throws {
        let epub = EPUBFixture.epub(
            manifest: ["c1", "c2", "c3", "c4"].map { manifestItem($0, "\($0).xhtml") }.joined(),
            spine: ["c1", "c2", "c3", "c4"].map { "<itemref idref=\"\($0)\"/>" }.joined(),
            files: [("c1.xhtml", EPUBFixture.xhtml("<h1>Intro</h1><p>a</p>")),
                    ("c2.xhtml", EPUBFixture.xhtml("<img src=\"p.png\"/>")),
                    ("c3.xhtml", EPUBFixture.xhtml("<p>prose three</p>")),
                    ("c4.xhtml", EPUBFixture.xhtml("<p>prose four</p>"))])
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.chapters.map(\.title) == ["Intro", "Chapter 2", "Chapter 3"])
        #expect(doc.chapters.map(\.sourceID) == ["c1", "c3", "c4"])
    }

    // OC AC5. linear="no" (any case) is skipped; "yes", empty and absent are kept.
    @Test func nonLinearSpineItemsAreSkipped() throws {
        let ids = ["a", "b", "c", "d", "e"]
        let epub = EPUBFixture.epub(
            manifest: ids.map { manifestItem($0, "\($0).xhtml") }.joined(),
            spine: #"<itemref idref="a"/><itemref idref="b" linear="no"/><itemref idref="c" linear="NO"/><itemref idref="d" linear="yes"/><itemref idref="e" linear=""/>"#,
            files: ids.map { ("\($0).xhtml", EPUBFixture.xhtml("<h1>H\($0)</h1><p>t</p>")) })
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.chapters.map(\.sourceID) == ["a", "d", "e"])
    }

    private func decoded(_ bytes: Data) throws -> String {
        let doc = try EPUBFixture.parse(singleChapter(bytes))
        return try #require(doc.chapters.first).plainText
    }

    // OC AC5. UTF-16 LE and BE with a BOM.
    @Test func utf16WithBOMIsDecoded() throws {
        let html = "<html><body><p>Café — ok “x”</p></body></html>"
        let le = Data([0xFF, 0xFE]) + html.data(using: .utf16LittleEndian)!
        let be = Data([0xFE, 0xFF]) + html.data(using: .utf16BigEndian)!
        #expect(try decoded(le) == "Café — ok “x”")
        #expect(try decoded(be) == "Café — ok “x”")
    }

    // OC AC5. UTF-16 without a BOM.
    @Test func utf16WithoutBOMIsDecoded() throws {
        let html = "<html><body><p>Plain ünï</p></body></html>"
        #expect(try decoded(html.data(using: .utf16LittleEndian)!) == "Plain ünï")
        #expect(try decoded(html.data(using: .utf16BigEndian)!) == "Plain ünï")
    }

    // OC AC5. UTF-8 with a BOM leaves no U+FEFF in the text.
    @Test func utf8BOMIsStripped() throws {
        let data = Data([0xEF, 0xBB, 0xBF]) + Data("<html><body><p>Hi ✓</p></body></html>".utf8)
        let out = try decoded(data)
        #expect(out == "Hi ✓")
        #expect(!out.unicodeScalars.contains("\u{FEFF}"))
    }

    // OC AC5. An XML-declared single-byte encoding is honoured (windows-1251 Cyrillic).
    @Test func declaredWindows1251IsHonoured() throws {
        var data = Data(#"<?xml version="1.0" encoding="windows-1251"?><html><body><p>"#.utf8)
        data.append(contentsOf: [0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2])
        data.append(Data("</p></body></html>".utf8))
        #expect(try decoded(data) == "Привет")
    }

    // OC AC5. Declared windows-1252: 0x93/0x94 are curly quotes, 0xE9 is e-acute.
    @Test func declaredWindows1252IsHonoured() throws {
        var data = Data(#"<?xml version="1.0" encoding="windows-1252"?><html><body><p>"#.utf8)
        data.append(contentsOf: [0x93, 0x43, 0x61, 0x66, 0xE9, 0x94])
        data.append(Data("</p></body></html>".utf8))
        #expect(try decoded(data) == "“Café”")
    }

    // OC AC5. Declared ISO-8859-7: byte E1 is a Greek alpha, not a-acute.
    @Test func declaredGreekEncodingIsHonoured() throws {
        var data = Data(#"<?xml version="1.0" encoding="ISO-8859-7"?><html><body><p>"#.utf8)
        data.append(0xE1)
        data.append(Data("</p></body></html>".utf8))
        #expect(try decoded(data) == "α")
    }

    // OC AC5. HTML-style <meta charset> declaration.
    @Test func metaCharsetDeclarationIsHonoured() throws {
        var data = Data(#"<html><head><meta charset="windows-1251"/></head><body><p>"#.utf8)
        data.append(contentsOf: [0xCF, 0xF0, 0xE8])
        data.append(Data("</p></body></html>".utf8))
        #expect(try decoded(data) == "При")
    }

    // OC AC5. Undeclared Latin-1/cp1252 bytes (invalid UTF-8) still read as text, smart quotes included.
    @Test func undeclaredSingleByteTextIsRescued() throws {
        var data = Data("<html><body><p>".utf8)
        data.append(contentsOf: [0x43, 0x61, 0x66, 0xE9, 0x20, 0x93, 0x48, 0x69, 0x94])
        data.append(Data("</p></body></html>".utf8))
        #expect(try decoded(data) == "Café “Hi”")
    }

    // OC AC5 (negative control). Plain UTF-8 multi-byte text is not mangled by the fallbacks.
    @Test func undeclaredUTF8IsUntouched() throws {
        #expect(try decoded(Data("<html><body><p>Café “Hi” 日本</p></body></html>".utf8)) == "Café “Hi” 日本")
    }
}

// MARK: - AC6: <br>

struct QALineBreakTests {
    // OC AC6. Red if <br> becomes a paragraph break ("\n\n") as before.
    @Test func brInsideAParagraphIsALineBreakNotAParagraphBreak() throws {
        for br in ["<br>", "<br/>", "<br />", "<BR>", "<Br/>"] {
            let c = try chapter(html: "<p>roses are red\(br)violets are blue</p><p>next</p>")
            #expect(c.plainText == "roses are red\nviolets are blue\n\nnext", "br form \(br)")
            #expect(c.plainText.components(separatedBy: "\n\n").count == 2, "br form \(br)")
        }
    }

    // OC AC6 (boundary). Repeated <br> and a <br> between paragraphs never lose or add words.
    @Test func brBetweenAndRepeatedDoesNotLoseWords() throws {
        let c = try chapter(html: "<p>one<br><br>two</p><br/><p>three</p>")
        #expect(c.words.map(\.text) == ["one", "two", "three"])
        #expect(c.plainText.hasPrefix("one"))
        #expect(c.plainText.hasSuffix("three"))
        #expect(c.plainText.contains("two\n\nthree"))
    }
}

// MARK: - AC7: saved places survive

/// A book shaped to make the old and new extractors disagree in every way the ticket lists:
/// an images-only title page whose <head> title leaked, a multi-line style + title in the head,
/// a linear="no" item, and a normal second chapter.
private enum DivergingBook {
    static let prose = (0..<40).map { "alpha\($0)" }.joined(separator: " ")
    static let second = (0..<20).map { "beta\($0)" }.joined(separator: " ")

    static func epub() -> Data {
        EPUBFixture.epub(
            manifest: manifestItem("cover", "cover.xhtml") + manifestItem("c1", "c1.xhtml")
                + manifestItem("aux", "aux.xhtml") + manifestItem("c2", "c2.xhtml"),
            spine: #"<itemref idref="cover"/><itemref idref="c1"/><itemref idref="aux" linear="no"/><itemref idref="c2"/>"#,
            files: [
                ("cover.xhtml", EPUBFixture.xhtml("<img src=\"cover.png\"/>", head: "<title>Cover</title>\n<style>\n  .a { }\n</style>")),
                ("c1.xhtml", EPUBFixture.xhtml("<h1>Chapter One</h1><p>\(prose)</p>",
                                               head: "<title>Leaky Title</title>\n<style>\n  p { margin: 0 }\n</style>")),
                ("aux.xhtml", EPUBFixture.xhtml("<p>Footnote words here</p>")),
                ("c2.xhtml", EPUBFixture.xhtml("<h1>Chapter Two</h1><p>\(second)</p>")),
            ])
    }

    static func write() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("diverge.epub")
        try epub().write(to: url)
        return url
    }
}

struct QAMigrationFidelityTests {
    private func books() throws -> (legacy: [ChapterWords], new: [ChapterWords], dir: URL) {
        let url = try DivergingBook.write()
        let legacy = LegacyExtraction.chapters(url: url)
        let new = try EPUBParser.parse(url: url).chapters.map(ChapterWords.init)
        return (legacy, new, url.deletingLastPathComponent())
    }

    // Guards the fixture itself: the two extractors really disagree, so the tests below can fail.
    @Test func fixtureReallyDivergesBetweenOldAndNew() throws {
        let (legacy, new, dir) = try books()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(legacy.map(\.sourceID) == ["cover", "c1", "aux", "c2"])
        #expect(new.map(\.sourceID) == ["c1", "c2"])
        #expect(Array(legacy[1].words.prefix(8)) == ["Leaky", "Title", "p", "margin", "0", "Chapter", "One", "alpha0"])
        #expect(Array(new[0].words.prefix(3)) == ["Chapter", "One", "alpha0"])
    }

    // OC AC7. A saved place on a word lands on the same word, in the right chapter.
    @Test func positionOnAProseWordLandsOnTheSameWord() throws {
        let (legacy, new, dir) = try books()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = try #require(legacy[1].words.firstIndex(of: "alpha25"))
        let moved = PositionMigration.map(QPos(chapter: 1, word: target), legacy: legacy, new: new)
        #expect(moved == QPos(chapter: 0, word: 27))
        #expect(new[0].words[27] == "alpha25")
        let second = try #require(legacy[3].words.firstIndex(of: "beta3"))
        #expect(PositionMigration.map(QPos(chapter: 3, word: second), legacy: legacy, new: new) == QPos(chapter: 1, word: 5))
    }

    // OC AC7. A position inside leaked head/title text lands at the start of that chapter's real text.
    @Test func positionInsideLeakedTitleTextLandsAtTheChapterStart() throws {
        let (legacy, new, dir) = try books()
        defer { try? FileManager.default.removeItem(at: dir) }
        for leaked in 0..<5 { // "Leaky Title p margin 0"
            let moved = PositionMigration.map(QPos(chapter: 1, word: leaked), legacy: legacy, new: new)
            #expect(moved == QPos(chapter: 0, word: 0), "leaked word \(leaked)")
        }
    }

    // OC AC7 (boundary). Past the end of a chapter clamps to its last word; never out of range.
    @Test func positionPastTheEndClampsToTheLastWord() throws {
        let (legacy, new, dir) = try books()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(new[0].words.count == 42)
        #expect(PositionMigration.map(QPos(chapter: 1, word: 5000), legacy: legacy, new: new) == QPos(chapter: 0, word: 41))
        let last = legacy[1].words.count - 1
        #expect(PositionMigration.map(QPos(chapter: 1, word: last), legacy: legacy, new: new) == QPos(chapter: 0, word: 41))
        #expect(PositionMigration.map(QPos(chapter: 3, word: 9999), legacy: legacy, new: new) == QPos(chapter: 1, word: 21))
    }

    // OC AC7. A position on a page the new extractor drops (images-only title page, linear="no" item)
    // resumes at the start of the next chapter that survived.
    @Test func positionOnADroppedPageResumesAtTheNextSurvivingChapter() throws {
        let (legacy, new, dir) = try books()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(PositionMigration.map(QPos(chapter: 0, word: 0), legacy: legacy, new: new) == QPos(chapter: 0, word: 0))
        #expect(PositionMigration.map(QPos(chapter: 2, word: 1), legacy: legacy, new: new) == QPos(chapter: 1, word: 0))
    }

    // OC AC7 (boundary). Nonsense input is clamped or left alone, never a crash or an out-of-range index.
    @Test func hostilePositionsNeverCrashOrEscapeTheBook() throws {
        let (legacy, new, dir) = try books()
        defer { try? FileManager.default.removeItem(at: dir) }
        for chapter in [-5, -1, 0, 1, 2, 3, 4, 99, Int.max / 2] {
            for word in [-7, -1, 0, 1, 41, 42, 10_000, Int.max / 2] {
                let moved = PositionMigration.map(QPos(chapter: chapter, word: word), legacy: legacy, new: new)
                if legacy.indices.contains(chapter) {
                    #expect(new.indices.contains(moved.chapter), "chapter \(chapter) word \(word)")
                    #expect(moved.word >= 0 && moved.word < new[moved.chapter].words.count, "chapter \(chapter) word \(word) -> \(moved)")
                } else {
                    #expect(moved == QPos(chapter: chapter, word: word), "never-valid chapter \(chapter) left for the reader's own check")
                }
            }
        }
    }
}

// Mapper cases built from literal word lists, for the paths the EPUB fixture cannot reach cheaply.
struct QAMigrationMapperTests {
    private func words(_ prefix: String, _ n: Int) -> [String] { (0..<n).map { "\(prefix)\($0)" } }

    // OC AC7. The same spine item listed twice pairs occurrence-to-occurrence. Red if every legacy
    // occurrence is sent to the first new one (the second visit would resume in the first).
    @Test func repeatedSpineItemPairsOccurrenceToOccurrence() {
        let x = words("x", 12)
        let legacy = [ChapterWords(sourceID: "x", words: x), ChapterWords(sourceID: "y", words: ["y0"]),
                      ChapterWords(sourceID: "x", words: x)]
        let new = [ChapterWords(sourceID: "x", words: x), ChapterWords(sourceID: "x", words: x)]
        #expect(PositionMigration.map(QPos(chapter: 2, word: 4), legacy: legacy, new: new) == QPos(chapter: 1, word: 4))
        #expect(PositionMigration.map(QPos(chapter: 0, word: 4), legacy: legacy, new: new) == QPos(chapter: 0, word: 4))
    }

    // OC AC7. Junk removed from the MIDDLE of a chapter: a place BEFORE the junk must stay put (a plain
    // length shift would move it back by the junk's size). Red if the text-anchor search is removed.
    @Test func placeBeforeRemovedJunkStaysOnItsWord() {
        let head = words("a", 20), tail = words("b", 20), junk = words("junk", 10)
        let legacy = [ChapterWords(sourceID: "c", words: head + junk + tail)]
        let new = [ChapterWords(sourceID: "c", words: head + tail)]
        #expect(PositionMigration.map(QPos(chapter: 0, word: 5), legacy: legacy, new: new) == QPos(chapter: 0, word: 5))
        #expect(PositionMigration.map(QPos(chapter: 0, word: 33), legacy: legacy, new: new) == QPos(chapter: 0, word: 23)) // "b3"
    }

    // OC AC7. A saved word that repeats ("x" every other word) with junk both before and after the real
    // text: only the surrounding words say which "x" it was. Red if the multi-word anchor is removed
    // (the single-word fallback would pick the "x" nearest the length-shifted index).
    @Test func repeatedWordIsDisambiguatedByItsNeighbours() {
        let text = (0..<10).flatMap { ["x", "w\($0)"] }
        let legacy = [ChapterWords(sourceID: "c", words: words("lead", 5) + text + words("tail", 10))]
        let new = [ChapterWords(sourceID: "c", words: text)]
        #expect(PositionMigration.map(QPos(chapter: 0, word: 17), legacy: legacy, new: new) == QPos(chapter: 0, word: 12))
    }

    // OC AC7 (boundary). Nothing in the saved neighbourhood survives: fall back to the same distance
    // from the start, shifted by the chapter's length change. Red if the length change is ignored.
    @Test func unrecognisableTextFallsBackByTheLengthChange() {
        let legacy = [ChapterWords(sourceID: "c", words: words("p", 10))]
        let new = [ChapterWords(sourceID: "c", words: words("q", 12))]
        #expect(PositionMigration.map(QPos(chapter: 0, word: 5), legacy: legacy, new: new) == QPos(chapter: 0, word: 7))
    }
}

// The load() path: ReadingSession decides whether to migrate and applies it to the stored models.
@MainActor
struct QAMigrationSessionTests {
    private struct Env {
        let container: ModelContainer
        let book: Book
        let file: URL
        let context: ModelContext // the context the book lives in, as in the app
    }

    private func makeEnv(addedAt: Date, progress: QPos?, bookmarks: [QPos]) throws -> Env {
        PositionMigration.Marker.standard.stampIfNeeded()
        try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
        let name = "qa-\(UUID().uuidString).epub"
        let file = URL.booksDirectory.appendingPathComponent(name)
        try DivergingBook.epub().write(to: file)
        let container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let book = Book(title: "Diverge", author: "QA", storedFilename: name)
        book.addedAt = addedAt
        context.insert(book)
        if let progress {
            let p = ReadingProgress(book: book, chapterIndex: progress.chapter, wordIndex: progress.word)
            book.progress = p
            context.insert(p)
        }
        var marks: [Bookmark] = []
        for (i, pos) in bookmarks.enumerated() {
            let m = Bookmark(book: book, chapterIndex: pos.chapter, wordIndex: pos.word, label: "m\(i)")
            context.insert(m)
            marks.append(m)
        }
        book.bookmarks = marks
        try context.save()
        return Env(container: container, book: book, file: file, context: context)
    }

    private func saved(_ env: Env) throws -> (progress: QPos?, marks: [String: QPos]) {
        let fresh = ModelContext(env.container) // a FRESH context: what the next launch would read
        let books = try fresh.fetch(FetchDescriptor<Book>())
        let book = try #require(books.first { $0.id == env.book.id })
        return (book.progress.map { QPos(chapter: $0.chapterIndex, word: $0.wordIndex) },
                Dictionary(uniqueKeysWithValues: book.bookmarks.map { ($0.label, QPos(chapter: $0.chapterIndex, word: $0.wordIndex)) }))
    }

    private func session(_ env: Env) -> ReadingSession {
        ReadingSession(book: env.book, context: env.context, library: LibraryStore())
    }

    // OC AC7 (the highest-risk path). An existing book with a saved place and bookmarks, opened under
    // the new extractor: the reader resumes on the same word, and stored progress AND bookmarks are
    // rewritten (verified through a fresh context).
    @Test func existingBookKeepsItsPlaceAndBookmarks() async throws {
        let env = try makeEnv(addedAt: Date(timeIntervalSince1970: 0), progress: QPos(chapter: 1, word: 7 + 25),
                              bookmarks: [QPos(chapter: 3, word: 5), QPos(chapter: 0, word: 0), QPos(chapter: 1, word: 1)])
        defer { try? FileManager.default.removeItem(at: env.file) }
        let s = session(env)

        await s.load()

        #expect(s.loadError == nil)
        #expect(s.chapterIndex == 0)
        #expect(s.highlightedTokenIndex == 27)
        let after = try saved(env)
        #expect(after.progress == QPos(chapter: 0, word: 27))
        #expect(after.marks.count == 3)
        #expect(after.marks["m0"] == QPos(chapter: 1, word: 5))   // "beta3" in chapter two
        #expect(after.marks["m1"] == QPos(chapter: 0, word: 0))   // dropped cover page -> next chapter start
        #expect(after.marks["m2"] == QPos(chapter: 0, word: 0))   // inside leaked title text -> chapter start
        #expect(!PositionMigration.Marker.standard.needsMigration(bookID: env.book.id, addedAt: .distantPast))
    }

    // OC AC7. Runs once: after the first open the stored place is in new coordinates, and a later open
    // must not map it again. (A re-run would treat new (1,9) as legacy and move it.)
    @Test func migrationDoesNotRunAgainOnTheNextLoad() async throws {
        let env = try makeEnv(addedAt: Date(timeIntervalSince1970: 0), progress: QPos(chapter: 1, word: 32), bookmarks: [])
        defer { try? FileManager.default.removeItem(at: env.file) }
        await session(env).load()
        #expect(try saved(env).progress == QPos(chapter: 0, word: 27))

        // the reader saves a new-coordinate position, then the app is reopened twice
        let progress = try #require(env.book.progress)
        progress.chapterIndex = 1
        progress.wordIndex = 9
        try env.context.save()
        await session(env).load()
        await session(env).load()

        #expect(try saved(env).progress == QPos(chapter: 1, word: 9))
    }

    // OC AC7 (negative). A book added after the fixed build first ran is already in new coordinates
    // and is left exactly as saved.
    @Test func bookAddedByTheNewBuildIsNotMigrated() async throws {
        let env = try makeEnv(addedAt: Date().addingTimeInterval(3600), progress: QPos(chapter: 1, word: 6),
                              bookmarks: [QPos(chapter: 0, word: 3)])
        defer { try? FileManager.default.removeItem(at: env.file) }
        await session(env).load()
        let after = try saved(env)
        #expect(after.progress == QPos(chapter: 1, word: 6))
        #expect(after.marks["m0"] == QPos(chapter: 0, word: 3))
    }

    // OC AC7 (empty). An old book with nothing saved has nothing to move and is marked done so a later
    // new-coordinate save is never re-mapped.
    @Test func oldBookWithNothingSavedIsMarkedMigrated() async throws {
        let env = try makeEnv(addedAt: Date(timeIntervalSince1970: 0), progress: nil, bookmarks: [])
        defer { try? FileManager.default.removeItem(at: env.file) }
        #expect(PositionMigration.Marker.standard.needsMigration(bookID: env.book.id, addedAt: env.book.addedAt))
        await session(env).load()
        // load() itself autosaves the opening position, so "nothing saved" becomes the start of the book
        #expect(try saved(env).progress == QPos(chapter: 0, word: 0))
        #expect(!PositionMigration.Marker.standard.needsMigration(bookID: env.book.id, addedAt: env.book.addedAt))
    }

    // OC AC7 (boundary). A saved chapter index beyond the book resumes at chapter 0 instead of
    // trapping.
    @Test func savedChapterBeyondTheBookIsClampedByTheReader() async throws {
        let env = try makeEnv(addedAt: Date(timeIntervalSince1970: 0), progress: QPos(chapter: 40, word: 3), bookmarks: [])
        defer { try? FileManager.default.removeItem(at: env.file) }
        let s = session(env)
        await s.load()
        #expect(s.loadError == nil)
        #expect(s.chapterIndex == 0)
    }
}

// MARK: - The seven real books (read-only)

struct QARealBooksTests {
    private static func books() -> [URL] {
        let home = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"] ?? NSHomeDirectory()
        let dir = URL(fileURLWithPath: home).appendingPathComponent("Documents/Development/Playwrite/the-second-time/final/epub")
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "epub" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // OC AC1/AC2/AC7 on real data. New text has no leaked CSS, raw entities or tags; every sampled
    // legacy position of a surviving chapter lands on the same word (or the chapter start for leaked
    // head words). Sampling is dense (every 11th word of every chapter).
    @Test func realBooksAreCleanAndKeepEveryPlace() throws {
        let all = Self.books()
        guard !all.isEmpty else { return }
        #expect(all.count == 7)
        let leak = try NSRegularExpression(pattern: #"@font-face|font-family\s*:|margin\s*:|text-indent\s*:|</?[a-zA-Z][a-zA-Z0-9]*[ >/]|&[A-Za-z]{2,10};|&#x?[0-9A-Fa-f]+;"#)
        for url in all {
            let legacy = LegacyExtraction.chapters(url: url)
            let doc = try EPUBParser.parse(url: url)
            let new = doc.chapters.map(ChapterWords.init)
            #expect(!doc.chapters.isEmpty, "\(url.lastPathComponent)")
            for ch in doc.chapters {
                let range = NSRange(ch.plainText.startIndex..., in: ch.plainText)
                if let m = leak.firstMatch(in: ch.plainText, range: range), let r = Range(m.range, in: ch.plainText) {
                    Issue.record("\(url.lastPathComponent) chapter '\(ch.title)' leaks '\(ch.plainText[r])'")
                }
            }
            let newSources = Set(new.map(\.sourceID))
            var checked = 0, same = 0, headWord = 0, dropped = 0, wrong = 0
            for (c, chapter) in legacy.enumerated() {
                for w in stride(from: 0, to: chapter.words.count, by: 11) {
                    let moved = PositionMigration.map(QPos(chapter: c, word: w), legacy: legacy, new: new)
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
                        if wrong <= 3 { print("QA-WRONG \(url.lastPathComponent) legacy(\(c),\(w))='\(chapter.words[w])' -> \(moved)") }
                    }
                }
            }
            print("QA-REAL \(url.lastPathComponent): legacy \(legacy.count)ch/\(legacy.reduce(0) { $0 + $1.words.count })w new \(new.count)ch/\(new.reduce(0) { $0 + $1.words.count })w sampled \(checked) same \(same) headWord \(headWord) dropped \(dropped) WRONG \(wrong)")
            #expect(checked > 0)
            #expect(wrong == 0, "\(url.lastPathComponent): \(wrong) of \(checked) sampled places moved to a different word")
        }
    }
}
