import Foundation

/// A bounded cursor whose refill is one TDS packet, so rows may cross packet boundaries.
final class TDSInput {
    private var bytes: [UInt8]
    private var offset = 0
    private let refill: (() throws -> [UInt8]?)?
    private(set) var consumed = 0
    init(_ bytes: [UInt8], refill: (() throws -> [UInt8]?)? = nil) { self.bytes = bytes; self.refill = refill }
    func read(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= 64 * 1024 * 1024, consumed <= 64 * 1024 * 1024 - count else { throw SQLServerError.limitExceeded }
        var result: [UInt8] = []
        result.reserveCapacity(count)
        while result.count < count {
            if offset == bytes.count {
                guard let next = try refill?(), !next.isEmpty else { throw SQLServerError.protocolError("truncated token") }
                bytes = next; offset = 0
            }
            let end = min(bytes.count, offset + count - result.count)
            result.append(contentsOf: bytes[offset..<end]); offset = end
        }
        consumed += count
        return result
    }
    func byte() throws -> UInt8 { try read(1)[0] }
    func uint(_ count: Int) throws -> UInt64 {
        try read(count).enumerated().reduce(0) { $0 | UInt64($1.element) << ($1.offset * 8) }
    }
    func ushort() throws -> Int { Int(try uint(2)) }
    func unicode(_ count: Int) throws -> String {
        guard let text = String(bytes: try read(count * 2), encoding: .utf16LittleEndian) else {
            throw SQLServerError.protocolError("invalid UTF-16")
        }
        return text
    }
    func bString() throws -> String { try unicode(Int(byte())) }
    func usString() throws -> String { try unicode(ushort()) }
    func requireEnd() throws {
        guard offset == bytes.count, try refill?() == nil else { throw SQLServerError.protocolError("unexpected trailing data") }
    }
}

extension Array where Element == UInt8 {
    mutating func le(_ value: UInt64, _ count: Int) { for i in 0..<count { append(UInt8(truncatingIfNeeded: value >> (i * 8))) } }
    mutating func put(_ value: UInt64, at offset: Int, count: Int) {
        for i in 0..<count { self[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }
}

struct TDSPacket {
    let type: UInt8
    let end: Bool
    let length: Int
    init(header: [UInt8]) throws {
        guard header.count == 8, header[1] & ~UInt8(1) == 0, header[7] == 0 else { throw SQLServerError.protocolError("packet header") }
        type = header[0]; end = header[1] & 1 != 0
        length = Int(header[2]) * 256 + Int(header[3])
        guard (9...65535).contains(length) else { throw SQLServerError.protocolError("packet length") }
    }
    static func encode(_ payload: [UInt8], type: UInt8, size: Int = 4096) throws -> [[UInt8]] {
        guard (512...32767).contains(size), !payload.isEmpty else { throw SQLServerError.protocolError("outgoing packet size") }
        return stride(from: 0, to: payload.count, by: size - 8).enumerated().map { index, offset in
            let end = min(payload.count, offset + size - 8), length = end - offset + 8
            return [type, end == payload.count ? 1 : 0, UInt8(length >> 8), UInt8(length & 255), 0, 0, UInt8(truncatingIfNeeded: index + 1), 0] + payload[offset..<end]
        }
    }
}

enum TDSCodec {
    static func prelogin(encryption: UInt8, instance: String? = nil) -> [UInt8] {
        let values: [(UInt8, [UInt8])] = [(0, [15, 0, 0, 0, 0, 0]), (1, [encryption]), (2, Array((instance ?? "").utf8) + [0]), (4, [0])]
        var table: [UInt8] = [], payload: [UInt8] = []
        let start = values.count * 5 + 1
        for (token, data) in values {
            let offset = start + payload.count
            table += [token, UInt8(offset >> 8), UInt8(offset & 255), UInt8(data.count >> 8), UInt8(data.count & 255)]
            payload += data
        }
        return table + [255] + payload
    }
    static func preloginResponse(_ bytes: [UInt8]) throws -> UInt8 {
        let cursor = TDSInput(bytes)
        var entries: [(UInt8, Int, Int)] = []
        while true {
            let token = try cursor.byte()
            if token == 255 { break }
            let offset = Int(try cursor.byte()) * 256 + Int(try cursor.byte())
            let length = Int(try cursor.byte()) * 256 + Int(try cursor.byte())
            guard entries.count < 32, !entries.contains(where: { $0.0 == token }) else { throw SQLServerError.protocolError("PRELOGIN options") }
            entries.append((token, offset, length))
        }
        guard entries.first?.0 == 0, entries.first?.2 == 6 else { throw SQLServerError.protocolError("missing PRELOGIN version") }
        let ranges = entries.filter { $0.2 > 0 }.sorted { $0.1 < $1.1 }
        for (previous, next) in zip(ranges, ranges.dropFirst()) {
            guard previous.1 + previous.2 <= next.1 else { throw SQLServerError.protocolError("overlapping PRELOGIN options") }
        }
        var encryption: UInt8?
        for (token, offset, length) in entries {
            guard offset >= cursor.consumed, offset <= bytes.count, length <= bytes.count - offset else { throw SQLServerError.protocolError("PRELOGIN offset") }
            if token == 1 {
                guard length == 1, bytes[offset] <= 3 else { throw SQLServerError.protocolError("PRELOGIN encryption") }
                encryption = bytes[offset]
            }
            if token == 2, length > 0, bytes[offset] != 0 { throw SQLServerError.protocolError("instance mismatch") }
            if token == 6, length > 0, bytes[offset] != 0 { throw SQLServerError.protocolError("federated authentication required") }
        }
        guard let encryption else { throw SQLServerError.protocolError("missing PRELOGIN encryption") }
        return encryption
    }
    static func obfuscate(_ password: String) -> [UInt8] {
        Array(password.data(using: .utf16LittleEndian)!).map { (($0 << 4) | ($0 >> 4)) ^ 0xa5 }
    }
    static func login(_ login: SQLLogin, host: String, database: String, packetSize: Int = 4096) throws -> [UInt8] {
        let fields = ["Swiftium", login.user, login.password, "Swiftium", host, "", "Swiftium", "", database]
        guard fields.allSatisfy({ $0.utf16.count <= 128 && !$0.contains("\0") }), (512...32767).contains(packetSize) else { throw SQLServerError.invalidLogin }
        var bytes = [UInt8](repeating: 0, count: 94)
        bytes.put(0x74000004, at: 4, count: 4)
        bytes.put(UInt64(packetSize), at: 8, count: 4)
        bytes[24] = 0xe0 // use database, fatal database failure, language notification
        bytes[25] = 0x03 // language fatal, ODBC
        bytes[27] = 0 // no extensions, recovery, integrated auth or change password
        bytes.put(0x0409, at: 32, count: 4)
        for (index, field) in fields.enumerated() {
            bytes.put(UInt64(bytes.count), at: 36 + index * 4, count: 2)
            bytes.put(UInt64(field.utf16.count), at: 38 + index * 4, count: 2)
            bytes += index == 2 ? obfuscate(field) : Array(field.data(using: .utf16LittleEndian)!)
        }
        // Empty SSPI, attach DB and change-password fields still carry end offsets.
        for offset in [78, 82, 86] { bytes.put(UInt64(bytes.count), at: offset, count: 2) }
        bytes.put(UInt64(bytes.count), at: 0, count: 4)
        return bytes
    }
    static func batch(_ query: SQLQuery) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.le(22, 4); bytes.le(18, 4); bytes.le(2, 2)
        // Descriptor 0 stays valid: each write batch begins and ends its own transaction, so the server's descriptors are not tracked.
        bytes.le(0, 8); bytes.le(1, 4) // auto-commit transaction descriptor, one outstanding request
        bytes += query.text.data(using: .utf16LittleEndian)!
        return bytes
    }
    static func browserRequest(_ instance: String) -> [UInt8] { [4] + Array(instance.utf8) + [0] }
    static func browserPort(_ bytes: [UInt8], instance: String) throws -> UInt16 {
        guard bytes.count >= 3, bytes[0] == 5, Int(bytes[1]) + Int(bytes[2]) * 256 == bytes.count - 3,
              let text = String(bytes: bytes.dropFirst(3), encoding: .ascii) else { throw SQLServerError.protocolError("SQL Browser response") }
        for record in text.components(separatedBy: ";;") {
            let fields = record.components(separatedBy: ";")
            var values: [String: String] = [:]
            for index in stride(from: 0, to: fields.count - 1, by: 2) { values[fields[index].lowercased()] = fields[index + 1] }
            if values["instancename"]?.caseInsensitiveCompare(instance) == .orderedSame,
               let value = values["tcp"], let port = UInt16(value), port > 0 { return port }
        }
        throw SQLServerError.protocolError("SQL Browser did not return an instance TCP port")
    }
}
