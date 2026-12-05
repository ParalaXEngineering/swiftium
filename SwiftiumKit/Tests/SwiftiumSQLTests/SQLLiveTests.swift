import Foundation
import Testing
import SwiftiumSQL

/// Opt-in only. Credentials stay in memory; output is limited to the table name and count.
@Suite struct SQLLiveTests {
    @Test func connectionStringQuoting() throws {
        let options = try connectionOptions("Data Source=host; Initial Catalog=parts; User ID={r}}e}; Password=\"s;ec\"; Provider=SQLOLEDB.1;")
        #expect(options["data source"] == "host" && options["initial catalog"] == "parts")
        #expect(options["user id"] == "r}e" && options["password"] == "s;ec")
        #expect(throws: SQLServerError.self) { try connectionOptions("Password='unclosed") }
        #expect(throws: SQLServerError.self) { try connectionOptions("Password={closed}tail") }
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTIUM_LIVE_SQL"] != nil))
    func countFirstDbLibTable() async throws {
        guard let path = ProcessInfo.processInfo.environment["SWIFTIUM_LIVE_SQL"] else { return }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let text = String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .windowsCP1252) else {
            throw SQLServerError.protocolError("DbLib text encoding")
        }
        var section = "", connectionString: String?, schema = "dbo", table: String?, firstTableSection: String?
        for line in text.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).lowercased()
                if firstTableSection == nil, section.hasPrefix("table"), Int(section.dropFirst(5)) != nil { firstTableSection = section }
                continue
            }
            guard let equal = line.firstIndex(of: "=") else { continue }
            let key = line[..<equal].trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
            if section == "databaselinks", key == "connectionstring" { connectionString = value }
            if section == firstTableSection, key == "schemaname", !value.isEmpty { schema = value }
            if section == firstTableSection, key == "tablename" { table = value }
        }
        guard let connectionString, let table else { throw SQLServerError.protocolError("DbLib connection or first table missing") }
        let options = try connectionOptions(connectionString)
        guard let host = options["data source"], let database = options["initial catalog"], let user = options["user id"], let password = options["password"] else {
            throw SQLServerError.protocolError("DbLib SQL login fields missing")
        }
        let connection = try await SQLServerConnection.open(.init(host), login: .init(user: user, password: password), database: database, encryption: .allowUnencrypted)
        defer { connection.close() }
        let result = try await connection.query(.count(schema: schema, table: table))
        guard result.rows.count == 1, result.rows[0].count == 1, case .integer(let count) = result.rows[0][0] else {
            throw SQLServerError.protocolError("COUNT result")
        }
        print("\(table): \(count)")
    }
}

// ADO values may quote semicolons with single/double quotes or braces, doubled delimiters escape themselves.
private func connectionOptions(_ text: String) throws -> [String: String] {
    let chars = Array(text)
    var offset = 0, result: [String: String] = [:]
    while offset < chars.count {
        while offset < chars.count && (chars[offset] == ";" || chars[offset].isWhitespace) { offset += 1 }
        if offset == chars.count { break }
        let start = offset
        while offset < chars.count && chars[offset] != "=" { offset += 1 }
        guard offset < chars.count else { throw SQLServerError.protocolError("DbLib connection syntax") }
        let key = String(chars[start..<offset]).trimmingCharacters(in: .whitespaces).lowercased()
        offset += 1
        while offset < chars.count && chars[offset].isWhitespace { offset += 1 }
        var value = ""
        if offset < chars.count, [Character("\""), "'", "{"].contains(chars[offset]) {
            let end: Character = chars[offset] == "{" ? "}" : chars[offset]
            offset += 1
            var closed = false
            while offset < chars.count {
                let char = chars[offset]; offset += 1
                if char == end {
                    if offset < chars.count, chars[offset] == end { value.append(end); offset += 1 }
                    else { closed = true; break }
                } else { value.append(char) }
            }
            guard closed else { throw SQLServerError.protocolError("DbLib connection quoting") }
            while offset < chars.count && chars[offset].isWhitespace { offset += 1 }
            guard offset == chars.count || chars[offset] == ";" else { throw SQLServerError.protocolError("DbLib connection delimiter") }
        } else {
            let start = offset
            while offset < chars.count && chars[offset] != ";" { offset += 1 }
            value = String(chars[start..<offset]).trimmingCharacters(in: .whitespaces)
        }
        result[key] = value
    }
    return result
}
