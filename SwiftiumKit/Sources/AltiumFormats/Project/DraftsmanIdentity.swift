import Compression
import Foundation

/// Reads only the native document identity; Draftsman geometry stays opaque.
func draftsmanDocumentIdentity(_ data: Data) throws -> String {
    // ponytail: native chunks are capped at 1 MiB/128 MiB XML; add framed LZ4 only when a native sample needs it.
    let maximumBytes = 128 * 1024 * 1024
    var xml = Data()
    if data.starts(with: Data("<Doc".utf8)) {
        guard data.count <= maximumBytes else { throw LibraryError.inflatedSizeLimit }
        xml = data
    } else {
        var cursor = LibraryCursor(data)
        func varint(_ cursor: inout LibraryCursor) throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                let byte = try cursor.u8()
                guard shift < 63 || byte <= 1 else { throw LibraryError.malformed("Draftsman varint overflow") }
                value |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
            }
            throw LibraryError.malformed("Draftsman varint overflow")
        }
        while cursor.offset < cursor.data.count {
            let flags = try varint(&cursor), size = try varint(&cursor)
            guard flags <= 1 else { throw LibraryError.unsupported("Draftsman chunk flags") }
            guard size > 0, size <= 1024 * 1024, size <= maximumBytes - xml.count else { throw LibraryError.inflatedSizeLimit }
            let count = Int(size)
            if flags == 0 { xml.append(try cursor.take(count)); continue }
            let packedSize = try varint(&cursor)
            guard packedSize > 0, packedSize <= cursor.data.count - cursor.offset else { throw LibraryError.malformed("Draftsman chunk length") }
            let packed = try cursor.take(Int(packedSize))
            // One spare byte detects output longer than the declared uncompressed size.
            var chunk = Data(count: count + 1)
            let capacity = chunk.count
            let decoded = chunk.withUnsafeMutableBytes { output in
                packed.withUnsafeBytes { input in
                    compression_decode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                              input.bindMemory(to: UInt8.self).baseAddress!, packed.count, nil, COMPRESSION_LZ4_RAW)
                }
            }
            guard decoded == count else { throw LibraryError.malformed("Draftsman LZ4 chunk") }
            xml.append(chunk.prefix(count))
        }
    }
    let identity = DraftsmanIdentityParser(), parser = XMLParser(data: xml)
    parser.shouldProcessNamespaces = true
    parser.shouldResolveExternalEntities = false
    parser.delegate = identity
    _ = parser.parse()
    guard let value = identity.value, value.utf8.count == 8,
          value.utf8.allSatisfy({ (65...90).contains($0) }) else { throw LibraryError.malformed("Draftsman DocumentId missing or invalid") }
    return value
}

private final class DraftsmanIdentityParser: NSObject, XMLParserDelegate {
    var value: String?
    private var depth = 0
    private var reading = false
    private var text = ""
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        if depth == 1, name != "Document" { parser.abortParsing() }
        reading = depth == 2 && name == "DocumentId"
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if reading { text += string } }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if depth == 2, name == "DocumentId" { value = text; parser.abortParsing() }
        depth -= 1
        reading = false
    }
}
