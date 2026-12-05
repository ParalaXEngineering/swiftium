import Foundation

/// Validated raster bytes shared by sheet and library image edits.
public struct SheetImage: Sendable {
    public let data: SchematicImageData
    public let filename: String
    public init(data: Data, filename: String) throws(CommandError) {
        guard !filename.isEmpty, !filename.contains("|"), !filename.contains("\0"),
              let name = filename.data(using: .windowsCP1252), name.count <= 255 else { throw .invalidArgument("Image file name needs at most 255 Windows-1252 bytes and no record delimiters") }
        self.data = try SchematicImageData(data); self.filename = filename
    }
    public init(contentsOf url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let bytes = try handle.read(upToCount: 16 * 1024 * 1024 + 1) ?? Data()
        try self.init(data: bytes, filename: url.lastPathComponent)
    }
    public func bytes(for node: SchematicNode) -> Data {
        ["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? "") ? data.bitmap : data.original
    }
}
