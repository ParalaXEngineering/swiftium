import Foundation

struct TDSResponse {
    var columns: [SQLColumn] = []
    var rows: [[SQLValue]] = []
    var messages: [SQLServerMessage] = []
    var packetSize: Int?
    var database: String?
    var loginAcknowledged = false

    mutating func decode(_ input: TDSInput, password: String = "", onRow: (([SQLValue]) throws -> Void)? = nil) throws {
        var hasMetadata = false, rowCount = 0
        var failure: SQLServerError?
        while true {
            let tokenType = try input.byte()
            switch tokenType {
            case 0x81:
                guard !hasMetadata else { throw SQLServerError.protocolError("multiple result sets") }
                columns = try Self.metadata(input); hasMetadata = true
            case 0xd1, 0xd2:
                guard hasMetadata, !columns.isEmpty else { throw SQLServerError.protocolError("row without metadata") }
                rowCount += 1
                guard rowCount <= 1_000_000 else { throw SQLServerError.limitExceeded }
                let bitmap = tokenType == 0xd2 ? try input.read((columns.count + 7) / 8) : []
                let row = try columns.enumerated().map { index, column in
                    if !bitmap.isEmpty, bitmap[index / 8] & (1 << (index % 8)) != 0 { return SQLValue.null }
                    return try Self.value(column, input)
                }
                if let onRow { try onRow(row) } else { rows.append(row) }
            case 0xaa, 0xab:
                let token = TDSInput(try input.read(input.ushort()))
                let number = Int(try token.uint(4)), state = try token.byte(), severity = try token.byte()
                var text = try token.usString()
                _ = try token.bString(); _ = try token.bString(); _ = try token.read(4); try token.requireEnd()
                if !password.isEmpty { text = text.replacingOccurrences(of: password, with: "<redacted>") }
                if tokenType == 0xab { messages.append(.init(number: number, severity: severity, state: state, text: text)) }
                else if failure == nil {
                    if [18456, 18452, 18470, 18486, 18487, 18488].contains(number) { failure = .loginFailed(number: number, message: text) }
                    else if [4060, 911, 916, 926, 927, 942].contains(number) { failure = .databaseUnavailable(number: number, message: text) }
                    else { failure = .server(number: number, message: text) }
                }
            case 0xfd, 0xfe, 0xff:
                let status = try input.ushort()
                _ = try input.read(10) // current command (2), row count (8), TDS 7.2+
                if status & 0x102 != 0, failure == nil { failure = .server(number: 0, message: "Request failed") }
                if status & 1 == 0 {
                    try input.requireEnd()
                    if let failure { throw failure }
                    return
                }
            case 0xad:
                let token = TDSInput(try input.read(input.ushort()))
                guard try token.byte() == 1, try token.read(4) == [0x74, 0, 0, 4] else { throw SQLServerError.protocolError("server did not acknowledge TDS 7.4") }
                _ = try token.bString(); _ = try token.read(4); try token.requireEnd()
                loginAcknowledged = true
            case 0xe3:
                let token = TDSInput(try input.read(input.ushort()))
                let kind = try token.byte()
                switch kind {
                case 1, 2, 4:
                    let value = try token.bString(); _ = try token.bString(); try token.requireEnd()
                    if kind == 1 { database = value }
                    if kind == 4 {
                        guard let size = Int(value), (512...32767).contains(size) else { throw SQLServerError.protocolError("negotiated packet size") }
                        packetSize = size
                    }
                case 7: // connection collation; columns carry their own decoding collation
                    guard try token.byte() == 5 else { throw SQLServerError.protocolError("environment collation") }
                    _ = try token.read(5); let oldLength = Int(try token.byte()); _ = try token.read(oldLength); try token.requireEnd()
                case 13: // mirroring partner notification; keep the current connection
                    _ = try token.bString()
                    guard try token.byte() == 0 else { throw SQLServerError.protocolError("mirroring partner old value") }
                    try token.requireEnd()
                case 8, 9, 10, 17: // transaction begin/commit/rollback/ended: new and old B_VARBYTE descriptors, not tracked
                    _ = try token.read(Int(try token.byte())); _ = try token.read(Int(try token.byte())); try token.requireEnd()
                case 20, 21: throw SQLServerError.protocolError("server routing is unsupported")
                default: throw SQLServerError.protocolError("unsupported environment change \(kind)")
                }
            case 0xa9: _ = try input.read(input.ushort()) // ORDER, length-prefixed column ordinals
            case 0x79: _ = try input.read(4) // RETURNSTATUS
            default: throw SQLServerError.protocolError("unsupported token")
            }
        }
    }

    static func metadata(_ input: TDSInput) throws -> [SQLColumn] {
        let count = try input.ushort()
        if count == 65535 { return [] }
        guard count <= 4096 else { throw SQLServerError.limitExceeded }
        var columns: [SQLColumn] = []
        for index in 0..<count {
            _ = try input.read(4) // user type
            let flags = try input.ushort(), type = try input.byte()
            guard flags & 0x0800 == 0 else { throw SQLServerError.protocolError("encrypted column #\(index + 1)") }
            var length = 0, precision: UInt8 = 0, scale: UInt8 = 0, collation: SQLCollation?
            switch type {
            case 0x30, 0x32: length = 1
            case 0x34: length = 2
            case 0x38, 0x3b, 0x3a, 0x7a: length = 4
            case 0x7f, 0x3e, 0x3d, 0x3c: length = 8
            case 0x26, 0x68, 0x6d, 0x6f, 0x24, 0x6e: length = Int(try input.byte())
            case 0x6a, 0x6c:
                length = Int(try input.byte()); precision = try input.byte(); scale = try input.byte()
            case 0xa7, 0xaf, 0xe7, 0xef, 0xa5, 0xad:
                length = try input.ushort()
                if [0xa7, 0xaf, 0xe7, 0xef].contains(type) { collation = .init(info: UInt32(try input.uint(4)), sortID: try input.byte()) }
            case 0x23, 0x63, 0x22:
                length = Int(try input.uint(4))
                if type != 0x22 { collation = .init(info: UInt32(try input.uint(4)), sortID: try input.byte()) }
                let parts = try input.byte()
                guard parts <= 4 else { throw SQLServerError.protocolError("text table name") }
                for _ in 0..<parts { _ = try input.usString() }
            case 0x28: length = 3
            case 0x29, 0x2a, 0x2b:
                scale = try input.byte(); length = (scale <= 2 ? 3 : scale <= 4 ? 4 : 5) + (type == 0x29 ? 0 : type == 0x2a ? 3 : 5)
            default: throw SQLServerError.unsupportedType(column: "#\(index + 1)", type: type)
            }
            let name = try input.bString()
            guard ![0xa5, 0xad, 0x22, 0x3c, 0x7a, 0x6e, 0x29, 0x2b].contains(type) else { throw SQLServerError.unsupportedType(column: name, type: type) }
            let column = SQLColumn(name: name, type: type, nullable: flags & 1 != 0, collation: collation, maxLength: length, precision: precision, scale: scale)
            try validate(column)
            columns.append(column)
        }
        return columns
    }

    static func validate(_ column: SQLColumn) throws {
        let length = column.maxLength
        var valid = true
        switch column.type {
        case 0x26: valid = [1, 2, 4, 8].contains(length)
        case 0x68: valid = length == 1
        case 0x6d: valid = [4, 8].contains(length)
        case 0x6f: valid = [4, 8].contains(length)
        case 0x24: valid = length == 16
        case 0x6a, 0x6c:
            valid = (1...38).contains(column.precision) && column.scale <= column.precision && [5, 9, 13, 17].contains(length)
        case 0x2a: valid = column.scale <= 7
        case 0xaf: valid = length > 0 && length <= 8000
        case 0xef: valid = length > 0 && length <= 8000 && length % 2 == 0
        case 0xa7: valid = length > 0 && (length <= 8000 || length == 65535)
        case 0xe7: valid = length > 0 && ((length <= 8000 && length % 2 == 0) || length == 65535)
        default: break
        }
        guard valid else { throw SQLServerError.protocolError("invalid type metadata in column \(column.name)") }
        if [0xa7, 0xaf, 0x23].contains(column.type), let collation = column.collation, collation.codePage == nil {
            throw SQLServerError.unknownCollation(column: column.name, lcid: collation.lcid, sortID: collation.sortID)
        }
    }

    static func value(_ column: SQLColumn, _ input: TDSInput) throws -> SQLValue {
        let type = column.type
        var bytes: [UInt8]
        if [0xa7, 0xaf, 0xe7, 0xef].contains(type) {
            if column.maxLength == 65535 {
                let total = try input.uint(8)
                if total == UInt64.max { return .null }
                guard total == UInt64.max - 1 || total <= 64 * 1024 * 1024 else { throw SQLServerError.limitExceeded }
                bytes = []
                while true {
                    let length = Int(try input.uint(4))
                    if length == 0 { break }
                    guard length <= 64 * 1024 * 1024 - bytes.count else { throw SQLServerError.limitExceeded }
                    bytes += try input.read(length)
                }
                guard total == UInt64.max - 1 || total == bytes.count else { throw SQLServerError.protocolError("PLP total in column \(column.name)") }
            } else {
                let length = try input.ushort()
                if length == 65535 { return .null }
                guard length <= column.maxLength else { throw SQLServerError.protocolError("text length in column \(column.name)") }
                bytes = try input.read(length)
            }
        } else if [0x23, 0x63].contains(type) {
            let pointerLength = Int(try input.byte())
            if pointerLength == 0 { return .null }
            _ = try input.read(pointerLength); _ = try input.read(8) // text pointer and timestamp
            let length = Int(try input.uint(4))
            guard length <= column.maxLength else { throw SQLServerError.protocolError("text length in column \(column.name)") }
            bytes = try input.read(length)
        } else if [0x26, 0x68, 0x6d, 0x6f, 0x24, 0x6a, 0x6c, 0x28, 0x2a].contains(type) {
            let length = Int(try input.byte())
            if length == 0 { return .null }
            guard length == column.maxLength else { throw SQLServerError.protocolError("value length in column \(column.name)") }
            bytes = try input.read(length)
        } else { bytes = try input.read(column.maxLength) }
        let data = TDSInput(bytes)
        switch type {
        case 0x30, 0x34, 0x38, 0x7f, 0x26:
            let bits = try data.uint(bytes.count)
            if bytes.count == 1 { return .integer(Int64(bits)) }
            let shift = 64 - bytes.count * 8
            return .integer(Int64(bitPattern: bits << shift) >> shift)
        case 0x32, 0x68:
            guard bytes[0] <= 1 else { throw SQLServerError.protocolError("bit in column \(column.name)") }
            return .bool(bytes[0] != 0)
        case 0x3b, 0x3e, 0x6d:
            let bits = try data.uint(bytes.count)
            return .floating(bytes.count == 4 ? Double(Float(bitPattern: UInt32(bits))) : Double(bitPattern: bits))
        case 0x6a, 0x6c:
            guard bytes[0] <= 1 else { throw SQLServerError.protocolError("decimal sign") }
            var digits = [0]
            for byte in bytes.dropFirst().reversed() {
                var carry = Int(byte)
                for index in digits.indices { let v = digits[index] * 256 + carry; digits[index] = v % 10; carry = v / 10 }
                while carry > 0 { digits.append(carry % 10); carry /= 10 }
            }
            var text = digits.reversed().map(String.init).joined()
            guard text.count <= column.precision else { throw SQLServerError.protocolError("decimal precision") }
            let scale = Int(column.scale)
            if scale > 0 {
                text = String(repeating: "0", count: max(0, scale + 1 - text.count)) + text
                text.insert(".", at: text.index(text.endIndex, offsetBy: -scale))
            }
            return .decimal((bytes[0] == 0 && digits.contains(where: { $0 != 0 }) ? "-" : "") + text)
        case 0xa7, 0xaf, 0x23:
            guard let collation = column.collation else { throw SQLServerError.protocolError("missing collation") }
            return try .text(collation.decode(bytes, column: column.name))
        case 0xe7, 0xef, 0x63:
            guard bytes.count % 2 == 0, let text = String(bytes: bytes, encoding: .utf16LittleEndian) else { throw SQLServerError.protocolError("invalid Unicode in column \(column.name)") }
            return .text(text)
        case 0x24:
            let order = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15]
            let hex = order.map { String(format: "%02x", bytes[$0]) }
            return .text(hex[0..<4].joined() + "-" + hex[4..<6].joined() + "-" + hex[6..<8].joined() + "-" + hex[8..<10].joined() + "-" + hex[10..<16].joined())
        case 0x28: return try .text(date(days: Int(data.uint(3))))
        case 0x2a:
            let time = try data.uint(bytes.count - 3), days = Int(try data.uint(3))
            let factor = UInt64(pow(10.0, Double(column.scale)))
            guard time < 86400 * factor else { throw SQLServerError.protocolError("datetime2 time") }
            return try .text(date(days: days) + "T" + clock(seconds: time / factor, fraction: time % factor, scale: Int(column.scale)))
        case 0x3d, 0x3a, 0x6f:
            let days: Int, milliseconds: UInt64
            if bytes.count == 4 { days = Int(try data.uint(2)); milliseconds = try data.uint(2) * 60000 }
            else { days = Int(Int32(bitPattern: UInt32(try data.uint(4)))); milliseconds = (try data.uint(4) * 1000 + 150) / 300 }
            guard milliseconds < 86400000 else { throw SQLServerError.protocolError("datetime time") }
            return try .text(date(days: 693595 + days) + "T" + clock(seconds: milliseconds / 1000, fraction: milliseconds % 1000, scale: 3))
        default: throw SQLServerError.unsupportedType(column: column.name, type: type)
        }
    }

    private static func date(days: Int) throws -> String {
        guard (0...3652058).contains(days) else { throw SQLServerError.protocolError("date range") }
        func before(_ year: Int) -> Int {
            let y = year - 1
            return y * 365 + y / 4 - y / 100 + y / 400
        }
        var year = days / 365 + 1
        while before(year) > days { year -= 1 }
        var day = days - before(year), month = 1
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        while day >= lengths[month - 1] { day -= lengths[month - 1]; month += 1 }
        return String(format: "%04d-%02d-%02d", year, month, day + 1)
    }
    private static func clock(seconds: UInt64, fraction: UInt64, scale: Int) -> String {
        let time = String(format: "%02d:%02d:%02d", Int(seconds / 3600), Int(seconds / 60 % 60), Int(seconds % 60))
        return scale == 0 ? time : time + "." + String(format: "%0*llu", scale, fraction)
    }
}
