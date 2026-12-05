import Foundation
import Synchronization
import AltiumFormats
import SwiftiumModel

/// A `CatalogBackend` over a generated Local SQLite fixture that logs each call by name and can fail the next call with one error
/// (a stand-in for a live server in hosted tests).
public final class StubCatalogBackend: CatalogBackend {
    public let base: SQLiteCatalogBackend
    private let state = Mutex<(calls: [String], failure: (any Error)?)>(([], nil))
    /// `url` nil: a fresh `CatalogFixture.make()`.
    public init(url: URL? = nil) throws { base = try SQLiteCatalogBackend(url: url ?? CatalogFixture.make()) }
    public var calls: [String] { state.withLock { $0.calls } }
    /// The rows-free definition and counts a live `CatalogSession` is made from (`CatalogSession(url:backend:catalog:counts:...)`).
    public func definition() async throws -> (catalog: ComponentCatalog, counts: [Int]) {
        let schema = try await base.schema()
        let dblib = try JSONDecoder().decode(CatalogDbLib.self, from: schema.metadata["dblib"] ?? Data())
        return (try ComponentCatalog(catalogID: base.catalogID, tables: schema.tables, dblib: dblib, metadata: schema.metadata), schema.counts)
    }
    public func failNext(_ error: any Error) { state.withLock { $0.failure = error } }
    private func call(_ name: String) throws {
        let failure: (any Error)? = state.withLock { state in
            state.calls.append(name)
            defer { state.failure = nil }
            return state.failure
        }
        if let failure { throw failure }
    }
    public var statementCount: Int { base.statementCount }
    public func columns(schema: String, table: String) -> [String]? { base.columns(schema: schema, table: table) }
    public func schema() async throws -> CatalogBackendSchema { try call("schema"); return try await base.schema() }
    public func rows(_ request: CatalogRowRequest) async throws -> CatalogRows { try call("rows"); return try await base.rows(request) }
    public func counts(_ requests: [CatalogCountRequest]) async throws -> [Int] { try call("counts"); return try await base.counts(requests) }
    public func groups(_ requests: [CatalogGroupRequest]) async throws -> [[CatalogGroupCount]] { try call("groups"); return try await base.groups(requests) }
    public func distinct(schema: String, table: String, column: String, notIn: CatalogValueSetID?, limit: Int) async throws -> [CatalogCell] {
        try call("distinct"); return try await base.distinct(schema: schema, table: table, column: column, notIn: notIn, limit: limit)
    }
    public func valueSet(_ id: CatalogValueSetID, add: [CatalogValueSetEntry]) async throws { try call("valueSet"); try await base.valueSet(id, add: add) }
    public func commit(_ changes: [CatalogRowChange], metadata: [String: Data?]) async throws -> [CatalogRowChange] {
        try call("commit"); return try await base.commit(changes, metadata: metadata)
    }
    public func addColumn(schema: String, table: String, column: CatalogColumn) async throws { try call("addColumn"); try await base.addColumn(schema: schema, table: table, column: column) }
    public func close() async { try? call("close"); await base.close() }
    public var stampsIgnoreOwnWrites: Bool { base.stampsIgnoreOwnWrites }
    public func changeStamps(_ tables: [CatalogTableKey]) async throws -> [CatalogTableKey: [Int64]] { try call("changeStamp"); return try await base.changeStamps(tables) }
}
