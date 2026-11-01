import Testing
import Foundation
@testable import Cadence

/// Regression tests for the TASK-007 extraction defects (audit W2 W3 W9 P10 P11 P12 P14).
/// Each test names the observation that makes it red on the old code.

// MARK: - HTMLText

struct HTMLTextExtractionTests {

    /// W2. Red if: `.` does not match a newline, so a multi-line block is left in the text.
    @Test func multiLineHeadStyleScriptNeverReachText() {
        let html = """
        <html>
        <head>
          <title>
            The Book Title
          </title>
          <style type="text/css">
            p { color: red; }
          </style>
          <script>
            var leaked = 1;
          </script>
        </head>
        <body><p>Real prose.</p></body></html>
        """
        let text = HTMLText.extract(from: html)
        #expect(text == "Real prose.")
    }

    /// W2. Red if: the heading regex needs the whole heading on one line.
    @Test func headingSpanningLinesIsFound() {
        let html = "<body><h1 class=\"x\">\n   Chapter\n   One\n</h1><p>Text</p></body>"
        #expect(HTMLText.firstHeading(from: html) == "Chapter One")
    }

    /// W2. The title comes from the first heading, not the multi-line <title> in the head.
    @Test func headingBeatsMultiLineTitle() {
        let html = "<html><head><title>\nBook\n</title></head><body><h2>Part Two</h2><p>x</p></body></html>"
        #expect(HTMLText.firstHeading(from: html) == "Part Two")
    }

    /// Guard on the dotall fix: self-closing and look-alike tags must not swallow the page.
    @Test func dotallDoesNotSwallowSelfClosingOrLookAlikeTags() {
        let html = """
        <html><head><script src="a.js"/><link rel="stylesheet" href="s.css"/></head>
        <body><header><p>In the header.</p></header><p class="break"/><p>After the break.</p>
        <style/><p>Kept.</p></body></html>
        """
        let text = HTMLText.extract(from: html)
        #expect(text.contains("In the header."))
        #expect(text.contains("After the break."))
        #expect(text.contains("Kept."))
    }

    /// W9. Red if: only the 14 hand-picked entities decode.
    @Test func everyNamedEntityDecodes() {
        let text = HTMLText.extract(from: "<p>caf&eacute; &copy; &hearts; &Omega; &frac12; &euro; &rarr; &NotEqualTilde;</p>")
        #expect(text == "café © ♥ Ω ½ € → \u{2242}\u{338}")
    }

    /// W9. Red if: `&amp;` is applied in the same unordered pass as the rest (result depends on dictionary order).
    @Test func decodingIsSinglePassAndDeterministic() {
        for _ in 0..<20 {
            #expect(HTMLText.extract(from: "<p>&amp;lt;b&amp;gt; &amp;amp; &amp;#39; &amp;eacute;</p>")
                    == "&lt;b&gt; &amp; &#39; &eacute;")
        }
    }

    @Test func numericAndUnknownEntities() {
        let text = HTMLText.extract(from: "<p>&#8212;&#x2014;&#150;&#39; &bogus; &#xZZ; AT&T &amp</p>")
        #expect(text == "——–' &bogus; &#xZZ; AT&T &amp")
    }

    /// P14. Red if: `<br>` is turned into a paragraph break.
    @Test func brInsideParagraphIsALineBreakNotAParagraphBreak() {
        for br in ["<br>", "<br/>", "<br />", "<BR/>", "<br/>\n  ", "\n<br class=\"x\"/>\n"] {
            let text = HTMLText.extract(from: "<p>Roses are red,\(br)violets are blue.</p><p>Next.</p>")
            #expect(text == "Roses are red,\nviolets are blue.\n\nNext.", "br form: \(br.debugDescription)")
        }
    }

    @Test func paragraphsStillBreakOnBlankLine() {
        #expect(HTMLText.extract(from: "<p>a</p><p>b</p><div>c</div>") == "a\n\nb\n\nc")
    }
}

// MARK: - EPUBParser

struct EPUBParserExtractionTests {
    private static let ch = "application/xhtml+xml"

    /// W2 end to end: the chapter title is the real heading and the head never reaches the text.
    @Test func chapterTitleAndTextIgnoreMultiLineHead() throws {
        let epub = EPUBFixture.epub(
            manifest: "<item id=\"c1\" href=\"c1.xhtml\" media-type=\"\(Self.ch)\"/>",
            spine: "<itemref idref=\"c1\"/>",
            files: [("c1.xhtml", EPUBFixture.xhtml("<h1>\n The Boy\n Who Lived</h1><p>Mr. Dursley was here.</p>",
                                                    head: "<title>\n  Harry Potter\n</title>\n<style>\n p{margin:0}\n</style>"))])
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.chapters.count == 1)
        #expect(doc.chapters[0].title == "The Boy Who Lived")
        #expect(doc.chapters[0].plainText == "The Boy\n Who Lived\n\nMr. Dursley was here.")
    }

    /// W3. Red if: hrefs are not percent-decoded, fragments are kept, or `..` is not normalized.
    @Test func spineHrefsArePercentDecodedFragmentStrippedAndNormalized() throws {
        let epub = EPUBFixture.epub(
            opfPath: "OEBPS/content.opf",
            manifest: """
            <item id="a" href="text/ch%201.xhtml" media-type="\(Self.ch)"/>\
            <item id="b" href="text/ch2.xhtml#sec-2" media-type="\(Self.ch)"/>\
            <item id="c" href="../shared/ch3.xhtml" media-type="\(Self.ch)"/>\
            <item id="d" href="./text/../text/ch4.xhtml" media-type="\(Self.ch)"/>
            """,
            spine: "<itemref idref=\"a\"/><itemref idref=\"b\"/><itemref idref=\"c\"/><itemref idref=\"d\"/>",
            files: [
                ("OEBPS/text/ch 1.xhtml", EPUBFixture.xhtml("<p>one</p>")),
                ("OEBPS/text/ch2.xhtml", EPUBFixture.xhtml("<p>two</p>")),
                ("shared/ch3.xhtml", EPUBFixture.xhtml("<p>three</p>")),
                ("OEBPS/text/ch4.xhtml", EPUBFixture.xhtml("<p>four</p>")),
            ])
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.chapters.map(\.plainText) == ["one", "two", "three", "four"])
    }

    private static let jpg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01])
    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x02])

    private func cover(manifest: String, metadata: String = "<dc:title>T</dc:title>",
                        extra: [(name: String, body: Data)]) throws -> Data? {
        let epub = EPUBFixture.epub(
            opfPath: "OEBPS/content.opf", metadata: metadata,
            manifest: "<item id=\"c1\" href=\"c1.xhtml\" media-type=\"\(Self.ch)\"/>" + manifest,
            spine: "<itemref idref=\"c1\"/>",
            files: [("OEBPS/c1.xhtml", EPUBFixture.xhtml("<p>Body text.</p>"))] + extra)
        return try EPUBFixture.parse(epub).coverImageData
    }

    /// W3 for the cover: percent-escapes, fragment and `..` resolve the same way as chapters.
    @Test func coverHrefIsDecodedAndNormalized() throws {
        let data = try cover(
            manifest: "<item id=\"img\" href=\"../art/my%20cover.jpg\" media-type=\"image/jpeg\"/>",
            metadata: "<dc:title>T</dc:title><meta name=\"cover\" content=\"img\"/>",
            extra: [("art/my cover.jpg", Self.jpg)])
        #expect(data == Self.jpg)
    }

    /// P10. Red if: `.values.first` (Dictionary order) picks the cover.
    @Test func coverChoiceIsDeterministic() throws {
        var seen = Set<Data>()
        for _ in 0..<12 {
            let data = try cover(
                manifest: """
                <item id="i1" href="a-cover.jpg" media-type="image/jpeg"/>\
                <item id="i2" href="b-cover.png" media-type="image/png"/>\
                <item id="i3" href="c-cover.png" media-type="image/png"/>
                """,
                extra: [("OEBPS/a-cover.jpg", Self.jpg), ("OEBPS/b-cover.png", Self.png), ("OEBPS/c-cover.png", Data([9]))])
            if let data { seen.insert(data) }
        }
        #expect(seen == [Self.jpg])
    }

    /// P10. EPUB3 marks the cover with properties="cover-image".
    @Test func epub3CoverImagePropertyWins() throws {
        let data = try cover(
            manifest: """
            <item id="i1" href="cover-old.jpg" media-type="image/jpeg"/>\
            <item id="i2" href="art.png" media-type="image/png" properties="cover-image"/>
            """,
            extra: [("OEBPS/cover-old.jpg", Self.jpg), ("OEBPS/art.png", Self.png)])
        #expect(data == Self.png)
    }

    /// P10. Red if: `<meta name="cover">` names an XHTML page and its bytes are returned as image data.
    @Test func coverMetaPointingAtXHTMLIsNeverImageData() throws {
        let data = try cover(
            manifest: """
            <item id="cover-page" href="cover.xhtml" media-type="\(Self.ch)"/>\
            <item id="i1" href="pic.jpg" media-type="image/jpeg"/>
            """,
            metadata: "<dc:title>T</dc:title><meta name=\"cover\" content=\"cover-page\"/>",
            extra: [("OEBPS/cover.xhtml", EPUBFixture.xhtml("<img src=\"pic.jpg\"/>")), ("OEBPS/pic.jpg", Self.jpg)])
        #expect(data == Self.jpg)
    }

    @Test func noImageMeansNoCover() throws {
        let data = try cover(
            manifest: "<item id=\"cover-page\" href=\"cover.xhtml\" media-type=\"\(Self.ch)\"/>",
            metadata: "<dc:title>T</dc:title><meta name=\"cover\" content=\"cover-page\"/>",
            extra: [("OEBPS/cover.xhtml", EPUBFixture.xhtml("<p>x</p>"))])
        #expect(data == nil)
    }

    /// P11. Red if: `??` passes a blank dc:title / dc:creator straight through.
    @Test func blankTitleAndAuthorUseTheFallback() throws {
        let epub = EPUBFixture.epub(
            metadata: "<dc:title>  \n </dc:title><dc:creator></dc:creator>",
            manifest: "<item id=\"c1\" href=\"c1.xhtml\" media-type=\"\(Self.ch)\"/>",
            spine: "<itemref idref=\"c1\"/>",
            files: [("c1.xhtml", EPUBFixture.xhtml("<p>Body.</p>"))])
        let doc = try EPUBFixture.parse(epub, fileName: "My Book")
        #expect(doc.title == "My Book")
        #expect(doc.author == "Unknown Author")
    }

    /// P11. Red if: the fallback number is the spine index (2, 3) instead of the kept count (1, 2).
    @Test func fallbackChapterNumbersCountKeptChapters() throws {
        let epub = EPUBFixture.epub(
            manifest: """
            <item id="cov" href="cov.xhtml" media-type="\(Self.ch)"/>\
            <item id="a" href="a.xhtml" media-type="\(Self.ch)"/>\
            <item id="b" href="b.xhtml" media-type="\(Self.ch)"/>
            """,
            spine: "<itemref idref=\"cov\"/><itemref idref=\"a\"/><itemref idref=\"b\"/>",
            files: [("cov.xhtml", EPUBFixture.xhtml("<img src=\"c.jpg\"/>")),
                    ("a.xhtml", EPUBFixture.xhtml("<p>First.</p>")),
                    ("b.xhtml", EPUBFixture.xhtml("<p>Second.</p>"))])
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.chapters.map(\.title) == ["Chapter 1", "Chapter 2"])
    }

    private func onlyChapterText(_ body: Data) throws -> String {
        let epub = EPUBFixture.epub(
            manifest: "<item id=\"c1\" href=\"c1.xhtml\" media-type=\"\(Self.ch)\"/>",
            spine: "<itemref idref=\"c1\"/>", files: [("c1.xhtml", body)])
        return try EPUBFixture.parse(epub).chapters[0].plainText
    }

    /// P12. Red if: a declared windows-1252 file is read as Latin-1 (0x93/0x94 become control characters).
    @Test func declaredEncodingIsHonoured() throws {
        var bytes = Data("<?xml version=\"1.0\" encoding=\"windows-1252\"?><html><body><p>".utf8)
        bytes.append(contentsOf: [0x93]); bytes.append(Data("Hi".utf8)); bytes.append(contentsOf: [0x94, 0xE9])
        bytes.append(Data("</p></body></html>".utf8))
        #expect(try onlyChapterText(bytes) == "\u{201C}Hi\u{201D}é")
    }

    @Test func metaCharsetIsHonoured() throws {
        var bytes = Data("<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=ISO-8859-2\"/></head><body><p>".utf8)
        bytes.append(contentsOf: [0xB1])   // ą in ISO-8859-2
        bytes.append(Data("</p></body></html>".utf8))
        #expect(try onlyChapterText(bytes) == "ą")
    }

    /// P12. Red if: UTF-16 is decoded as UTF-8 (NUL-laced garbage).
    @Test func utf16WithAndWithoutBOM() throws {
        let doc = "<?xml version=\"1.0\" encoding=\"UTF-16\"?><html><body><p>Café déjà</p></body></html>"
        let le = Data([0xFF, 0xFE]) + doc.data(using: .utf16LittleEndian)!
        let be = Data([0xFE, 0xFF]) + doc.data(using: .utf16BigEndian)!
        let bare = doc.data(using: .utf16LittleEndian)!
        for data in [le, be, bare] {
            #expect(try onlyChapterText(data) == "Café déjà")
        }
    }

    @Test func utf8BOMIsStripped() throws {
        let data = Data([0xEF, 0xBB, 0xBF]) + Data("<html><body><p>Plain.</p></body></html>".utf8)
        #expect(try onlyChapterText(data) == "Plain.")
    }

    /// P12. Red if: `linear="no"` spine items are read as chapters.
    @Test func nonLinearSpineItemsAreSkipped() throws {
        let epub = EPUBFixture.epub(
            manifest: """
            <item id="a" href="a.xhtml" media-type="\(Self.ch)"/>\
            <item id="n" href="notes.xhtml" media-type="\(Self.ch)"/>\
            <item id="b" href="b.xhtml" media-type="\(Self.ch)"/>
            """,
            spine: "<itemref idref=\"a\"/><itemref idref=\"n\" linear=\"no\"/><itemref idref=\"b\" linear=\"yes\"/>",
            files: [("a.xhtml", EPUBFixture.xhtml("<p>A.</p>")), ("notes.xhtml", EPUBFixture.xhtml("<p>Notes.</p>")),
                    ("b.xhtml", EPUBFixture.xhtml("<p>B.</p>"))])
        let doc = try EPUBFixture.parse(epub)
        #expect(doc.chapters.map(\.plainText) == ["A.", "B."])
    }
}
