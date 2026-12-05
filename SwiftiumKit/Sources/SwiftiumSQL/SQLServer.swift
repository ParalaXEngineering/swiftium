import Foundation

public struct SQLServerEndpoint: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    public let instance: String?

    public init(_ source: String) throws {
        let parts = source.trimmingCharacters(in: .whitespaces).split(separator: "\\", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { throw SQLServerError.invalidEndpoint }
        let address = parts[0].split(separator: ",", omittingEmptySubsequences: false)
        guard address.count <= 2, !address[0].isEmpty,
              !source.unicodeScalars.contains(where: { $0.value < 32 }),
              parts.count == 1 || (address.count == 1 && !parts[1].isEmpty && parts[1].utf8.count <= 128 && parts[1].isASCII) else {
            throw SQLServerError.invalidEndpoint
        }
        host = String(address[0])
        if address.count == 2 {
            guard let value = UInt16(address[1]), value != 0 else { throw SQLServerError.invalidEndpoint }
            port = value
        } else { port = 1433 }
        instance = parts.count == 2 ? String(parts[1]) : nil
    }
}

private extension Substring {
    var isASCII: Bool { utf8.allSatisfy { $0 < 128 } }
}

public struct SQLLogin: Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public let user: String
    let password: String
    public init(user: String, password: String) { self.user = user; self.password = password }
    public var description: String { "SQLLogin(<redacted>)" }
    public var debugDescription: String { description }
    // Credentials must be supplied again after decoding; passwords never enter persisted state.
    private enum CodingKeys: String, CodingKey { case user }
    public init(from decoder: any Decoder) throws {
        user = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .user)
        password = ""
    }
}

public enum SQLEncryption: Sendable { case required, allowUnencrypted }
public enum SQLServerTrust: Sendable {
    case system
    case certificateSHA256(String)
}

public enum SQLServerError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidEndpoint
    case invalidQuery
    case invalidLogin
    case closed
    case timeout
    case transport
    case protocolError(String)
    case encryptionRequired
    case tls(Int32)
    case trustFailure(fingerprint: String)
    case loginFailed(number: Int, message: String)
    case databaseUnavailable(number: Int, message: String)
    case server(number: Int, message: String)
    case unsupportedType(column: String, type: UInt8)
    case unknownCollation(column: String, lcid: UInt32, sortID: UInt8)
    case limitExceeded

    public var description: String {
        switch self {
        case .invalidEndpoint: "Invalid SQL Server endpoint"
        case .invalidQuery: "Invalid SQL identifier, value or limit"
        case .invalidLogin: "SQL login fields exceed the protocol limits"
        case .closed: "SQL connection closed"
        case .timeout: "SQL connection timed out"
        case .transport: "SQL network operation failed"
        case .protocolError(let reason): "Invalid TDS response: \(reason)"
        case .encryptionRequired: "SQL Server did not agree to required encryption"
        case .tls(let status): "SQL TLS failed (\(status))"
        case .trustFailure(let fingerprint): "SQL certificate is not trusted (SHA-256 \(fingerprint))"
        case .loginFailed(let number, let message): "SQL login failed (\(number)): \(message)"
        case .databaseUnavailable(let number, let message): "SQL database unavailable (\(number)): \(message)"
        case .server(let number, let message): "SQL Server \(number): \(message)"
        case .unsupportedType(let column, let type): "Unsupported SQL type 0x\(String(type, radix: 16)) in column \(column)"
        case .unknownCollation(let column, let lcid, let sortID): "Unknown SQL code page in column \(column) (LCID \(lcid), sort ID \(sortID))"
        case .limitExceeded: "SQL response exceeds the 64 MiB or 1,000,000 row limit"
        }
    }
}

public enum SQLValue: Sendable, Equatable {
    case null, integer(Int64), bool(Bool), decimal(String), floating(Double), text(String)
}

public struct SQLColumn: Sendable, Equatable {
    public let name: String
    /// MS-TDS TYPE_INFO type byte. Decimal scale and precision are preserved separately.
    public let type: UInt8
    public let nullable: Bool
    public let collation: SQLCollation?
    public let maxLength: Int
    public let precision: UInt8
    public let scale: UInt8
}

public struct SQLResult: Sendable, Equatable {
    public let columns: [SQLColumn]
    public let rows: [[SQLValue]]
    public let messages: [SQLServerMessage]
}

public struct SQLServerMessage: Sendable, Equatable {
    public let number: Int
    public let severity: UInt8
    public let state: UInt8
    public let text: String
}

/// Only the typed builders here, in SQLPredicate.swift and in SQLWrite.swift produce SQL text.
/// No public API takes a SQL fragment; DbLib UserWhereText and any free SQL never run.
/// Every identifier goes through `quoteIdentifier`, every value through `literal`.
public struct SQLQuery: Sendable, CustomStringConvertible {
    let text: String
    public var description: String { text }
    public static func quoteIdentifier(_ name: String) throws -> String {
        guard !name.isEmpty, name.utf16.count <= 128, !name.unicodeScalars.contains(where: { $0.value < 32 }) else {
            throw SQLServerError.invalidQuery
        }
        return "[" + name.sqlEscaped("]", with: "]") + "]"
    }
    public static func select(schema: String, table: String, columns: [String] = [], limit: Int? = nil) throws -> Self {
        if let limit, !(1...1_000_000).contains(limit) { throw SQLServerError.invalidQuery }
        let fields = columns.isEmpty ? "*" : try columns.map(quoteIdentifier).joined(separator: ", ")
        let top = limit.map { "TOP (\($0)) " } ?? ""
        return try .init(text: "SELECT \(top)\(fields) FROM \(quoteIdentifier(schema)).\(quoteIdentifier(table))")
    }
    public static func count(schema: String, table: String) throws -> Self {
        try .init(text: "SELECT COUNT_BIG(*) FROM \(quoteIdentifier(schema)).\(quoteIdentifier(table))")
    }
    public static var tables: Self {
        .init(text: "SELECT [TABLE_SCHEMA], [TABLE_NAME] FROM [INFORMATION_SCHEMA].[TABLES] WHERE [TABLE_TYPE] = 'BASE TABLE' ORDER BY [TABLE_SCHEMA], [TABLE_NAME]")
    }
    public static var columns: Self {
        .init(text: "SELECT [TABLE_SCHEMA], [TABLE_NAME], [COLUMN_NAME], [DATA_TYPE], [IS_NULLABLE], [CHARACTER_MAXIMUM_LENGTH], [COLLATION_NAME], [ORDINAL_POSITION] FROM [INFORMATION_SCHEMA].[COLUMNS] ORDER BY [TABLE_SCHEMA], [TABLE_NAME], [ORDINAL_POSITION]")
    }
}

/// Serial requests on a private worker; cancellation or any failed request closes the connection.
public final class SQLServerConnection: Sendable {
    private let driver: TDSDriver
    public let encrypted: Bool
    private init(_ driver: TDSDriver, encrypted: Bool) { self.driver = driver; self.encrypted = encrypted }

    public static func open(_ endpoint: SQLServerEndpoint, login: SQLLogin, database: String,
                            encryption: SQLEncryption = .required, trust: SQLServerTrust = .system,
                            timeout: TimeInterval = 15) async throws -> SQLServerConnection {
        guard timeout.isFinite, timeout > 0, timeout <= 3600 else { throw SQLServerError.timeout }
        let driver = TDSDriver(timeout: timeout)
        let encrypted = try await driver.perform { driver in
            try driver.open(endpoint, login: login, database: database, encryption: encryption, trust: trust)
            return driver.encrypted
        }
        return .init(driver, encrypted: encrypted)
    }

    public func query(_ query: SQLQuery) async throws -> SQLResult {
        try await driver.perform { try $0.query(query) }
    }

    /// Delivers each decoded row on the private worker, without retaining the result rows.
    /// The callback must return promptly; throwing closes the connection.
    public func forEachRow(_ query: SQLQuery, _ body: @escaping @Sendable ([SQLValue]) throws -> Void) async throws -> [SQLColumn] {
        try await driver.perform { try $0.query(query, onRow: body).columns }
    }

    public func close() { driver.cancel() }
    deinit { driver.cancel() }
}
