import Foundation
import Testing
@testable import SwiftiumSQL

func le(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
func utf16(_ value: String) -> [UInt8] { Array(value.data(using: .utf16LittleEndian)!) }
func bstr(_ value: String) -> [UInt8] { [UInt8(value.utf16.count)] + utf16(value) }
func column(_ name: String, _ type: UInt8, _ info: [UInt8] = [], nullable: Bool = true) -> [UInt8] {
    [0, 0, 0, 0, nullable ? 1 : 0, 0, type] + info + bstr(name)
}
let western: [UInt8] = [9, 4, 0xd0, 0, 52]
let done: [UInt8] = [0xfd] + [UInt8](repeating: 0, count: 12)
let ack: [UInt8] = [0xad, 10, 0, 1, 0x74, 0, 0, 4, 0, 15, 0, 0, 0]
func message(_ number: Int, _ text: String, token: UInt8 = 0xaa) -> [UInt8] {
    let body = le(UInt64(number), 4) + [1, 16] + le(UInt64(text.utf16.count), 2) + utf16(text) + [0, 0, 1, 0, 0, 0]
    return [token] + le(UInt64(body.count), 2) + body
}
func decode(_ bytes: [UInt8]) throws -> TDSResponse {
    var response = TDSResponse(); try response.decode(TDSInput(bytes)); return response
}
func one(_ type: UInt8, info: [UInt8] = [], value: [UInt8], name: String = "value") throws -> SQLValue {
    let result = try decode([0x81, 1, 0] + column(name, type, info) + [0xd1] + value + done)
    return result.rows[0][0]
}

@Suite struct SQLCodecTests {
    @Test func preloginBytesAndRefusals() throws {
        let bytes = TDSCodec.prelogin(encryption: 1)
        #expect(bytes == [0, 0, 21, 0, 6, 1, 0, 27, 0, 1, 2, 0, 28, 0, 1, 4, 0, 29, 0, 1, 255, 15, 0, 0, 0, 0, 0, 1, 0, 0])
        #expect(try TDSCodec.preloginResponse(bytes) == 1)
        #expect(TDSCodec.prelogin(encryption: 2)[27] == 2)
        #expect(throws: SQLServerError.self) { try TDSCodec.preloginResponse([1, 0, 0, 0, 1, 255]) }
        #expect(throws: SQLServerError.self) { try TDSCodec.preloginResponse([255]) }
        #expect(throws: SQLServerError.self) { try TDSCodec.preloginResponse([1, 0, 6, 0, 1, 255, 2]) }
        var overlap = bytes; overlap[8] = 21
        #expect(throws: SQLServerError.self) { try TDSCodec.preloginResponse(overlap) }
        #expect(throws: SQLServerError.self) { try TDSCodec.preloginResponse([1, 0, 6, 0, 1, 255, 9]) }
    }

    @Test func loginLayoutAndPassword() throws {
        let bytes = try TDSCodec.login(.init(user: "sa", password: "Password"), host: "server", database: "parts")
        #expect(Array(bytes[4..<12]) == [4, 0, 0, 0x74, 0, 0x10, 0, 0])
        #expect(Array(bytes[24..<28]) == [0xe0, 3, 0, 0])
        #expect(Array(bytes[36..<48]) == [94, 0, 8, 0, 110, 0, 2, 0, 114, 0, 8, 0])
        #expect(Array(bytes[94..<114]) == utf16("Swiftiumsa"))
        #expect(Array(bytes[114..<130]) == [0xa0, 0xa5, 0xb3, 0xa5, 0x92, 0xa5, 0x92, 0xa5, 0xd2, 0xa5, 0x53, 0xa5, 0x82, 0xa5, 0xe3, 0xa5])
        // MS-TDS 4.2's example uses an empty password at offset 0x72, length zero.
        let empty = try TDSCodec.login(.init(user: "sa", password: ""), host: "", database: "")
        #expect(Array(empty[44..<48]) == [0x72, 0, 0, 0])
        #expect(TDSCodec.obfuscate("").isEmpty)
        #expect(TDSCodec.obfuscate("é") == [0x3b, 0xa5])
        #expect(try TDSInput(Array(bytes.prefix(4))).uint(4) == bytes.count)
        #expect(throws: SQLServerError.invalidLogin) { try TDSCodec.login(.init(user: String(repeating: "x", count: 129), password: ""), host: "", database: "") }
    }

    @Test func credentialsAreRedacted() throws {
        let login = SQLLogin(user: "reader", password: "test-secret")
        #expect(!String(describing: login).contains("test-secret"))
        #expect(!String(reflecting: login).contains("test-secret"))
        let encoded = try JSONEncoder().encode(login)
        #expect(String(data: encoded, encoding: .utf8) == #"{"user":"reader"}"#)
        #expect(try JSONDecoder().decode(SQLLogin.self, from: encoded).password.isEmpty)
        var response = TDSResponse()
        #expect(throws: SQLServerError.loginFailed(number: 18456, message: "bad <redacted>")) {
            try response.decode(TDSInput(message(18456, "bad test-secret") + done), password: login.password)
        }
    }

    @Test func identifiersAndBatch() throws {
        #expect(try SQLQuery.quoteIdentifier("a]; DROP TABLE x;--") == "[a]]; DROP TABLE x;--]")
        #expect(try SQLQuery.select(schema: "d]bo", table: "parts", columns: ["Name"], limit: 3).description == "SELECT TOP (3) [Name] FROM [d]]bo].[parts]")
        #expect(try SQLQuery.count(schema: "dbo", table: "parts").description == "SELECT COUNT_BIG(*) FROM [dbo].[parts]")
        #expect(SQLQuery.tables.description.contains("[INFORMATION_SCHEMA].[TABLES]"))
        #expect(SQLQuery.columns.description.contains("[INFORMATION_SCHEMA].[COLUMNS]"))
        for name in ["", "bad\0", String(repeating: "a", count: 129)] {
            #expect(throws: SQLServerError.invalidQuery) { try SQLQuery.quoteIdentifier(name) }
        }
        #expect(throws: SQLServerError.invalidQuery) { try SQLQuery.select(schema: "dbo", table: "t", limit: 0) }
        let batch = TDSCodec.batch(.tables)
        #expect(Array(batch.prefix(22)) == [22, 0, 0, 0, 18, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0])
        #expect(Array(batch.dropFirst(22)) == utf16(SQLQuery.tables.description))
    }

    @Test func endpointAndBrowser() throws {
        #expect(try SQLServerEndpoint("host").port == 1433)
        #expect(try SQLServerEndpoint("host,1500").port == 1500)
        #expect(try SQLServerEndpoint("host\\named").instance == "named")
        for name in ["", "host,", "host,0", "host,65536", "host\\", "host\\a\\b", "host,5\\named", "bad\n"] {
            #expect(throws: SQLServerError.invalidEndpoint) { try SQLServerEndpoint(name) }
        }
        #expect(TDSCodec.browserRequest("named") == [4, 110, 97, 109, 101, 100, 0])
        let text = Array("ServerName;HOST;InstanceName;named;IsClustered;No;Version;15.0;tcp;1500;;".utf8)
        #expect(try TDSCodec.browserPort([5] + le(UInt64(text.count), 2) + text, instance: "NAMED") == 1500)
        #expect(throws: SQLServerError.self) { try TDSCodec.browserPort([5, 0, 0], instance: "missing") }
    }

    @Test func packetsAndTruncation() throws {
        let packets = try TDSPacket.encode([UInt8](repeating: 1, count: 700), type: 1, size: 512)
        #expect(packets.count == 2)
        #expect(Array(packets[0].prefix(8)) == [1, 0, 2, 0, 0, 0, 1, 0])
        #expect(try TDSPacket(header: Array(packets[1].prefix(8))).end)
        #expect(throws: SQLServerError.self) { try TDSPacket(header: [4, 1, 0, 7, 0, 0, 1, 0]) }
        #expect(throws: SQLServerError.self) { try decode([0x81, 1]) }
        #expect(throws: SQLServerError.self) { try decode(done + [0]) }
    }

    @Test func integerAndBitTypes() throws {
        #expect(try one(0x30, value: [255]) == .integer(255))
        #expect(try one(0x34, value: [0xfe, 0xff]) == .integer(-2))
        #expect(try one(0x38, value: [0xfd, 0xff, 0xff, 0xff]) == .integer(-3))
        #expect(try one(0x7f, value: le(UInt64.max, 8)) == .integer(-1))
        for size in [1, 2, 4, 8] {
            #expect(try one(0x26, info: [UInt8(size)], value: [UInt8(size)] + le(42, size)) == .integer(42))
            #expect(try one(0x26, info: [UInt8(size)], value: [0]) == .null)
        }
        #expect(try one(0x32, value: [1]) == .bool(true))
        #expect(try one(0x68, info: [1], value: [1, 0]) == .bool(false))
        #expect(try one(0x68, info: [1], value: [0]) == .null)
    }
}

@Suite struct SQLValueTests {
    @Test func floatsAndDecimals() throws {
        #expect(try one(0x3b, value: le(UInt64(Float(1.5).bitPattern), 4)) == .floating(1.5))
        #expect(try one(0x3e, value: le(Double(-2.25).bitPattern, 8)) == .floating(-2.25))
        for size in [4, 8] {
            let bits = size == 4 ? UInt64(Float(2.5).bitPattern) : Double(2.5).bitPattern
            #expect(try one(0x6d, info: [UInt8(size)], value: [UInt8(size)] + le(bits, size)) == .floating(2.5))
            #expect(try one(0x6d, info: [UInt8(size)], value: [0]) == .null)
        }
        for type: UInt8 in [0x6a, 0x6c] {
            #expect(try one(type, info: [5, 9, 2], value: [5, 0, 0x39, 0x30, 0, 0]) == .decimal("-123.45"))
            #expect(try one(type, info: [5, 9, 4], value: [5, 1, 1, 0, 0, 0]) == .decimal("0.0001"))
            #expect(try one(type, info: [5, 9, 2], value: [0]) == .null)
        }
        // 10^38 - 1, stored little endian, exceeds UInt64 and Decimal's exact scale ceiling.
        let magnitude: [UInt8] = [0xff, 0xff, 0xff, 0xff, 0x3f, 0x22, 0x8a, 0x09, 0x7a, 0xc4, 0x86, 0x5a, 0xa8, 0x4c, 0x3b, 0x4b]
        #expect(try one(0x6c, info: [17, 38, 0], value: [17, 1] + magnitude) == .decimal(String(repeating: "9", count: 38)))
    }

    @Test func textPLPAndLegacyText() throws {
        for type: UInt8 in [0xa7, 0xaf] {
            #expect(try one(type, info: [20, 0] + western, value: [4, 0, 0x63, 0x61, 0x66, 0xe9]) == .text("café"))
            #expect(try one(type, info: [20, 0] + western, value: [255, 255]) == .null)
            #expect(try one(type, info: [20, 0] + western, value: [0, 0]) == .text(""))
        }
        for type: UInt8 in [0xe7, 0xef] {
            #expect(try one(type, info: [20, 0] + western, value: [4, 0] + utf16("Ωé")) == .text("Ωé"))
            #expect(try one(type, info: [20, 0] + western, value: [255, 255]) == .null)
        }
        for type: UInt8 in [0xa7, 0xe7] {
            let text: [UInt8] = type == 0xa7 ? [65, 66] : utf16("AB")
            let chunks = le(UInt64(text.count), 8) + [1, 0, 0, 0, text[0]] + le(UInt64(text.count - 1), 4) + text.dropFirst() + [0, 0, 0, 0]
            #expect(try one(type, info: [255, 255] + western, value: chunks) == .text("AB"))
            #expect(try one(type, info: [255, 255] + western, value: le(UInt64.max, 8)) == .null)
            #expect(try one(type, info: [255, 255] + western, value: le(UInt64.max - 1, 8) + [0, 0, 0, 0]) == .text(""))
        }
        for type: UInt8 in [0x23, 0x63] {
            let text: [UInt8] = type == 0x23 ? [65] : utf16("A")
            let info = le(100, 4) + western + [2] + [3, 0] + utf16("dbo") + [1, 0] + utf16("t")
            #expect(try one(type, info: info, value: [1, 0] + le(0, 8) + le(UInt64(text.count), 4) + text) == .text("A"))
            #expect(try one(type, info: info, value: [0]) == .null)
        }
    }

    @Test func datesAndGUID() throws {
        #expect(try one(0x28, value: [3, 0, 0, 0]) == .text("0001-01-01"))
        #expect(try one(0x28, value: [3] + le(693595, 3)) == .text("1900-01-01"))
        #expect(try one(0x28, value: [3] + le(3652058, 3)) == .text("9999-12-31"))
        #expect(try one(0x28, value: [0]) == .null)
        #expect(try one(0x3d, value: le(0, 4) + le(301, 4)) == .text("1900-01-01T00:00:01.003"))
        #expect(try one(0x3a, value: [1, 0, 61, 0]) == .text("1900-01-02T01:01:00.000"))
        for size in [4, 8] {
            #expect(try one(0x6f, info: [UInt8(size)], value: [0]) == .null)
            #expect(try one(0x6f, info: [UInt8(size)], value: [UInt8(size)] + le(0, size)) == .text("1900-01-01T00:00:00.000"))
        }
        for scale: UInt8 in 0...7 {
            let length = scale <= 2 ? 3 : scale <= 4 ? 4 : 5
            let factor = UInt64(pow(10.0, Double(scale)))
            let fraction = scale == 0 ? "" : "." + String(repeating: "0", count: Int(scale) - 1) + "1"
            #expect(try one(0x2a, info: [scale], value: [UInt8(length + 3)] + le(3661 * factor + (scale == 0 ? 0 : 1), length) + le(693595, 3)) == .text("1900-01-01T01:01:01" + fraction))
            #expect(try one(0x2a, info: [scale], value: [0]) == .null)
        }
        #expect(try one(0x24, info: [16], value: [16, 0x33, 0x22, 0x11, 0, 0x55, 0x44, 0x77, 0x66, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]) == .text("00112233-4455-6677-8899-aabbccddeeff"))
        #expect(try one(0x24, info: [16], value: [0]) == .null)
    }

    @Test func tokensAndMetadata() throws {
        let fields = column("number", 0x38) + column("name", 0xe7, [20, 0] + western)
        let info = message(5701, "context", token: 0xab)
        let packetEnv = [UInt8(4)] + bstr("512") + bstr("4096")
        let databaseEnv = [UInt8(1)] + bstr("parts") + bstr("master")
        let env = [0xe3] + le(UInt64(packetEnv.count), 2) + packetEnv + [0xe3] + le(UInt64(databaseEnv.count), 2) + databaseEnv + [0xe3, 8, 0, 7, 5] + western + [0]
        let rows: [UInt8] = [0xd1, 42, 0, 0, 0, 2, 0, 65, 0, 0xd2, 3]
        let tokens: [UInt8] = [0xa9, 2, 0, 1, 0, 0x79, 0, 0, 0, 0, 0xff, 1, 0] + le(0, 10) + [0xfe, 1, 0] + le(0, 10)
        let response = try decode(ack + env + info + [0x81, 2, 0] + fields + rows + tokens + done)
        #expect(response.loginAcknowledged)
        #expect(response.packetSize == 512 && response.database == "parts")
        #expect(response.messages.first?.text == "context")
        #expect(response.rows == [[.integer(42), .text("A")], [.null, .null]])
        #expect(response.columns[1].nullable && response.columns[1].maxLength == 20 && response.columns[1].collation?.codePage == 1252)
        #expect(throws: SQLServerError.loginFailed(number: 18456, message: "denied")) { try decode(message(18456, "denied") + done) }
        #expect(throws: SQLServerError.databaseUnavailable(number: 4060, message: "unavailable")) { try decode(message(4060, "unavailable") + done) }
        #expect(throws: SQLServerError.server(number: 208, message: "missing")) { try decode(message(208, "missing") + done) }
        #expect(throws: SQLServerError.self) { try decode([0xfd, 2, 0] + le(0, 10)) }
    }

    @Test func firstErrorSurvivesWhileDrainingResponse() throws {
        let input = TDSInput(message(4060, "Cannot open requested database") + message(18456, "Login failed") + done)
        var response = TDSResponse()
        #expect(throws: SQLServerError.databaseUnavailable(number: 4060, message: "Cannot open requested database")) {
            try response.decode(input)
        }
        try input.requireEnd()
    }

    @Test func mirroredDatabaseLogin() throws {
        let partner = [UInt8(13)] + bstr("mirror-é\\instance")
        let notification = partner + [0]
        let response = try decode(ack + [0xe3] + le(UInt64(notification.count), 2) + notification + done)
        #expect(response.loginAcknowledged)
        #expect(response.database == nil && response.packetSize == nil)
        for malformed in [partner, partner + [1, 0], notification + [0], [13, 2, 65, 0, 0]] {
            #expect(throws: SQLServerError.self) {
                try decode(ack + [0xe3] + le(UInt64(malformed.count), 2) + malformed + done)
            }
        }
    }

    @Test func incrementalRowsAndLimits() throws {
        let bytes = [0x81, 1, 0] + column("id", 0x38) + [0xd1, 42, 0, 0, 0, 0xd2, 1] + done
        var offset = 0, rows: [[SQLValue]] = []
        let input = TDSInput([], refill: {
            guard offset < bytes.count else { return nil }
            defer { offset += 1 }
            return [bytes[offset]]
        })
        var response = TDSResponse()
        try response.decode(input, onRow: { rows.append($0) })
        #expect(rows == [[.integer(42)], [.null]] && response.rows.isEmpty)
        #expect(throws: SQLServerError.limitExceeded) { try TDSInput([]).read(64 * 1024 * 1024 + 1) }
        #expect(throws: SQLServerError.limitExceeded) { try decode([0x81, 1, 0x10]) }
        #expect(throws: SQLServerError.self) { try decode([0x81, 0, 0, 0x81, 0, 0] + done) }
    }

    @Test func malformedAndUnsupported() throws {
        #expect(throws: SQLServerError.unsupportedType(column: "clock", type: 0x29)) { try one(0x29, info: [7], value: [], name: "clock") }
        #expect(throws: SQLServerError.unsupportedType(column: "payload", type: 0xa5)) { try one(0xa5, info: [4, 0], value: [], name: "payload") }
        #expect(throws: SQLServerError.unknownCollation(column: "name", lcid: 0xfffff, sortID: 0)) { try one(0xa7, info: [4, 0, 255, 255, 15, 0, 0], value: [], name: "name") }
        #expect(throws: SQLServerError.self) { try one(0x26, info: [3], value: [3, 0, 0, 0]) }
        #expect(throws: SQLServerError.self) { try one(0x2a, info: [8], value: [0]) }
        #expect(throws: SQLServerError.self) { try one(0x28, value: [3, 255, 255, 255]) }
        #expect(throws: SQLServerError.self) { try one(0x32, value: [2]) }
        #expect(throws: SQLServerError.self) { try one(0xe7, info: [4, 0] + western, value: [1, 0, 65]) }
        #expect(throws: SQLServerError.self) { try one(0xa7, info: [255, 255] + western, value: le(10, 8) + le(0, 4)) }
        #expect(throws: SQLServerError.self) { try decode([0xd1] + done) }
        #expect(throws: SQLServerError.self) { try decode([0x42]) }
    }

    @Test func collationCodePages() throws {
        let cases: [(UInt32, Int)] = [(0x0409, 1252), (0x080c, 1252), (0x0407, 1252), (0x0415, 1250), (0x0419, 1251), (0x0408, 1253), (0x041f, 1254), (0x040d, 1255), (0x0401, 1256), (0x0426, 1257), (0x042a, 1258), (0x04000409, 65001)]
        for (info, page) in cases { #expect(SQLCollation(info: info, sortID: 0).codePage == page) }
        #expect(try SQLCollation(info: 0x04000409, sortID: 0).decode(Array("café".utf8), column: "name") == "café")
        #expect(try SQLCollation(info: 0x040c, sortID: 52).decode([0x80, 0xe9], column: "name") == "€é")
        #expect(try SQLCollation(info: 0x0415, sortID: 0).decode([0xa3], column: "name") == "Ł")
        #expect(try SQLCollation(info: 0x040d, sortID: 0).decode([0xe0], column: "name") == "א")
        #expect(try SQLCollation(info: 0, sortID: 40).decode([0x82], column: "name") == "é")
        #expect(SQLCollation(info: 0x409, sortID: 255).codePage == nil)
        #expect(SQLCollation(info: 0xfffff, sortID: 0).codePage == nil)
    }

    @Test func fingerprintKnownAnswers() {
        #expect(SHA256Digest.hex([]) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(SHA256Digest.hex(Array("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(SHA256Digest.hex(Array(String(repeating: "a", count: 1000).utf8)) == "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }
}
