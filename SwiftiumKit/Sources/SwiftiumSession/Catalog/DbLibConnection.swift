import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumSQL
import CryptoKit

public struct DatabaseConnectionOptions: Sendable, Equatable {
    public var encryption: LibraryEncryption
    public var pinnedCertificateSHA256: String?
    public var pinnedCertificateEndpoint: LibraryCertificateEndpoint?
    public var timeout: TimeInterval
    public init(encryption: LibraryEncryption = .required, pinnedCertificateSHA256: String? = nil, timeout: TimeInterval = 15, pinnedCertificateEndpoint: LibraryCertificateEndpoint? = nil) {
        self.encryption = encryption; self.pinnedCertificateSHA256 = pinnedCertificateSHA256; self.timeout = timeout
        self.pinnedCertificateEndpoint = pinnedCertificateEndpoint
    }
}

public extension RegisteredLibrary {
    /// The app's only mapping from saved policy to session options, shared by Settings, Place Part and the ECO catalog lookup so
    /// all pool one session.
    var connectionOptions: DatabaseConnectionOptions { .init(encryption: encryption, pinnedCertificateSHA256: pinnedCertificateSHA256, pinnedCertificateEndpoint: pinnedCertificateEndpoint) }
}

extension DatabaseConnectionOptions {
    func certificateTrust(for connection: DbLibConnection) throws -> SQLServerTrust {
        guard let pin = pinnedCertificateSHA256 else { return .system }
        guard pinnedCertificateEndpoint == connection.certificateEndpoint else {
            throw DatabaseConnectionError.invalid("SQL endpoint changed; approve its certificate again")
        }
        let hex = pin.replacingOccurrences(of: ":", with: "")
        guard hex.count == 64, hex.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw DatabaseConnectionError.invalid("Certificate pin must be a SHA-256 fingerprint")
        }
        return .certificateSHA256(pin)
    }
}

public enum DatabaseConnectionStatus: Codable, Equatable, Sendable {
    case connected(host: String, database: String, time: Date, tables: Int, rows: Int, encrypted: Bool)
    case failed(errorClass: String, message: String)
    case needsCertificateTrust(fingerprint: String)
}
public struct DatabaseConnectionError: Error, Sendable, CustomStringConvertible {
    public let status: DatabaseConnectionStatus
    public var description: String {
        switch status {
        case let .failed(kind, message): "\(kind): \(message)"
        case let .needsCertificateTrust(fingerprint): "SQL certificate needs trust (SHA-256 \(fingerprint))"
        default: "Database connection failed"
        }
    }
    static func invalid(_ message: String) -> Self { .init(status: .failed(errorClass: "DbLib", message: message)) }
    static func safe(_ error: any Error) -> Self {
        if let error = error as? Self { return error }
        // Server text can echo login fields or connection fragments. Never forward it to UI/CLI.
        switch error as? SQLServerCatalogError {
        case .permission?: return .init(status: .failed(errorClass: "Permission", message: "The SQL Server login lacks a permission on a DbLib table"))
        case let interrupted?: return .init(status: .failed(errorClass: "Network", message: interrupted.description))
        case nil: break
        }
        guard let sql = error as? SQLServerError else { return .invalid("Catalog load failed") }
        switch sql {
        case let .trustFailure(fingerprint): return .init(status: .needsCertificateTrust(fingerprint: fingerprint))
        case .transport, .closed, .timeout: return .init(status: .failed(errorClass: "Network", message: "SQL Server could not be reached"))
        case .loginFailed: return .init(status: .failed(errorClass: "Login", message: "SQL Server login failed"))
        case .databaseUnavailable: return .init(status: .failed(errorClass: "Database", message: "SQL Server database is unavailable"))
        case .encryptionRequired, .tls: return .init(status: .failed(errorClass: "Encryption", message: "SQL encryption negotiation failed"))
        default: return .init(status: .failed(errorClass: "SQL", message: "SQL Server query or response is unsupported"))
        }
    }
}

/// Connection credentials exist only in this in-memory value. It has no Codable conformance.
public struct DbLibConnection: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let endpoint: SQLServerEndpoint
    public let database: String
    public var certificateEndpoint: LibraryCertificateEndpoint { .init(host: endpoint.host, port: endpoint.port, instance: endpoint.instance, database: database) }
    public let encryptionRequired: Bool
    public let requestsCertificateTrust: Bool
    let login: SQLLogin
    public var description: String { "DbLibConnection(<redacted>)" }
    public var debugDescription: String { description }
    /// The provider rule: a SQL Server OLE DB provider, or the ODBC bridge with a SQL Server driver, and no DSN. Returns the upper-cased provider too.
    private static func providerCheck(_ values: [String: String]) -> (provider: String, supported: Bool) {
        let provider = values["provider"]?.uppercased() ?? ""
        let native = ["SQLOLEDB", "SQLOLEDB.1"].contains(provider) || ["MSOLEDBSQL", "SQLNCLI"].contains { prefix in
            provider.hasPrefix(prefix) && provider.dropFirst(prefix.count).allSatisfy { $0.isNumber || $0 == "." }
        }
        let odbc = provider == "MSDASQL" || provider == "MSDASQL.1"
        let driver = values["driver"]?.lowercased() ?? ""
        return (provider, values["dsn"] == nil && (native || (odbc && driver.contains("sql server"))))
    }
    /// Whether the connection string names a SQL Server provider (the same rule as `init`); nothing else is checked or shown.
    public static func isSQLServerProvider(_ string: String) -> Bool { (try? parse(string)).map { providerCheck($0).supported } ?? false }
    public init(_ string: String) throws {
        let values = try Self.parse(string)
        let (provider, supported) = Self.providerCheck(values)
        guard supported else {
            // Only a provider token is shown, never arbitrary connection-string text.
            let credential = values["password"] ?? values["pwd"] ?? ""
            let token = (credential.isEmpty || !provider.contains(credential.uppercased())) && provider.count <= 80 && provider.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || ". _-".unicodeScalars.contains($0) } ? provider : "unknown"
            throw DatabaseConnectionError.invalid("Unsupported DbLib provider: \(token.isEmpty ? "unknown" : token)")
        }
        func truth(_ key: String) throws -> Bool? {
            guard let value = values[key] else { return nil }
            switch value.lowercased() {
            case "yes", "true", "1", "sspi", "mandatory", "strict": return true
            case "no", "false", "0", "optional", "": return false
            default: throw DatabaseConnectionError.invalid("Invalid DbLib connection option")
            }
        }
        if try truth("integrated security") == true || truth("trusted_connection") == true {
            throw DatabaseConnectionError.invalid("Windows authentication is not supported; use a SQL Server login in the DbLib")
        }
        guard let source = values["data source"] ?? values["server"] ?? values["address"],
              let database = values["initial catalog"] ?? values["database"], !database.isEmpty,
              let user = values["user id"] ?? values["uid"], !user.isEmpty,
              let password = values["password"] ?? values["pwd"] else {
            throw DatabaseConnectionError.invalid("DbLib SQL Server endpoint, database and SQL login are required")
        }
        do { endpoint = try SQLServerEndpoint(source.hasPrefix("tcp:") ? String(source.dropFirst(4)) : source) }
        catch { throw DatabaseConnectionError.invalid("Invalid DbLib SQL Server endpoint") }
        self.database = database; login = SQLLogin(user: user, password: password)
        encryptionRequired = try truth("encrypt") == true || truth("use encryption for data") == true
        requestsCertificateTrust = try truth("trustservercertificate") ?? truth("trust server certificate") ?? false
    }
    private static func parse(_ text: String) throws -> [String: String] {
        guard text.utf8.count <= 1024 * 1024 else { throw DatabaseConnectionError.invalid("DbLib connection string size") }
        let chars = Array(text)
        var offset = 0, values: [String: String] = [:]
        while offset < chars.count {
            while offset < chars.count && (chars[offset] == ";" || chars[offset].isWhitespace) { offset += 1 }
            if offset == chars.count { break }
            let start = offset
            while offset < chars.count && chars[offset] != "=" && chars[offset] != ";" { offset += 1 }
            guard offset < chars.count, chars[offset] == "=" else { throw DatabaseConnectionError.invalid("Invalid DbLib connection syntax") }
            let key = String(chars[start..<offset]).trimmingCharacters(in: .whitespaces).lowercased()
            guard !key.isEmpty else { throw DatabaseConnectionError.invalid("Invalid DbLib connection key") }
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
                guard closed else { throw DatabaseConnectionError.invalid("Invalid DbLib connection quoting") }
                while offset < chars.count && chars[offset].isWhitespace { offset += 1 }
                guard offset == chars.count || chars[offset] == ";" else { throw DatabaseConnectionError.invalid("Invalid DbLib connection delimiter") }
            } else {
                let start = offset
                while offset < chars.count && chars[offset] != ";" { offset += 1 }
                value = String(chars[start..<offset]).trimmingCharacters(in: .whitespaces)
            }
            values[key] = value
        }
        return values
    }
}

extension DatabaseLibrary {
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    /// Whether the DbLib file's single connection string names a SQL Server provider (false when unreadable or not exactly one).
    public static func usesSQLServerProvider(at url: URL) -> Bool {
        guard let data = try? source(url), let parsed = try? ProjectDocument.sections(of: data, utf8First: true), let string = connectionStrings(parsed.sections).first else { return false }
        return connectionStrings(parsed.sections).count == 1 && DbLibConnection.isSQLServerProvider(string)
    }
    private static func connectionStrings(_ sections: [ProjectSection]) -> [String] {
        sections.filter { $0.name.caseInsensitiveCompare("DatabaseLinks") == .orderedSame }
            .flatMap(\.entries).filter { $0.key.caseInsensitiveCompare("ConnectionString") == .orderedSame }.map(\.value)
    }
    private static func source(_ url: URL) throws -> Data {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw DatabaseConnectionError.invalid("A regular local DbLib file is required") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 8 * 1024 * 1024 + 1) ?? Data()
        guard data.count <= 8 * 1024 * 1024 else { throw DatabaseConnectionError.invalid("DbLib file size") }
        return data
    }
    static func input(_ url: URL) throws -> (DbLibConnection, DbLibDefinition, CatalogDbLib) { try input(data: try source(url)) }
    static func input(data: Data) throws -> (DbLibConnection, DbLibDefinition, CatalogDbLib) {
        let definition = try DbLibReader.read(data: data)
        let sections = try ProjectDocument.sections(of: data, utf8First: true).sections
        return (try connection(sections), definition, try snapshotMapping(sections))
    }
    /// The DbLib's single SQL Server connection, read from these bytes as a connect reads the file (Home's Connection sheet checks an edit).
    public static func connection(in data: Data) throws -> DbLibConnection { try connection(try ProjectDocument.sections(of: data, utf8First: true).sections) }
    private static func connection(_ sections: [ProjectSection]) throws -> DbLibConnection {
        let strings = connectionStrings(sections)
        guard strings.count == 1 else { throw DatabaseConnectionError.invalid("DbLib needs one SQL Server connection string") }
        return try DbLibConnection(strings[0])
    }
    private static func credentialPatterns() throws -> (key: NSRegularExpression, assignment: NSRegularExpression) {
        (try NSRegularExpression(pattern: #"(?i)^(connection\s*string|password|passwd|pwd|uid|user|username|user\s*id|user\s*name|login|loginname|pass)$"#),
         try NSRegularExpression(pattern: #"(?i)\b(connection\s*string|password|passwd|pwd|uid|user|username|user\s*id|user\s*name|login|loginname|pass)\s*="#))
    }
    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool { expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
    /// The mapping a Local SQLite embeds for a DbLib published from it. `text` keeps the file's lines as the exporter does (`sanitize_dblib` of
    /// the bootstrap export script), so a byte-preserving edit keeps comments and formatting. It cannot equal the file: the BOM, any
    /// `[Connection]` section and every credential key are left out, and so is a comment holding a credential-like assignment (the exporter refuses
    /// such a file; a mapping edit need not). `encoding` stays what the snapshot held.
    static func snapshotMapping(of data: Data, retainedAs encoding: String) throws -> CatalogDbLib {
        let canonical = try snapshotMapping(try ProjectDocument.sections(of: data, utf8First: true).sections)
        guard let target = ["utf-8": String.Encoding.utf8, "windows-1252": .windowsCP1252][encoding] else { throw DatabaseConnectionError.invalid("Unknown retained DbLib encoding") }
        let patterns = try credentialPatterns(), body = data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data[...]
        let lines = body.split(separator: 0x0a, omittingEmptySubsequences: false)
        var kept = Data(), skipping = false
        for (index, line) in lines.enumerated() {
            // Structure is ASCII in either encoding; the line's own bytes are what is kept.
            let content = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if content.hasPrefix("["), content.hasSuffix("]") {
                skipping = content.dropFirst().dropLast().trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Connection") == .orderedSame
            }
            if skipping { continue }
            if content.hasPrefix(";") || content.hasPrefix("#") {
                if matches(patterns.assignment, content) { continue }
            } else if let equal = content.firstIndex(of: "="), matches(patterns.key, content[..<equal].trimmingCharacters(in: .whitespaces)) { continue }
            kept.append(contentsOf: line)
            if index < lines.count - 1 { kept.append(0x0a) }
        }
        guard let text = String(data: kept, encoding: target) ?? String(data: kept, encoding: .windowsCP1252), let encoded = text.data(using: target) else {
            throw DatabaseConnectionError.invalid("The DbLib's text cannot be retained as \(encoding) in the Local SQLite")
        }
        return .init(encoding: encoding, retained_sha256: digest(encoded), text: text, sections: canonical.sections, removed_sections: canonical.removed_sections)
    }
    /// The credential-free mapping a snapshot embeds for these sections.
    static func snapshotMapping(_ parsedSections: [ProjectSection]) throws -> CatalogDbLib {
        let (secretKey, assignment) = try credentialPatterns()
        var sections: [CatalogDbLib.Section] = [], removed: [String] = []
        for section in parsedSections {
            if section.name.caseInsensitiveCompare("Connection") == .orderedSame { removed.append(section.name); continue }
            guard !matches(assignment, section.name) else { throw DatabaseConnectionError.invalid("Credential-like assignment in DbLib metadata") }
            var options: [[String]] = []
            for entry in section.entries {
                if matches(secretKey, entry.key.trimmingCharacters(in: .whitespaces)) { continue }
                guard !matches(assignment, entry.value) else { throw DatabaseConnectionError.invalid("Credential-like assignment in DbLib metadata") }
                options.append([entry.key, entry.value])
            }
            sections.append(.init(name: section.name, options: options))
        }
        // Canonical safe text omits comments and credentials; never hash the credential-bearing source.
        let text = sections.map { "[\($0.name)]\n" + $0.options.map { $0.joined(separator: "=") + "\n" }.joined() }.joined()
        return .init(encoding: "utf-8", retained_sha256: digest(Data(text.utf8)), text: text, sections: sections, removed_sections: removed)
    }
}
