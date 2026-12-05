import Foundation

/// Original DbLib bytes. The supported edits (owner decisions D1, 2026-11-08) splice ASCII values in place: every other byte
/// (connection string, unknown keys and sections, comments, key spelling, whitespace, BOM, line ends, encoding) stays as read.
/// Sections and mappings are named as `DbLibDefinition` names them (`table2`, `fieldmap7`), never by position.
public struct DbLibText: Sendable, Equatable {
    public let originalData: Data
    public init(originalData: Data) { self.originalData = originalData }
}

public enum DbLibEdit: Sendable, Equatable {
    case renameParameter(mapping: String, to: String)
    case setVisibleOnAdd(mapping: String, Bool)
    case setTableEnabled(table: String, Bool)
    /// The mapping's `FieldType` becomes 0 and the table's other key mappings become 1.
    case setKeyField(table: String, mapping: String)
    /// The mapping reads another column of its table: `FieldName` and `FieldNameOnly` change. A reserved or key mapping may move too.
    case remapField(mapping: String, column: String)
    /// A new `[FieldMap<N>]` (N = highest + 1) after the last field map, `FieldType=1`. `parameter` is a plain name or a known reserved one.
    case addFieldMap(table: String, column: String, parameter: String)
    /// Removes the section; later `[FieldMap<k>]` headers become `k-1` (numbering stays contiguous). The key mapping is refused.
    case removeFieldMap(mapping: String)
    /// The table's custom `UserWhereText` names column `from` (bracketed, double-quoted or bare, outside string literals): it names `to` instead.
    case renameInUserWhere(table: String, from: String, to: String)
    /// B1906: the SQL Server fields of `[DatabaseLinks] ConnectionString` (Home's Connection sheet). Only the values of the key the reader
    /// uses for each field are replaced (a missing one is appended); every other key and byte of the string stays.
    case setConnection(DbLibConnectionFields)
}

/// The connection-string fields Home's Connection sheet edits. `server` is the `Data Source` without its port (host or host\instance, a
/// `tcp:` prefix kept); `password` nil keeps the file's password and is never read out of a file. Descriptions are redacted.
public struct DbLibConnectionFields: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var server: String
    public var port: Int?
    public var database: String
    public var user: String
    public var password: String?
    public init(server: String, port: Int? = nil, database: String, user: String, password: String? = nil) {
        self.server = server; self.port = port; self.database = database; self.user = user; self.password = password
    }
    /// The `Data Source` value these fields write.
    public var source: String { server + (port.map { ",\($0)" } ?? "") }
    public var description: String { "DbLibConnectionFields(<redacted>)" }
    public var debugDescription: String { description }
}

/// One changed value: lower-cased section and key as the reader names them; `old` is nil for an inserted pair or line.
/// A removed or renumbered field map reports key `section`: `old` is its name, `new` its new name or empty.
public struct DbLibChange: Codable, Equatable, Sendable {
    public let section, key: String
    public let old: String?
    public let new: String
}

public enum DbLibWriteError: Error, Equatable, Sendable, CustomStringConvertible {
    case refused(String)
    public var description: String { switch self { case let .refused(reason): "DbLib edit refused: \(reason)" } }
}

extension DbLibText {
    public func applying(_ edit: DbLibEdit) throws(DbLibWriteError) -> (text: DbLibText, changes: [DbLibChange]) {
        let file = try ParsedDbLib(originalData)
        var splices: [(range: Range<Int>, bytes: String)] = [], changes: [DbLibChange] = []
        func replace(_ section: ParsedDbLib.Section, _ key: String, _ range: Range<Int>, with value: String) {
            splices.append((range, value)); changes.append(.init(section: section.name, key: key, old: file.text(range), new: value))
        }
        switch edit {
        case let .renameParameter(mappingName, name):
            try Self.validate(name)
            let mapping = try file.section(mappingName, prefix: "fieldmap")
            guard let parameter = try file.pair("parametername", in: mapping) else { throw .refused("\(mappingName) has no ParameterName") }
            let old = file.text(parameter)
            guard !old.hasPrefix("[") else { throw .refused("reserved bracketed fields keep their names") }
            guard old != name else { throw .refused("\(mappingName) is already named \(name)") }
            guard let table = try file.tableNameOnly(of: mapping) else { throw .refused("\(mappingName) has no TableNameOnly") }
            for other in file.sections where other.name != mapping.name && other.name.hasPrefix("fieldmap") {
                guard try file.tableNameOnly(of: other) == table else { continue }
                if try file.pairs("parametername", in: other).contains(where: { file.text($0).caseInsensitiveCompare(name) == .orderedSame }) {
                    throw .refused("another mapping of the table already uses parameter \(name)")
                }
            }
            replace(mapping, "parametername", parameter, with: name)
        case let .setVisibleOnAdd(mappingName, visible):
            let mapping = try file.section(mappingName, prefix: "fieldmap"), value = visible ? "True" : "False"
            if let pair = try file.pair("visibleonadd", in: mapping) {
                guard file.text(pair).caseInsensitiveCompare(value) != .orderedSame else { throw .refused("VisibleOnAdd is already \(value)") }
                replace(mapping, "visibleonadd", pair, with: value)
            } else {
                guard visible else { throw .refused("VisibleOnAdd is already False (the default)") }
                // Guess (owner specimen 2): Altium's own placement of an added VisibleOnAdd pair; right after ParameterName.
                guard let parameter = try file.pair("parametername", in: mapping) else { throw .refused("\(mappingName) has no ParameterName") }
                splices.append((parameter.upperBound..<parameter.upperBound, "|VisibleOnAdd=True"))
                changes.append(.init(section: mapping.name, key: "visibleonadd", old: nil, new: value))
            }
        case let .setTableEnabled(tableName, enabled):
            let table = try file.section(tableName, prefix: "table"), value = enabled ? "True" : "False"
            if let entry = try file.entry("enabled", in: table) {
                guard file.text(entry.value).caseInsensitiveCompare(value) != .orderedSame else { throw .refused("Enabled is already \(value)") }
                replace(table, "enabled", entry.value, with: value)
            } else {
                guard !enabled else { throw .refused("Enabled is already True (the default)") }
                // Guess (owner specimen 6): Altium's own placement of an added Enabled line; right after TableName.
                guard let name = try file.entry("tablename", in: table) else { throw .refused("\(tableName) has no TableName") }
                guard !name.terminator.isEmpty else { throw .refused("TableName is the last line and has no line end") }
                splices.append((name.lineEnd..<name.lineEnd, "Enabled=False" + name.terminator))
                changes.append(.init(section: table.name, key: "enabled", old: nil, new: value))
            }
        case let .remapField(mappingName, column):
            try Self.validate(column)
            let mapping = try file.section(mappingName, prefix: "fieldmap")
            guard let table = try file.tableNameOnly(of: mapping) else { throw .refused("\(mappingName) has no TableNameOnly") }
            try Self.validateTableName(table)
            guard let field = try file.pair("fieldname", in: mapping), let only = try file.pair("fieldnameonly", in: mapping) else { throw .refused("\(mappingName) has no FieldName or FieldNameOnly") }
            guard file.text(only) != column else { throw .refused("\(mappingName) already reads \(column)") }
            try file.refuseUsed(field: column, parameter: nil, table: table, except: mapping.name)
            replace(mapping, "fieldname", field, with: table + "." + column)
            replace(mapping, "fieldnameonly", only, with: column)
        case let .addFieldMap(tableName, column, parameter):
            try Self.validate(column)
            if !Self.isKnownReserved(parameter) { try Self.validate(parameter) }
            let table = try file.section(tableName, prefix: "table")
            guard let nameEntry = try file.entry("tablename", in: table), case let name = file.text(nameEntry.value), !name.isEmpty else { throw .refused("\(tableName) has no TableName") }
            try Self.validateTableName(name)
            try file.refuseUsed(field: column, parameter: parameter, table: name, except: nil)
            let maps = file.sections.filter { $0.name.hasPrefix("fieldmap") }
            var highest = 0
            for map in maps { highest = max(highest, try file.number(of: map)) }
            let section = "FieldMap\(highest + 1)"
            let pairs = [("FieldName", name + "." + column), ("TableNameOnly", name), ("FieldNameOnly", column), ("FieldType", "1"), ("ParameterName", parameter), ("AddMode", "0"), ("RemoveMode", "0"), ("UpdateMode", "0")]
            let options = pairs.map { $0.0 + "=" + $0.1 }.joined(separator: "|")
            // Guess: Altium's own placement, numbering and pair order of an added
            // mapping; after the last field map (or the last table), pairs as in the samples, VisibleOnAdd left to its default.
            guard let after = maps.last ?? file.sections.last(where: { $0.name.hasPrefix("table") }) else { throw .refused("no [Table] section") }
            let end = after.end, feed = file.lineFeed
            // A file without a final line end stays without one, and the line before it keeps its bytes.
            let body = "[\(section)]" + feed + "Options=" + options
            splices.append((end..<end, file.endsWithLineEnd(end) ? body + feed : feed + body))
            changes += pairs.map { .init(section: section.lowercased(), key: $0.0.lowercased(), old: nil, new: $0.1) }
        case let .removeFieldMap(mappingName):
            let mapping = try file.section(mappingName, prefix: "fieldmap")
            guard try file.pair("fieldtype", in: mapping).map({ file.text($0) != "0" }) ?? true else { throw .refused("\(mappingName) is the key field: choose another key field first") }
            let number = try file.number(of: mapping)
            splices.append((mapping.header.lowerBound..<mapping.end, ""))
            changes.append(.init(section: mapping.name, key: "section", old: mapping.name, new: ""))
            for other in file.sections where other.name.hasPrefix("fieldmap") {
                let own = try file.number(of: other)
                guard own > number else { continue }
                // Guess: only the digits of a later header change; Altium's own renumbering is unconfirmed.
                splices.append((other.digits, String(own - 1)))
                changes.append(.init(section: other.name, key: "section", old: other.name, new: "fieldmap\(own - 1)"))
            }
        case let .renameInUserWhere(tableName, from, to):
            try Self.validate(to)
            let table = try file.section(tableName, prefix: "table")
            guard try file.entry("userwheretext_sha256", in: table) == nil else { throw .refused("\(tableName) stores a hash of its UserWhereText, which would no longer match") }
            guard let entry = try file.entry("userwheretext", in: table) else { throw .refused("\(tableName) has no UserWhereText") }
            let old = file.text(entry.value)
            guard old.unicodeScalars.allSatisfy(\.isASCII) else { throw .refused("\(tableName) UserWhereText is not ASCII") }
            guard let new = Self.renamingIdentifier(in: old, from: from, to: to) else { throw .refused("\(tableName) UserWhereText does not name \(from)") }
            replace(table, "userwheretext", entry.value, with: new)
        case let .setKeyField(tableName, mappingName):
            let table = try file.section(tableName, prefix: "table"), mapping = try file.section(mappingName, prefix: "fieldmap")
            guard let nameEntry = try file.entry("tablename", in: table), case let name = file.text(nameEntry.value), !name.isEmpty else {
                throw .refused("\(tableName) has no TableName")
            }
            guard try file.tableNameOnly(of: mapping) == name else { throw .refused("\(mappingName) belongs to another table") }
            guard try file.pair("parametername", in: mapping).map({ !file.text($0).hasPrefix("[") }) ?? true else {
                throw .refused("a reserved bracketed field cannot be the key field")
            }
            guard let chosen = try file.pair("fieldtype", in: mapping) else { throw .refused("\(mappingName) has no FieldType") }
            guard file.text(chosen) != "0" else { throw .refused("\(mappingName) is already the key field") }
            replace(mapping, "fieldtype", chosen, with: "0")
            for other in file.sections where other.name != mapping.name && other.name.hasPrefix("fieldmap") {
                guard try file.tableNameOnly(of: other) == name, let type = try file.pair("fieldtype", in: other), file.text(type) == "0" else { continue }
                replace(other, "fieldtype", type, with: "1")
            }
        case let .setConnection(fields):
            try Self.validate(fields)
            let (entry, pairs) = try file.connection()
            var appended: [String] = []
            for (index, value) in [fields.source, fields.database, fields.user, fields.password].enumerated() {
                guard let value else { continue }
                if let pair = try Self.connectionPair(pairs, index) {
                    if pair.text != value { splices.append((pair.value, Self.connectionValue(value))) }
                } else { appended.append(Self.connectionKeys[index].name + "=" + Self.connectionValue(value)) }
            }
            if !appended.isEmpty {
                let end = entry.value.upperBound, open = entry.value.isEmpty || file.bytes[end - 1] == UInt8(ascii: ";")
                splices.append((end..<end, (open ? "" : ";") + appended.joined(separator: ";")))
            }
            guard !splices.isEmpty else { throw .refused("the connection is unchanged") }
            // Never the values: the string holds the login.
            changes.append(.init(section: "databaselinks", key: "connectionstring", old: "(hidden)", new: "(hidden)"))
        }
        var bytes = originalData
        for splice in splices.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            bytes.replaceSubrange(splice.range.lowerBound + originalData.startIndex..<splice.range.upperBound + originalData.startIndex, with: Data(splice.bytes.utf8))
        }
        let text = DbLibText(originalData: bytes)
        if case let .setConnection(fields) = edit {
            let read = try text.connectionFields(includingPassword: true)
            guard read.source == fields.source, read.database == fields.database, read.user == fields.user, fields.password.map({ $0 == read.password }) ?? true else {
                throw .refused("the edited connection does not read back as intended")
            }
        }
        return (text, changes)
    }

    /// The connection fields of `[DatabaseLinks] ConnectionString` (password nil): what Home's Connection sheet starts from.
    public func connectionFields() throws(DbLibWriteError) -> DbLibConnectionFields { try connectionFields(includingPassword: false) }
    private func connectionFields(includingPassword: Bool) throws(DbLibWriteError) -> DbLibConnectionFields {
        let (_, pairs) = try ParsedDbLib(originalData).connection()
        var values: [String?] = []
        for index in Self.connectionKeys.indices { values.append(try Self.connectionPair(pairs, index)?.text) }
        // `SQLServerEndpoint`: host[\instance] or host,port; a port only without an instance.
        var server = values[0] ?? "", port: Int?
        if !server.contains("\\"), let comma = server.lastIndex(of: ","), let number = UInt16(server[server.index(after: comma)...]), number > 0 {
            port = Int(number); server = String(server[..<comma])
        }
        return .init(server: server, port: port, database: values[1] ?? "", user: values[2] ?? "", password: includingPassword ? values[3] : nil)
    }
    /// The fields, in `setConnection` order, with the keys `DbLibConnection` accepts (the first one present is the one it reads).
    private static let connectionKeys: [(name: String, aliases: [String])] = [
        ("Data Source", ["data source", "server", "address"]), ("Initial Catalog", ["initial catalog", "database"]), ("User ID", ["user id", "uid"]), ("Password", ["password", "pwd"]),
    ]
    private static func connectionPair(_ pairs: [ParsedDbLib.ConnectionPair], _ index: Int) throws(DbLibWriteError) -> ParsedDbLib.ConnectionPair? {
        guard let key = connectionKeys[index].aliases.first(where: { alias in pairs.contains { $0.key == alias } }) else { return nil }
        let matches = pairs.filter { $0.key == key }
        guard matches.count == 1 else { throw .refused("the connection string repeats \(key)") }
        return matches[0]
    }
    /// A value as the connection string reader takes it back: bare, or double-quoted (inner quotes doubled) when it holds `;`, starts
    /// with a quote or brace, or has edge spaces.
    private static func connectionValue(_ value: String) -> String {
        let bare = !value.contains(";") && !value.hasPrefix("\"") && !value.hasPrefix("'") && !value.hasPrefix("{") && value.trimmingCharacters(in: .whitespaces) == value
        return bare ? value : "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    /// Printable ASCII (the DbLib's encoding is unknown; non-ASCII waits for a specimen); server, database and user non-empty.
    private static func validate(_ fields: DbLibConnectionFields) throws(DbLibWriteError) {
        for (name, value) in [("server", fields.server), ("database", fields.database), ("user", fields.user), ("password", fields.password ?? "")] {
            guard value.unicodeScalars.allSatisfy({ (0x20...0x7e).contains($0.value) }) else { throw .refused("the \(name) must be printable ASCII") }
            guard name == "password" || !value.trimmingCharacters(in: .whitespaces).isEmpty else { throw .refused("the \(name) is empty") }
        }
        guard !fields.server.contains(","), !fields.server.contains(";") else { throw .refused("the server cannot contain , or ; (the port has its own field)") }
        if let port = fields.port {
            guard (1...65535).contains(port) else { throw .refused("the port must be 1 to 65535") }
            guard !fields.server.contains("\\") else { throw .refused("a named instance (server\\instance) takes no port") }
        }
    }

    /// `sql` with identifier `from` (case-insensitive, whole identifier) renamed to `to`, outside single-quoted literals and comments; nil when it does not occur.
    /// Bracketed and double-quoted forms keep their quoting; a bare one stays bare when `to` is a plain word, else becomes `[to]`.
    public static func renamingIdentifier(in sql: String, from: String, to: String) -> String? {
        let chars = Array(sql), wanted = from.lowercased()
        func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) || c == "_" || c == "@" || c == "#" || c == "$" }
        let plain = to.allSatisfy(word) && !(to.first?.isNumber ?? true)
        var out = "", i = 0, hit = false
        while i < chars.count {
            let c = chars[i]
            if c == "-", i + 1 < chars.count, chars[i + 1] == "-" {
                let end = chars[i...].firstIndex { $0 == "\n" || $0 == "\r" } ?? chars.count
                out += String(chars[i..<end]); i = end
            } else if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                var j = i + 2
                while j + 1 < chars.count, !(chars[j] == "*" && chars[j + 1] == "/") { j += 1 }
                let end = min(j + 2, chars.count)
                out += String(chars[i..<end]); i = end
            } else if c == "'" {
                var j = i + 1
                while j < chars.count { if chars[j] == "'" { if j + 1 < chars.count, chars[j + 1] == "'" { j += 2; continue }; break }; j += 1 }
                out += String(chars[i..<min(j + 1, chars.count)]); i = j + 1
            } else if c == "[" || c == "\"", let close = chars[(i + 1)...].firstIndex(of: c == "[" ? "]" : "\"") {
                let name = String(chars[(i + 1)..<close])
                if name.lowercased() == wanted { out += c == "[" ? "[\(to)]" : "\"\(to)\""; hit = true } else { out += String(chars[i...close]) }
                i = close + 1
            } else if word(c) {
                var j = i
                while j < chars.count, word(chars[j]) { j += 1 }
                let name = String(chars[i..<j])
                if name.lowercased() == wanted { out += plain ? to : "[\(to)]"; hit = true } else { out += name }
                i = j
            } else { out.append(c); i += 1 }
        }
        return hit ? out : nil
    }

    /// The reserved fields an added mapping may target; renaming to or from a bracketed name and making one the key stay refused.
    public static func isKnownReserved(_ parameter: String) -> Bool {
        if ["[Library Ref]", "[Library Path]", "[Footprint Ref]", "[Footprint Path]", "[Description]", "[Sim Model Name]"].contains(parameter) { return true }
        for prefix in ["[Footprint Ref ", "[Footprint Path "] where parameter.hasPrefix(prefix) && parameter.hasSuffix("]") {
            let digits = parameter.dropFirst(prefix.count).dropLast()
            if !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) { return true }
        }
        return false
    }
    /// A table name is written again inside `Options`: it must survive the same rules, in any file encoding.
    private static func validateTableName(_ name: String) throws(DbLibWriteError) {
        guard name.unicodeScalars.allSatisfy({ (0x20...0x7e).contains($0.value) && !"|=".unicodeScalars.contains($0) }) else {
            throw .refused("the table name must be printable ASCII without | or =")
        }
    }
    /// True when `addFieldMap` accepts this as a target table name.
    public static func isWritableTableName(_ name: String) -> Bool { (try? validateTableName(name)) != nil }
    /// True when `addFieldMap` and `remapField` accept this as a column or (non-reserved) parameter name.
    public static func isWritableName(_ value: String) -> Bool { (try? validate(value)) != nil }
    /// New values are printable ASCII without INI or `Options` separators; non-ASCII waits for owner specimen 9.
    private static func validate(_ value: String) throws(DbLibWriteError) {
        guard !value.isEmpty else { throw .refused("the name is empty") }
        guard !value.hasPrefix("[") else { throw .refused("reserved bracketed names cannot be assigned") }
        guard value.unicodeScalars.allSatisfy({ (0x20...0x7e).contains($0.value) && !"|=[]".unicodeScalars.contains($0) }) else {
            throw .refused("the name must be printable ASCII without |, =, [ or ]")
        }
        guard value.first != " ", value.last != " " else { throw .refused("the name has leading or trailing spaces") }
    }
}

/// Byte offsets of the INI structure, parsed as `DbLibReader` parses it (CR, LF, `[`, `]`, `=`, `|` are single bytes in
/// UTF-8 and CP1252). Spaces and tabs around keys and values are not part of them.
private struct ParsedDbLib {
    struct Entry { let key: String; let value: Range<Int>; let lineEnd: Int; let terminator: String }
    struct Section {
        let name: String
        /// The header line (with its line end) and the digits ending its name, empty when it has none.
        let header: Range<Int>, digits: Range<Int>
        var entries: [Entry]
        /// Just after the section's last entry line: comments and blank lines that follow are not its bytes.
        var end: Int { entries.last?.lineEnd ?? header.upperBound }
    }
    let bytes: [UInt8]
    let sections: [Section]
    private let utf8: Bool

    init(_ data: Data) throws(DbLibWriteError) {
        bytes = [UInt8](data)
        let bom = bytes.starts(with: [0xef, 0xbb, 0xbf])
        utf8 = bom || String(data: data, encoding: .utf8) != nil
        func trimmed(_ range: Range<Int>, bytes: [UInt8]) -> Range<Int> {
            var lower = range.lowerBound, upper = range.upperBound
            while lower < upper, [0x20, 0x09].contains(bytes[lower]) { lower += 1 }
            while upper > lower, [0x20, 0x09].contains(bytes[upper - 1]) { upper -= 1 }
            return lower..<upper
        }
        var sections: [Section] = [], start = bom ? 3 : 0
        while start < bytes.count {
            let feed = bytes[start...].firstIndex(of: 0x0a)
            var contentEnd = feed ?? bytes.count
            if contentEnd > start, bytes[contentEnd - 1] == 0x0d { contentEnd -= 1 }
            let line = trimmed(start..<contentEnd, bytes: bytes), lineEnd = feed.map { $0 + 1 } ?? bytes.count
            defer { start = lineEnd }
            guard !line.isEmpty, ![UInt8(ascii: ";"), UInt8(ascii: "#")].contains(bytes[line.lowerBound]) else { continue }
            if bytes[line.lowerBound] == UInt8(ascii: "["), bytes[line.upperBound - 1] == UInt8(ascii: "]"), line.count > 1 {
                let label = trimmed(line.dropFirst().dropLast(), bytes: bytes)
                let name = String(decoding: bytes[line.dropFirst().dropLast()], as: UTF8.self).trimmingCharacters(in: .whitespaces).lowercased()
                let digits = (bytes[label].lastIndex { !(0x30...0x39).contains($0) }.map { $0 + 1 } ?? label.lowerBound)..<label.upperBound
                sections.append(.init(name: name, header: start..<lineEnd, digits: digits, entries: [])); continue
            }
            guard let equal = bytes[line].firstIndex(of: UInt8(ascii: "=")), !sections.isEmpty else { throw .refused("the file has an unparsed line") }
            let key = String(decoding: bytes[trimmed(line.lowerBound..<equal, bytes: bytes)], as: UTF8.self).lowercased()
            let terminator = String(decoding: bytes[contentEnd..<lineEnd], as: UTF8.self)
            sections[sections.count - 1].entries.append(.init(key: key, value: trimmed(equal + 1..<contentEnd, bytes: bytes), lineEnd: lineEnd, terminator: terminator))
        }
        guard Set(sections.map(\.name)).count == sections.count else { throw .refused("the file repeats a section name") }
        self.sections = sections
    }

    func text(_ range: Range<Int>) -> String { decode(bytes[range]) }
    private func decode(_ slice: some Collection<UInt8>) -> String {
        let slice = Data(slice)
        return (utf8 ? String(data: slice, encoding: .utf8) : String(data: slice, encoding: .windowsCP1252)) ?? String(decoding: slice, as: UTF8.self)
    }
    /// One `key=value` of the connection string: the value's bytes (quotes included) and its unquoted text.
    struct ConnectionPair { let key: String; let value: Range<Int>; let text: String }
    /// `[DatabaseLinks] ConnectionString` and its pairs, split as `DbLibConnection.parse` splits them (`;`, `"…"`, `'…'`, `{…}` with the
    /// closing character doubled inside); structure bytes are ASCII in UTF-8 and CP1252, so values are byte ranges.
    func connection() throws(DbLibWriteError) -> (entry: Entry, pairs: [ConnectionPair]) {
        guard let links = sections.first(where: { $0.name == "databaselinks" }), let entry = try self.entry("connectionstring", in: links) else {
            throw .refused("the DbLib has no [DatabaseLinks] ConnectionString")
        }
        let space: Set<UInt8> = [0x20, 0x09], semicolon = UInt8(ascii: ";"), unreadable = DbLibWriteError.refused("the connection string cannot be read")
        var pairs: [ConnectionPair] = [], i = entry.value.lowerBound
        let end = entry.value.upperBound
        while i < end {
            while i < end, bytes[i] == semicolon || space.contains(bytes[i]) { i += 1 }
            guard i < end else { break }
            let keyStart = i
            while i < end, bytes[i] != UInt8(ascii: "="), bytes[i] != semicolon { i += 1 }
            guard i < end, bytes[i] == UInt8(ascii: "=") else { throw unreadable }
            let key = decode(bytes[keyStart..<i]).trimmingCharacters(in: .whitespaces).lowercased()
            guard !key.isEmpty else { throw unreadable }
            i += 1
            while i < end, space.contains(bytes[i]) { i += 1 }
            if i < end, [UInt8(ascii: "\""), UInt8(ascii: "'"), UInt8(ascii: "{")].contains(bytes[i]) {
                let close = bytes[i] == UInt8(ascii: "{") ? UInt8(ascii: "}") : bytes[i], start = i
                var value: [UInt8] = [], closed = false
                i += 1
                while i < end {
                    let byte = bytes[i]; i += 1
                    if byte == close {
                        if i < end, bytes[i] == close { value.append(close); i += 1 } else { closed = true; break }
                    } else { value.append(byte) }
                }
                guard closed else { throw unreadable }
                pairs.append(.init(key: key, value: start..<i, text: decode(value)))
                while i < end, space.contains(bytes[i]) { i += 1 }
                guard i == end || bytes[i] == semicolon else { throw unreadable }
            } else {
                var start = i
                while i < end, bytes[i] != semicolon { i += 1 }
                var upper = i
                while start < upper, space.contains(bytes[start]) { start += 1 }
                while upper > start, space.contains(bytes[upper - 1]) { upper -= 1 }
                pairs.append(.init(key: key, value: start..<upper, text: decode(bytes[start..<upper])))
            }
        }
        return (entry, pairs)
    }
    func section(_ name: String, prefix: String) throws(DbLibWriteError) -> Section {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard wanted.hasPrefix(prefix), let section = sections.first(where: { $0.name == wanted }) else { throw .refused("no [\(name)] section") }
        return section
    }
    func entry(_ key: String, in section: Section) throws(DbLibWriteError) -> Entry? {
        let matches = section.entries.filter { $0.key == key }
        guard matches.count <= 1 else { throw .refused("[\(section.name)] repeats \(key)") }
        return matches.first
    }
    /// Value ranges of `key` inside the section's single `Options=` line (keys compared as the reader does, untrimmed).
    func pairs(_ key: String, in section: Section) throws(DbLibWriteError) -> [Range<Int>] {
        guard let options = try entry("options", in: section) else { throw .refused("[\(section.name)] has no Options") }
        var result: [Range<Int>] = [], start = options.value.lowerBound
        while start < options.value.upperBound {
            let end = bytes[start..<options.value.upperBound].firstIndex(of: UInt8(ascii: "|")) ?? options.value.upperBound
            defer { start = end + 1 }
            guard start < end else { continue }
            guard let equal = bytes[start..<end].firstIndex(of: UInt8(ascii: "=")) else { throw .refused("[\(section.name)] has a malformed option") }
            if String(decoding: bytes[start..<equal], as: UTF8.self).lowercased() == key { result.append(equal + 1..<end) }
        }
        return result
    }
    func pair(_ key: String, in section: Section) throws(DbLibWriteError) -> Range<Int>? {
        let matches = try pairs(key, in: section)
        guard matches.count <= 1 else { throw .refused("[\(section.name)] repeats \(key)") }
        return matches.first
    }
    func tableNameOnly(of mapping: Section) throws(DbLibWriteError) -> String? { try pair("tablenameonly", in: mapping).map(text) }
    /// N of `[FieldMap<N>]`.
    func number(of mapping: Section) throws(DbLibWriteError) -> Int {
        guard let number = Int(text(mapping.digits)), mapping.name == "fieldmap\(text(mapping.digits))" else { throw .refused("[\(mapping.name)] is not numbered") }
        return number
    }
    /// One column maps to one row of the mapping, and one parameter to one column, per table (case-insensitive, as a rename).
    func refuseUsed(field: String, parameter: String?, table: String, except: String?) throws(DbLibWriteError) {
        for other in sections where other.name != except && other.name.hasPrefix("fieldmap") {
            guard try tableNameOnly(of: other) == table else { continue }
            if try pairs("fieldnameonly", in: other).contains(where: { text($0).caseInsensitiveCompare(field) == .orderedSame }) {
                throw .refused("another mapping of the table already reads field \(field)")
            }
            if let parameter, try pairs("parametername", in: other).contains(where: { text($0).caseInsensitiveCompare(parameter) == .orderedSame }) {
                throw .refused("another mapping of the table already uses parameter \(parameter)")
            }
        }
    }
    /// The file's line end (its first one); LF when it has none.
    var lineFeed: String { sections.lazy.flatMap(\.entries).first { !$0.terminator.isEmpty }?.terminator ?? "\n" }
    func endsWithLineEnd(_ offset: Int) -> Bool { offset > 0 && bytes[offset - 1] == 0x0a }
}
