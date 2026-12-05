import Foundation
import AltiumContainer

/// Embedded source files, not tessellated geometry. Names are metadata, never disk paths.
public struct EmbeddedPCBModels: Sendable {
    public struct Model: Sendable {
        public let id: String
        public let name: String
        public let streamPath: String
        public let checksum: UInt32
    }
    public let models: [Model]
    private let container: CompoundFile

    public init(container: CompoundFile, storage: String = "Models") throws {
        self.container = container
        let hasData = container.stream(storage + "/Data") != nil
        let hasHeader = container.stream(storage + "/Header") != nil
        if !hasData && !hasHeader { models = []; return }
        guard hasData && hasHeader else { throw LibraryError.malformed("Incomplete embedded model storage") }
        let header = try libraryStream(container, storage + "/Header")
        guard header.count == 4 else { throw LibraryError.malformed("Invalid model count header") }
        let count = header.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).littleEndian) }
        var cursor = LibraryCursor(try libraryStream(container, storage + "/Data"))
        var result: [Model] = []
        // Each record requires a length word and a terminating NUL.
        guard count <= cursor.data.count / 5 else { throw LibraryError.malformed("Model count exceeds metadata bytes") }
        for index in 0..<count {
            let block = try cursor.propblock()
            guard block.flag == 0, block.payload.last == 0 else { throw LibraryError.malformed("Invalid model property block") }
            let properties = SchematicDocument.properties(block.payload)
            guard let id = properties["ID"], !id.isEmpty,
                  let signed = properties["CHECKSUM"].flatMap(Int32.init),
                  properties["EMBED"] == "TRUE" else { throw LibraryError.malformed("Invalid embedded model metadata at \(index)") }
            result.append(Model(id: id, name: properties["NAME"] ?? "", streamPath: storage + "/\(index)", checksum: UInt32(bitPattern: signed)))
        }
        try cursor.end()
        models = result
    }

    /// Checked on demand so opening a 2D board does not decompress its CAD assets.
    public func stepPayload(modelID: String, maximumBytes: Int = 16 * 1024 * 1024) throws -> Data {
        let payload = try payload(modelID: modelID, maximumBytes: maximumBytes)
        guard payload.starts(with: Data("ISO-10303-21;".utf8)) else { throw LibraryError.unsupported("Embedded model is not a STEP exchange file") }
        return payload
    }

    /// The checked payload of any embedded model, STEP or not (opaque models carried as-is).
    func payload(modelID: String, maximumBytes: Int = 16 * 1024 * 1024) throws -> Data {
        let matches = models.filter { $0.id == modelID }
        guard let first = matches.first else { throw LibraryError.missingItem(modelID) }
        let payload = try checkedPayload(first, maximumBytes: maximumBytes)
        for duplicate in matches.dropFirst() {
            guard duplicate.checksum == first.checksum,
                  try checkedPayload(duplicate, maximumBytes: maximumBytes) == payload else {
                throw LibraryError.ambiguousItem(modelID)
            }
        }
        return payload
    }

    private func checkedPayload(_ model: Model, maximumBytes: Int) throws -> Data {
        let payload = try LibraryCompression.inflate(libraryStream(container, model.streamPath), maximumBytes: maximumBytes)
        var checksum: UInt32 = 0
        for (index, byte) in payload.enumerated() {
            checksum = checksum &+ (UInt32(byte) &* UInt32(truncatingIfNeeded: max(1, index)))
        }
        // Altium permits checksum zero on newly generated models.
        guard model.checksum == 0 || model.checksum == checksum else { throw LibraryError.malformed("Model checksum mismatch: \(model.streamPath)") }
        return payload
    }
}
