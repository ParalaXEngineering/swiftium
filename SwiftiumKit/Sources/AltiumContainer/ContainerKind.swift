/// File kind identified by its magic bytes, before any parsing (task P2.1).
public enum ContainerKind: String, Codable, Sendable {
    /// Compound File Binary (OLE2), used by binary PcbDoc, SchDoc and libraries.
    case cfb
    case other

    static let cfbMagic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]

    public init(identifying bytes: some Sequence<UInt8>) {
        self = bytes.starts(with: Self.cfbMagic) ? .cfb : .other
    }
}
