import Foundation

/// Small SAX-based helpers for pulling structured data out of the OPF and
/// container XML. Using `XMLParser` keeps us tolerant of namespaces and
/// attribute-order variation across the many EPUBs in the wild.
enum XMLScan {
    /// First value of `attribute` on the first `element` encountered.
    static func attributeValue(in data: Data, element: String, attribute: String) -> String? {
        let delegate = AttributeFinder(target: element, attribute: attribute)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.found
    }

    /// Text content of the first matching element (namespace-insensitive on suffix).
    static func elementText(in data: Data, element: String) -> String? {
        let delegate = ElementTextFinder(target: element)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        parser.parse()
        return delegate.text?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The OPF package: manifest (in document order), spine, and the legacy `<meta name="cover">` id.
    /// One SAX pass; nothing here is keyed by a Dictionary, so every order is the file's order.
    static func package(in data: Data) -> OPFPackage {
        let delegate = PackageFinder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        parser.parse()
        return OPFPackage(manifest: delegate.manifest, spine: delegate.spine, metaCoverID: delegate.coverID)
    }
}

/// One `<item>` of the OPF manifest.
struct ManifestItem {
    let id: String
    let href: String
    let mediaType: String
    /// EPUB3 `properties` tokens (e.g. `cover-image`, `nav`).
    let properties: [String]
}

/// One `<itemref>` of the OPF spine. `linear` is false for `linear="no"` (auxiliary content).
struct SpineRef {
    let idref: String
    let linear: Bool
}

struct OPFPackage {
    let manifest: [ManifestItem]
    let spine: [SpineRef]
    let metaCoverID: String?

    /// The manifest item with this id (the first, if the file repeats an id).
    func item(id: String) -> ManifestItem? { manifest.first { $0.id == id } }
}

// MARK: - Delegates

private final class AttributeFinder: NSObject, XMLParserDelegate {
    let target: String
    let attribute: String
    var found: String?
    init(target: String, attribute: String) { self.target = target; self.attribute = attribute }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        guard found == nil else { return }
        if elementName.localName == target.localName {
            found = attributeDict[attribute]
        }
    }
}

private final class ElementTextFinder: NSObject, XMLParserDelegate {
    let target: String
    var text: String?
    private var capturing = false
    init(target: String) { self.target = target }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        if text == nil, elementName.localName == target.localName { capturing = true; text = "" }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturing { text? += string }
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        if capturing, elementName.localName == target.localName { capturing = false }
    }
}

private final class PackageFinder: NSObject, XMLParserDelegate {
    var manifest: [ManifestItem] = []
    var spine: [SpineRef] = []
    var coverID: String?

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        switch elementName.localName {
        case "item":
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                manifest.append(ManifestItem(
                    id: id, href: href, mediaType: attributeDict["media-type"] ?? "",
                    properties: (attributeDict["properties"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init)))
            }
        case "itemref":
            if let idref = attributeDict["idref"] {
                let linear = attributeDict["linear"]?.trimmingCharacters(in: .whitespaces).lowercased() != "no"
                spine.append(SpineRef(idref: idref, linear: linear))
            }
        case "meta":
            if coverID == nil, attributeDict["name"] == "cover" { coverID = attributeDict["content"] }
        default:
            break
        }
    }
}

private extension String {
    /// Strip any namespace prefix so "dc:title" matches "title".
    var localName: String {
        if let colon = firstIndex(of: ":") { return String(self[index(after: colon)...]) }
        return self
    }
}
