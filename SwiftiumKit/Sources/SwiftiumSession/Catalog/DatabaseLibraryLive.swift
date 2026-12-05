import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumSQL

extension DatabaseLibrary {
    /// A live session over the DbLib's SQL Server (`SQLServerCatalogBackend`): login, column discovery and one count, no row read and
    /// nothing written to disk. Errors come out redacted (`DatabaseConnectionError.safe`).
    public static func connect(_ url: URL, options: DatabaseConnectionOptions = .init()) async throws -> CatalogSession {
        do {
            let connected = try await cancellableDetached { try await SQLServerCatalogBackend.connect(url, options: options) }
            return CatalogSession(url: url, backend: connected.backend, catalog: connected.catalog, counts: connected.counts, status: connected.status, options: options)
        } catch is CancellationError { throw CancellationError() }
        catch { throw DatabaseConnectionError.safe(error) }
    }
    /// What Home's Test Connection needs (Q7, owner 2026-11-11): the login and the column discovery of the enabled tables, with no row
    /// read, nothing written and no session. Refresh Tables and Settings keep `connect`.
    public struct Probe: Sendable {
        public let host, database: String
        public let encrypted: Bool
        public let tables: [CatalogTable]
        public init(host: String, database: String, encrypted: Bool, tables: [CatalogTable]) { self.host = host; self.database = database; self.encrypted = encrypted; self.tables = tables }
    }
    public static func probe(_ url: URL, options: DatabaseConnectionOptions = .init()) async throws -> Probe {
        try await probe(options: options) { try input(url) }
    }
    /// The same probe of these DbLib bytes: Home's Connection sheet tests an edited connection before it is saved.
    public static func probe(data: Data, options: DatabaseConnectionOptions = .init()) async throws -> Probe {
        try await probe(options: options) { try input(data: data) }
    }
    private static func probe(options: DatabaseConnectionOptions, _ read: @escaping @Sendable () throws -> (DbLibConnection, DbLibDefinition, CatalogDbLib)) async throws -> Probe {
        do {
            return try await cancellableDetached {
                guard options.timeout.isFinite, options.timeout > 0, options.timeout <= 3600 else { throw DatabaseConnectionError.invalid("Invalid SQL timeout") }
                let (configuration, definition, _) = try read()
                let enabled = try enabledTables(definition).map { SQLTableName(schema: $0.schema, table: $0.name) }
                let connection = try await open(configuration, options: options, trust: try options.certificateTrust(for: configuration))
                defer { connection.close() }
                let tables = try discoveredTables(definition, in: try await connection.query(.columns(tables: enabled)))
                return Probe(host: configuration.endpoint.host, database: configuration.database, encrypted: connection.encrypted, tables: tables)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw DatabaseConnectionError.safe(SQLServerCatalogBackend.mapped(error)) }
    }
}
