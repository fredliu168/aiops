import Foundation

/// Read only textual metadata and names of local artwork. No URLs are fetched here.
final class MovieNFO: NSObject, XMLParserDelegate {
    static let byteLimit = 512 * 1024

    private(set) var title: String?
    private(set) var showTitle: String?
    private(set) var year: Int?
    private(set) var season: Int?
    private(set) var episode: Int?
    private(set) var plot: String?
    private(set) var outline: String?
    private(set) var genres = [String]()
    private(set) var poster: String?
    private(set) var fanart: String?

    private var elements = [String]()
    private var text = ""
    private var aspect = ""

    static func parse(_ data: Data) -> MovieNFO? {
        guard data.count <= byteLimit, let xml = String(data: data, encoding: .utf8),
              !xml.contains("\u{0}"), !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { return nil }
        let result = MovieNFO()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = result
        guard parser.parse(), parser.parserError == nil, result.elements.isEmpty else { return nil }
        return result
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard elements.count < 32 else { parser.abortParsing(); return }
        elements.append(name.lowercased())
        text = ""
        aspect = attributes["aspect"]?.lowercased() ?? ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        text += String(decoding: data, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let tag = elements.popLast() else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        guard !value.isEmpty else { return }
        // Ignore actor names, actor portraits, collection titles and other nested fields.
        if elements.count == 2 && elements.last == "fanart" && tag == "thumb" {
            fanart = fanart ?? value
            return
        }
        guard elements.count == 1 || (elements.count == 2 && elements.last == "art") else { return }
        switch tag {
        case "title": title = value
        case "showtitle": showTitle = value
        case "genre": genres.append(value)
        case "plot": plot = value
        case "outline": outline = value
        case "year", "premiered", "aired":
            if let number = Int(value.prefix(4)), (1888...2100).contains(number), tag == "year" || year == nil {
                year = number
            }
        case "season": season = Int(value)
        case "episode": episode = Int(value)
        case "poster": poster = value
        case "fanart": fanart = value
        case "thumb":
            if aspect == "fanart" { fanart = value }
            if aspect == "poster" || (aspect.isEmpty && poster == nil) { poster = value }
        default: break
        }
    }
}
