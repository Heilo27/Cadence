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

    /// manifest: id -> (href, media-type)
    static func manifestItems(in data: Data) -> [String: (href: String, mediaType: String)] {
        let delegate = ManifestSpineFinder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        parser.parse()
        return delegate.manifest
    }

    /// spine: ordered list of idrefs.
    static func spineItemRefs(in data: Data) -> [String] {
        let delegate = ManifestSpineFinder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        parser.parse()
        return delegate.spine
    }

    /// <meta name="cover" content="..."> → cover id
    static func metaCoverID(in data: Data) -> String? {
        let delegate = MetaCoverFinder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        parser.parse()
        return delegate.coverID
    }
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

private final class ManifestSpineFinder: NSObject, XMLParserDelegate {
    var manifest: [String: (href: String, mediaType: String)] = [:]
    var spine: [String] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        switch elementName.localName {
        case "item":
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                manifest[id] = (href, attributeDict["media-type"] ?? "")
            }
        case "itemref":
            if let idref = attributeDict["idref"] { spine.append(idref) }
        default:
            break
        }
    }
}

private final class MetaCoverFinder: NSObject, XMLParserDelegate {
    var coverID: String?
    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        if coverID == nil, elementName.localName == "meta",
           attributeDict["name"] == "cover" {
            coverID = attributeDict["content"]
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
