import Foundation

public struct SQLCollation: Sendable, Equatable {
    public let info: UInt32
    public let sortID: UInt8
    public var lcid: UInt32 { info & 0x000fffff }
    public var isUTF8: Bool { info & 0x04000000 != 0 }
    public init(info: UInt32, sortID: UInt8) { self.info = info; self.sortID = sortID }

    public var codePage: Int? {
        if isUTF8 { return 65001 }
        if sortID != 0 {
            switch sortID {
            case 30...34: return 437
            case 40...44, 49, 55...61: return 850
            case 50...54, 71...75, 183...186: return 1252
            case 80...82: return 1250
            case 104...108: return 1251
            case 112...114, 120...122, 124: return 1253
            case 128...130: return 1254
            case 136...138: return 1255
            case 144...146: return 1256
            case 152...160: return 1257
            default: return nil
            }
        }
        // LANGID primary language; scripts whose code page varies need the full LCID first.
        switch lcid & 0xffff {
        case 0x041a, 0x101a: return 1250 // Croatian, Bosnian Latin
        case 0x081a, 0x181a, 0x241a: return 1250 // Serbian Latin
        case 0x0c1a, 0x1c1a, 0x201a: return 1251 // Serbian/Bosnian Cyrillic
        case 0x042c, 0x0443: return 1254 // Azeri/Uzbek Latin
        case 0x082c, 0x0843: return 1251
        default: break
        }
        switch lcid & 0x3ff {
        case 0x02, 0x19, 0x22, 0x23, 0x28, 0x2f, 0x3f, 0x40, 0x44, 0x50: return 1251
        case 0x05, 0x0e, 0x15, 0x18, 0x1b, 0x1c, 0x24: return 1250
        case 0x08: return 1253
        case 0x1f: return 1254
        case 0x0d: return 1255
        case 0x01, 0x20, 0x29: return 1256
        case 0x25, 0x26, 0x27: return 1257
        case 0x2a: return 1258
        case 0x03, 0x06, 0x07, 0x09, 0x0a, 0x0b, 0x0c, 0x0f, 0x10, 0x13, 0x14,
             0x16, 0x17, 0x1d, 0x21, 0x2d, 0x36, 0x38, 0x3e, 0x41, 0x52, 0x56: return 1252
        default: return nil
        }
    }

    func decode(_ bytes: [UInt8], column: String) throws -> String {
        guard let page = codePage else { throw SQLServerError.unknownCollation(column: column, lcid: lcid, sortID: sortID) }
        let encoding: String.Encoding
        switch page {
        case 65001: encoding = .utf8
        case 1250: encoding = .windowsCP1250
        case 1251: encoding = .windowsCP1251
        case 1252: encoding = .windowsCP1252
        case 1253: encoding = .windowsCP1253
        case 1254: encoding = .windowsCP1254
        // Foundation's extended NSString encodings use the Core Foundation encoding with bit 31 set.
        case 437: encoding = .init(rawValue: 0x80000400)
        case 850: encoding = .init(rawValue: 0x80000410)
        case 1255...1258: encoding = .init(rawValue: UInt(0x80000500 + page - 1250))
        default: throw SQLServerError.unknownCollation(column: column, lcid: lcid, sortID: sortID)
        }
        guard let text = String(bytes: bytes, encoding: encoding) else { throw SQLServerError.protocolError("invalid text in column \(column)") }
        return text
    }
}
