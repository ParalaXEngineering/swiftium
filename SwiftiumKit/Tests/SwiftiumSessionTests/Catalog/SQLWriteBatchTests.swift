import Foundation
import SwiftiumSQL
import SwiftiumTestSupport
import Testing

@Suite struct SQLWriteBatchTests {
    /// A conflict is a one-row result, not an error: the connection stays open for the next request.
    @Test func conflictRowKeepsTheConnection() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let connection = try await SQLServerConnection.open(try SQLServerEndpoint(server.endpoint), login: .init(user: "reader", password: "test;secret"),
                                                            database: "parts", encryption: .allowUnencrypted)
        defer { connection.close() }
        let batch = try SQLQuery.write([
            .update(schema: "dbo", table: "Parts", set: [.init("Value", .decimal("1.50"))], where: .equals(column: "MPN", values: [.text("A")])),
            .delete(schema: "dbo", table: "Parts", where: .equals(column: "MPN", values: [.text("B")])),
        ])
        server.conflictNext(change: 1)
        #expect(try await connection.query(batch).rows == [[.text("conflict"), .integer(1)]])
        #expect(try await connection.query(batch).rows == [[.text("ok"), .integer(-1)]])
        let key = "CAST([r].[MPN] AS NVARCHAR(4000)) COLLATE Latin1_General_100_BIN2"
        let golden = "SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRAN; UPDATE TOP (1) [r] SET [Value] = N'1.50' FROM [dbo].[Parts] AS [r] WHERE \(key) = N'A'; "
            + "IF @@ROWCOUNT <> 1 BEGIN ROLLBACK; SELECT N'conflict' AS [status], 0 AS [change]; RETURN END; "
            + "DELETE TOP (1) [r] FROM [dbo].[Parts] AS [r] WHERE \(key) = N'B'; "
            + "IF @@ROWCOUNT <> 1 BEGIN ROLLBACK; SELECT N'conflict' AS [status], 1 AS [change]; RETURN END; COMMIT; SELECT N'ok' AS [status], -1 AS [change]"
        #expect(server.writes == [golden, golden])
        let counts = try await connection.query(.counts([.init(schema: "dbo", table: "Parts"), .init(schema: "dbo", table: "Extras")]))
        #expect(counts.rows == [[.integer(0), .integer(2)], [.integer(1), .integer(1)]])
        let columns = try await connection.query(.columns(tables: [.init(schema: "dbo", table: "Parts")]))
        #expect(columns.rows.count == 6 && columns.rows.allSatisfy { $0.count == 10 && $0[8] == .integer(0) })
        _ = try await connection.query(.createValueTable(.init(1)))
        _ = try await connection.query(.insertValues(.init(1), [.init("10k", number: 10_000)]))
        _ = try await connection.query(.addColumns(schema: "dbo", table: "Parts", columns: [.init("Lifecycle", .nvarchar(32))]))
        #expect(server.queries.count == 7)
    }
}
