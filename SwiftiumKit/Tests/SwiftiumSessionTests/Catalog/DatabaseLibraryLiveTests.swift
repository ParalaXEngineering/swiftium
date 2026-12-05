import Foundation
import SwiftiumFileIO
@testable import SwiftiumSQL
import Testing
@testable import SwiftiumSession
import SwiftiumModel
import AltiumFormats
import SwiftiumTestSupport
import Synchronization

@Suite struct DbLibConnectionTests {
    @Test(arguments: ["SQLOLEDB", "SQLOLEDB.1", "MSOLEDBSQL", "SQLNCLI", "SQLNCLI10.1", "SQLNCLI11", "MSDASQL;Driver={ODBC Driver 18 for SQL Server}"])
    func providersAndQuoting(_ provider: String) throws {
        let value = try DbLibConnection("Provider=\(provider); Data Source=host,1444;Initial Catalog=parts;User ID={r}}e};Password=\"s;ec\";Encrypt=True;TrustServerCertificate=Yes;")
        #expect(value.endpoint.host == "host" && value.endpoint.port == 1444)
        #expect(value.database == "parts" && value.login.user == "r}e")
        #expect(value.encryptionRequired && value.requestsCertificateTrust)
        #expect(!String(describing: value).contains("s;ec") && !String(reflecting: value).contains("s;ec"))
        let escaped = try DbLibConnection("Provider=SQLOLEDB;Server=tcp:host;Database='pa''rts';UID=reader;PWD={s;ec}}ret};Use Encryption for Data=False;Trusted_Connection=No")
        #expect(escaped.database == "pa'rts" && !escaped.encryptionRequired)
    }
    @Test func refusalsHideCredentials() throws {
        let suffix = ";Data Source=host;Initial Catalog=parts;User ID=reader;Password=super-secret;"
        for provider in ["Microsoft.ACE.OLEDB.12.0", "Microsoft.Jet.OLEDB.4.0", "MSDASQL;DSN=parts"] {
            do { _ = try DbLibConnection("Provider=" + provider + suffix); Issue.record("Provider accepted") }
            catch { #expect(String(describing: error).contains("Unsupported DbLib provider")); #expect(!String(describing: error).contains("super-secret")) }
        }
        for option in ["Integrated Security=SSPI", "Trusted_Connection=Yes", "Integrated Security=True"] {
            do { _ = try DbLibConnection("Provider=SQLOLEDB;" + option + suffix); Issue.record("Windows login accepted") }
            catch { #expect(String(describing: error).contains("Windows authentication is not supported; use a SQL Server login in the DbLib")) }
        }
        for invalid in ["Password='super-secret", "Password={super-secret}tail", "Encrypt=super-secret", "Data Source=,0", "Password=x;broken"] {
            do { _ = try DbLibConnection("Provider=SQLOLEDB" + suffix + invalid); Issue.record("Invalid string accepted") }
            catch { #expect(!String(describing: error).contains("super-secret")) }
        }
    }
    @Test func sanitizedInputNeverPersistsCredentials() throws {
        let root = Corpus.package.appending(path: ".build/n6-input/" + UUID().uuidString)
        let catalog = try CatalogFixture.make(directory: root); defer { try? FileManager.default.removeItem(at: root) }
        let url = try CatalogFixture.makeDbLib(for: catalog)
        var text = try String(contentsOf: url, encoding: .windowsCP1252)
        text = text.replacingOccurrences(of: "Provider=fixture", with: "Provider=SQLOLEDB;Initial Catalog=parts")
        text = text.replacingOccurrences(of: "ParameterName=Value", with: "ParameterName=Valué")
        try Data(text.utf8).write(to: url)
        let (_, definition, metadata) = try DatabaseLibrary.input(url)
        #expect(definition.mappings.contains { $0.value("parametername") == "Valué" })
        let error = DatabaseConnectionError.safe(SQLServerError.loginFailed(number: 18456, message: "super-secret reader User ID=reader"))
        #expect(!error.description.contains("super-secret") && !error.description.contains("reader"))
        let encoded = String(decoding: try JSONEncoder().encode(metadata), as: UTF8.self)
        #expect(!encoded.contains("fixture-secret") && !encoded.contains("fixture-user") && !encoded.contains("ConnectionString"))
        #expect(metadata.sections.contains { $0.name == "FieldMap1" })
        try Data((text + "[Unsafe]\nNote=Password=fixture-secret\n").utf8).write(to: url)
        #expect(throws: DatabaseConnectionError.self) { try DatabaseLibrary.input(url) }
    }
    @Test func registryDefaultsAndPublicProjection() throws {
        let old = Data(#"{"id":"16a060c9-5934-4e1e-8b94-92debd2f7443","kind":"dblib","enabled":true,"locations":{"source":"SQL.DbLib"}}"#.utf8)
        let value = try JSONDecoder().decode(RegisteredLibrary.self, from: old)
        #expect(value.encryption == .required && value.pinnedCertificateSHA256 == nil)
        let encoded = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(RegisteredLibrary.self, from: encoded) == value)
        let legacyPin = String(String(decoding: old, as: UTF8.self).dropLast()) + ",\"pinnedCertificateSHA256\":\"" + String(repeating: "ab", count: 32) + "\"}"
        #expect(try JSONDecoder().decode(RegisteredLibrary.self, from: Data(legacyPin.utf8)).pinnedCertificateSHA256 == nil)
    }
    @Test func certificateApprovalMatchesOnlyCanonicalEndpoint() throws {
        func connection(_ source: String, _ database: String = "parts") throws -> DbLibConnection {
            try .init("Provider=SQLOLEDB;Server=\(source);Database=\(database);UID=reader;PWD=secret")
        }
        let pin = String(repeating: "ab", count: 32), approved = try connection("HOST")
        let options = DatabaseConnectionOptions(pinnedCertificateSHA256: pin, pinnedCertificateEndpoint: approved.certificateEndpoint)
        guard case let .certificateSHA256(value) = try options.certificateTrust(for: connection("host,1433")) else { Issue.record("Lost approval"); return }
        #expect(value == pin)
        for changed in [try connection("other"), try connection("host,1444"), try connection("host\\instance"), try connection("host", "other"), try connection("host", "PARTS")] {
            #expect(throws: DatabaseConnectionError.self) { try options.certificateTrust(for: changed) }
        }
        let instance = try connection("HOST\\INSTANCE")
        let instanceOptions = DatabaseConnectionOptions(pinnedCertificateSHA256: pin, pinnedCertificateEndpoint: instance.certificateEndpoint)
        guard case .certificateSHA256 = try instanceOptions.certificateTrust(for: connection("host\\instance")) else { Issue.record("Lost instance approval"); return }
    }
    @Test func registryEncryptionKeepsCertificateApprovalAtItsOriginalEndpoint() async throws {
        let root = Corpus.package.appending(path: ".build/n6d-policy/" + UUID().uuidString)
        let catalog = try CatalogFixture.make(directory: root); defer { try? FileManager.default.removeItem(at: root) }
        let url = try CatalogFixture.makeDbLib(for: catalog), config = root.appending(path: "libraries.json")
        let source = try String(contentsOf: url, encoding: .windowsCP1252).replacingOccurrences(of: "Provider=fixture", with: "Provider=SQLOLEDB;Initial Catalog=parts")
        try Data(source.utf8).write(to: url)
        let registry = try LibraryRegistry(url: config), entry = try #require(await registry.add([url], enabled: false).first)
        let pin = String(repeating: "ab", count: 32), endpoint = try DatabaseLibrary.input(url).0.certificateEndpoint
        try await registry.setConnectionOptions(entry.id, encryption: .required, pinnedCertificateSHA256: pin)
        for encryption in [LibraryEncryption.allowUnencrypted, .required] {
            try await registry.setEncryption(entry.id, encryption)
            let saved = try #require(try await LibraryRegistry(url: config).libraries().first)
            #expect(saved.encryption == encryption && saved.pinnedCertificateSHA256 == pin && saved.pinnedCertificateEndpoint == endpoint)
            #expect(saved.locations == entry.locations && !saved.enabled && saved.id == entry.id)
            let options = DatabaseConnectionOptions(encryption: saved.encryption, pinnedCertificateSHA256: saved.pinnedCertificateSHA256,
                pinnedCertificateEndpoint: saved.pinnedCertificateEndpoint)
            guard case let .certificateSHA256(value) = try options.certificateTrust(for: DatabaseLibrary.input(url).0) else { Issue.record("Lost approval"); return }
            #expect(value == pin)
            #expect(try Data(contentsOf: url) == Data(source.utf8))
        }
        // A source changed outside Settings must not gain approval when encryption changes.
        let other = root.appending(path: "Other.DbLib")
        let changed = Data(source.replacingOccurrences(of: "Initial Catalog=parts", with: "Initial Catalog=other").utf8)
        try changed.write(to: url); try changed.write(to: other)
        try await registry.setEncryption(entry.id, .allowUnencrypted)
        let saved = try #require(try await LibraryRegistry(url: config).libraries().first)
        #expect(saved.pinnedCertificateSHA256 == pin && saved.pinnedCertificateEndpoint == endpoint)
        let options = DatabaseConnectionOptions(encryption: saved.encryption, pinnedCertificateSHA256: saved.pinnedCertificateSHA256,
            pinnedCertificateEndpoint: saved.pinnedCertificateEndpoint)
        #expect(throws: DatabaseConnectionError.self) { try options.certificateTrust(for: DatabaseLibrary.input(url).0) }
        try await registry.setLocation(entry.id, role: .source, url: other)
        try await registry.setEncryption(entry.id, .required)
        let relinked = try #require(try await LibraryRegistry(url: config).libraries().first)
        #expect(relinked.pinnedCertificateSHA256 == nil && relinked.pinnedCertificateEndpoint == nil)
        let next = DatabaseConnectionOptions(encryption: relinked.encryption, pinnedCertificateSHA256: relinked.pinnedCertificateSHA256,
            pinnedCertificateEndpoint: relinked.pinnedCertificateEndpoint)
        guard case .system = try next.certificateTrust(for: DatabaseLibrary.input(other).0) else { Issue.record("Reused pin"); return }
        let sqlite = try #require(await registry.add([catalog]).first)
        let afterAdd = try Data(contentsOf: config)
        for id in [UUID(), sqlite.id] {
            await #expect(throws: LibrarySettingsError.self) { try await registry.setEncryption(id, .allowUnencrypted) }
            #expect(try Data(contentsOf: config) == afterAdd)
        }
    }
    @Test func registryEncryptionPreservesApprovalWithoutSourceAccess() async throws {
        let root = Corpus.package.appending(path: ".build/n6d-unavailable/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appending(path: "libraries.json"), id = UUID(), pin = String(repeating: "ab", count: 32)
        // An unusable saved grant must not prevent changing encryption or move approval to another endpoint.
        let entry: [String: Any] = ["id": id.uuidString, "kind": "dblib", "enabled": true, "encryption": "required",
            "pinnedCertificateSHA256": pin, "pinnedCertificateEndpoint": ["host": "approved.invalid", "port": 1433, "database": "parts"],
            "locations": ["source": ["path": root.appending(path: "missing.DbLib").path, "bookmark": Data([1]).base64EncodedString()]]]
        try JSONSerialization.data(withJSONObject: ["version": 1, "entries": [entry]]).write(to: config)
        let registry = try LibraryRegistry(url: config), approved = try #require(await registry.libraries().first)
        for encryption in [LibraryEncryption.allowUnencrypted, .required] {
            try await registry.setEncryption(id, encryption)
            let saved = try #require(try await LibraryRegistry(url: config).libraries().first)
            #expect(saved.encryption == encryption && saved.pinnedCertificateSHA256 == pin && saved.pinnedCertificateEndpoint == approved.pinnedCertificateEndpoint)
            let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
            var stored = try #require((json["entries"] as? [[String: Any]])?.first), expected = entry
            stored.removeValue(forKey: "encryption"); expected.removeValue(forKey: "encryption")
            #expect(NSDictionary(dictionary: stored) == NSDictionary(dictionary: expected))
        }
    }
}

private final class CatalogProbeExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "SwiftiumTests.catalog-probe")
    let release = DispatchSemaphore(value: 0)
    func block() { release.wait() }
    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job), executor = asUnownedTaskExecutor()
        queue.async { job.runSynchronously(on: executor) }
    }
}

/// B260: the limit is a hang guard, not a speed bound. A `.blocksAThread` test waits for one of the few thread-blocking slots
/// inside its time limit (the runner starts the limit before any trait scope), so under load the wait alone exceeded
/// 60 s; the other thread-blocking tests allow 2-5 minutes for the same reason.
@Suite(.serialized, .timeLimit(.minutes(5))) struct DatabaseLibraryLiveTests {
    @Test(.blocksAThread, arguments: [Duration.zero, .milliseconds(10)])
    func catalogTDSPeerRespondsWhileCooperativeWorkerIsBlocked(delay: Duration) async throws {
        // Run with LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 to exhaust the cooperative pool.
        let executor = CatalogProbeExecutor()
        try await Task(executorPreference: executor) {
            let server = try await CatalogTDSServer.start(preloginDelay: delay); defer { server.close() }
            let (entries, entered) = AsyncStream<Void>.makeStream()
            let blocked = Task.detached { entered.yield(()); entered.finish(); executor.block() }
            defer { executor.release.signal(); blocked.cancel() }
            let ready = await entries.first(where: { true })
            try #require(ready != nil)
            let connection = try await SQLServerConnection.open(.init(server.endpoint), login: .init(user: "reader", password: "test;secret"),
                database: "parts", encryption: .allowUnencrypted, timeout: 15)
            defer { connection.close() }
            #expect(try await connection.query(.columns).rows.count == 6)
            #expect(try await connection.query(.select(schema: "dbo", table: "Parts")).rows.count == 2)
            #expect(try await connection.query(.select(schema: "dbo", table: "Extras")).rows.count == 1)
            #expect(server.queries.count == 3)
        }.value
    }
    @Test func explicitPinRetainsEndpointAcrossRefresh() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-refresh-pin/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root)
        let session = try await DatabaseLibrary.connect(url, options: .init(encryption: .allowUnencrypted, pinnedCertificateSHA256: String(repeating: "ab", count: 32)))
        let snapshot = await session.summary().snapshot
        // A refresh reads the DbLib again: a moved endpoint is refused before any login (the approval is for the endpoint it was given at).
        let text = try String(contentsOf: url, encoding: .utf8)
        try Data(text.replacingOccurrences(of: "Initial Catalog=parts", with: "Initial Catalog=other").utf8).write(to: url)
        await #expect(throws: DatabaseConnectionError.self) { try await session.refresh() }
        let unchanged = await session.summary().snapshot
        #expect(server.queries.count == 2 && server.logins == 1 && snapshot == unchanged)
        try Data(text.utf8).write(to: url)
        try await session.refresh()
        let refreshed = await session.summary().snapshot
        // Discovery, one count, then the cache's fresh change stamp.
        #expect(server.queries.count == 5 && server.logins == 2 && snapshot != refreshed && server.queries[4].contains("BINARY_CHECKSUM(*)"))
    }
    @Test func concurrentReadyServersAllowSlowPrelogin() async throws {
        // A busy peer can take more than the former one-second connection budget to answer.
        var servers: [CatalogTDSServer] = []
        defer { for server in servers { server.close() } }
        for _ in 0..<4 { servers.append(try await CatalogTDSServer.start(preloginDelay: .milliseconds(1200))) }
        #expect(Set(servers.map(\.endpoint)).count == 4)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for server in servers {
                group.addTask {
                    let root = Corpus.package.appending(path: ".build/n6-parallel/" + UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: root) }
                    let url = try server.makeDbLib(in: root)
                    let session = try await DatabaseLibrary.connect(url, options: .init(encryption: .allowUnencrypted, timeout: 15))
                    #expect(await session.summary().counts == [2, 1])
                    #expect(server.queries.count == 2)
                }
            }
            try await group.waitForAll()
        }
    }
    @Test(arguments: [true, false], [false, true]) func connectPageRefreshAndPlace(useTableSchema: Bool, unicodeKeys: Bool) async throws {
        let keys = unicodeKeys ? ("\u{00e9}", "e\u{0301}") : ("A", "B")
        let server = try await CatalogTDSServer.start(partKeys: keys); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-live/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root, useTableSchema: useTableSchema)
        try LibraryFixture.schematic(unknown: false).write(to: root.appending(path: "part.SchLib"))
        let options = DatabaseConnectionOptions(encryption: .allowUnencrypted, timeout: 15)
        let session = try await DatabaseLibrary.connect(url, options: options)
        let summary = await session.summary(), page = try await session.page("", table: "Parts")
        #expect(summary.tables[0].columns[2].max_length == 255 && summary.tables[0].columns[2].codepage == 1252 && summary.counts == [2, 1])
        guard case let .connected(host, database, _, tables, rows, encrypted) = await session.connectionStatus else { Issue.record("Not connected"); return }
        #expect(host == "127.0.0.1" && database == "parts" && tables == 2 && rows == 3 && !encrypted)
        #expect(page.total == 2 && page.rows.count == 2 && page.rows.allSatisfy { $0.duplicateKeyCount == 1 })
        #expect(page.rows[1].record.cells[1] == .null && page.rows[1].record.cells[4] == .null)
        #expect(page.rows[0].diagnostics.contains { $0.contains("UserWhere") })
        let a = page.rows[0].record.key, b = page.rows[1].record.key
        #expect(page.rows[0].record.cells[0].display.utf8.elementsEqual(keys.0.utf8))
        #expect(page.rows[1].record.cells[0].display.utf8.elementsEqual(keys.1.utf8))
        // The fake serves one revision per connection: the dropped count makes the refresh log in again and read the change.
        server.changeRow()
        try await session.refresh()
        #expect(server.logins == 2)
        #expect(try await session.inspect(a).record.cells[1] == .text("20.50"))
        #expect(try await session.inspect(b).record.cells[1] == .null)
        #expect(await session.summary().snapshot != summary.snapshot)
        await #expect(throws: CatalogError.self) { try await session.page("", table: "Parts", expectedSnapshot: summary.snapshot) }
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        let loaded = try await PartCatalog.load(url, root: root, store: store, owner: owner, connectionOptions: options)
        let result = try #require(await PartCatalog.search(keys.0, in: [loaded.source]).first { $0.name.utf8.elementsEqual(keys.0.utf8) })
        let choice = try await PartCatalog.prepare(result)
        guard case let .insert(fragment, _) = try choice.edit(at: .init()) else { Issue.record("Missing placement"); return }
        #expect(!fragment.drawingOrder.isEmpty && choice.database?.record.cells[0].display.utf8.elementsEqual(keys.0.utf8) == true)
        _ = await store.releaseCatalog(owner)
        #expect(!server.queries.contains { $0.contains("WHERE Stock") || $0.contains("[Disabled]") })
        // A stopped server: the connection fails with a redacted status, and nothing falls back to a stored copy.
        server.close()
        do { _ = try await DatabaseLibrary.connect(url, options: .init(encryption: .allowUnencrypted, timeout: 0.1)); Issue.record("Connected to a stopped server") }
        catch let error as DatabaseConnectionError { guard case .failed("Network", _) = error.status else { Issue.record("Expected the failed status"); return } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["SQL.DbLib", "part.SchLib"])
    }
    /// L3: connect is the discovery and one count (no row read), a page is two statements (rows, duplicate keys), a refresh discovers again,
    /// and nothing is written to disk: not beside the DbLib, not under Application Support.
    @Test func connectReadsNoRowsAndAPageIsThreeStatements() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-statements/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root)
        let support = SupportFolder.url.appending(path: "Catalogs")
        let before = (try? FileManager.default.contentsOfDirectory(atPath: support.path)) ?? []
        let openStart = ContinuousClock.now
        let session = try await DatabaseLibrary.connect(url, options: .init(encryption: .allowUnencrypted))
        PerfBaseline.check("catalog-open-dblib", .loading, ContinuousClock.now - openStart, ["catalog.statements": server.queries.count])
        #expect(server.queries.count == 2 && server.queries[0].contains("[INFORMATION_SCHEMA].[COLUMNS]") && server.queries[1].hasPrefix("SELECT 0, COUNT_BIG(*)"))
        let pageStart = ContinuousClock.now
        let page = try await session.page("", table: "Parts")
        PerfBaseline.check("catalog-page", .interactive, ContinuousClock.now - pageStart, ["catalog.statements": server.queries.count - 2])
        // The table's stamp first (kept with its snapshot, so the next probe does not read it again), its repeated keys (once per
        // load), its rows.
        #expect(page.rows.count == 2 && server.queries.count == 5 && server.queries[2].contains("BINARY_CHECKSUM(*)") && server.queries[3].contains("HAVING COUNT_BIG(*) > 1"))
        try await session.refresh()
        #expect(server.queries.count == 8 && server.queries[5].contains("COLUMNPROPERTY") && server.queries[6].hasPrefix("SELECT 0, COUNT_BIG(*)") && server.queries[7].contains("BINARY_CHECKSUM(*)") && server.logins == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["SQL.DbLib"])
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: support.path)) ?? []) == before)
    }
    /// Refresh runs discovery again: a column the server gained shows in the summary and a page after it reads six cells; a key that
    /// is a SQL ntext column cannot be grouped, so its page counts duplicates as unknown instead of failing.
    @Test func refreshDiscoversANewColumnAndAnNtextKeyPagesWithoutGroups() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-rediscover/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root)
        let session = try await DatabaseLibrary.connect(url, options: .init(encryption: .allowUnencrypted))
        let first = try await session.page("", table: "Parts").rows[0].record.key
        let before = await session.summary().tables[0].columns.count
        server.addNoteColumn()
        try await session.refresh()
        let after = await session.summary().tables[0].columns.map(\.name)
        #expect(before == 5 && after.last == "Note")
        let page = try await session.page("", table: "Parts")
        #expect(page.rows.count == 2 && page.rows[0].record.cells.count == 6 && page.rows[0].record.cells[5] == .text("n"))
        // The handle from before the refresh belongs to a table whose shape changed: it no longer resolves.
        await #expect(throws: CatalogError.self) { try await session.inspect(first) }
        let ntext = try await CatalogTDSServer.start(keyType: "ntext"); defer { ntext.close() }
        let other = root.appending(path: "ntext")
        let live = try await DatabaseLibrary.connect(try ntext.makeDbLib(in: other), options: .init(encryption: .allowUnencrypted))
        let rows = try await live.page("", table: "Parts").rows
        // The server cannot group an ntext key: no statement does; the session counts the keys of its snapshot in memory.
        #expect(rows.count == 2 && rows.allSatisfy { $0.duplicateKeyCount == 1 } && !ntext.queries.contains { $0.contains("COUNT_BIG(*) AS [n]") })
    }
    /// A key of a non-exact type (date) is keyless for the handles, so the backend gives no counts and the callers count it themselves:
    /// a repeated key is still refused on the page and in Place Part.
    @Test func aRepeatedDateKeyIsStillRefused() async throws {
        let server = try await CatalogTDSServer.start(partKeys: ("A", "A"), keyType: "date"); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-date-key/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root)
        let session = try await DatabaseLibrary.connect(url, options: .init(encryption: .allowUnencrypted))
        #expect(try await session.page("", table: "Parts").rows.map(\.duplicateKeyCount) == [2, 2])
        let result = try await session.partQuery(.init(category: .init(source: url, schema: "dbo", table: "Parts")))
        #expect(result.tree.rows.count == 2 && result.tree.rows.allSatisfy { $0.refusal?.contains("used by 2 rows") == true })
    }
    /// A read that reconnects and fails the login throws the redacted error: no server text, user or password.
    @Test func aReconnectWhoseLoginFailsIsRedacted() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-redact/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await DatabaseLibrary.connect(try server.makeDbLib(in: root), options: .init(encryption: .allowUnencrypted))
        server.dropNext(); server.failNextLogin()
        do { _ = try await session.page("", table: "Parts"); Issue.record("The page succeeded") }
        catch {
            let text = String(describing: error)
            #expect(error is DatabaseConnectionError && text.contains("login failed") && !text.contains("reader") && !text.contains("secret") && !text.contains("Login failed for user"))
        }
        let status = await session.connectionStatus
        if case let .failed(_, message)? = status { #expect(!message.contains("reader") && !message.contains("secret")) }
    }
    /// A live session over a `StubCatalogBackend` (what hosted tests bind): pages, inspects by key and refreshes.
    @Test func stubBackendSessionPagesInspectsAndRefreshes() async throws {
        let stub = try StubCatalogBackend()
        let (catalog, counts) = try await stub.definition()
        let session = CatalogSession(url: URL(filePath: "/stub/SQL.DbLib"), backend: stub, catalog: catalog, counts: counts,
            status: .connected(host: "stub", database: "parts", time: Date(), tables: counts.count, rows: counts.reduce(0, +), encrypted: false), options: .init())
        let summary = await session.summary(), table = summary.tables[0]
        #expect(summary.counts == counts && counts[0] > 0)
        let calls = stub.calls.count
        let page = try await session.page("", schema: table.schema, table: table.name, limit: 2)
        // No probe on a read (the probe runs on a user action only): the table's first load reads its own stamp, then its rows.
        #expect(page.total == counts[0] && page.rows.count == min(2, counts[0]) && stub.calls.count - calls <= 3 && Array(stub.calls[calls...].prefix(2)) == ["changeStamp", "rows"])
        let first = try #require(page.rows.first)
        #expect(try await session.inspect(first.record.key).record.cells == first.record.cells)
        let foreign = CatalogRecordKey(catalog: UUID(), schema: table.schema, table: table.name, row: 0)
        await #expect(throws: CatalogError.self) { try await session.inspect(foreign) }
        try await session.refresh()
        let refreshed = await session.summary().snapshot
        #expect(refreshed != summary.snapshot && stub.calls.contains("schema"))
        await #expect(throws: CatalogError.self) { try await session.page("", schema: table.schema, table: table.name, expectedSnapshot: summary.snapshot) }
        await #expect(throws: CommandError.self) { try await session.undo() }
        #expect(await session.summary().counts == counts)
        stub.failNext(SQLServerError.transport)
        await #expect(throws: DatabaseConnectionError.self) { try await session.refresh() }
        guard case .failed("Network", _)? = await session.connectionStatus else { Issue.record("Expected the failed status"); return }
        let retired = await session.retire()
        #expect(retired && stub.calls.last == "close")
    }
    /// Q7: the probe behind Home's Test Connection logs in and reads the column discovery only: no table SELECT, nothing written.
    @Test func probeReadsColumnsOnlyAndWritesNothing() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-probe/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root)
        let probe = try await DatabaseLibrary.probe(url, options: .init(encryption: .allowUnencrypted, timeout: 15))
        #expect(probe.host == "127.0.0.1" && probe.database == "parts" && !probe.encrypted)
        #expect(probe.tables.map(\.name) == ["Parts", "Extras"] && probe.tables[0].columns.map(\.name) == ["MPN", "Value", "SymbolPath", "Symbol", "Stock"])
        #expect(server.queries.count == 1 && server.queries[0].contains("[INFORMATION_SCHEMA].[COLUMNS]"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["SQL.DbLib"])
        server.close()
        await #expect(throws: DatabaseConnectionError.self) { try await DatabaseLibrary.probe(url, options: .init(encryption: .allowUnencrypted, timeout: 0.1)) }
    }
    /// B1906: a DbLib naming the wrong port fails; the connection edit on the editor's text reaches the server unsaved (`probe(data:)`),
    /// then saved through the DbLib editor the file connects, the password kept.
    @Test func connectionEditReachesTheServerBeforeAndAfterSave() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/b1906-connection/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root), port = Int(server.endpoint.split(separator: ",")[1])!
        try Data(try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: server.endpoint, with: "127.0.0.1,1").utf8).write(to: url)
        let options = DatabaseConnectionOptions(encryption: .allowUnencrypted, timeout: 15)
        await #expect(throws: DatabaseConnectionError.self) { try await DatabaseLibrary.probe(url, options: .init(encryption: .allowUnencrypted, timeout: 1)) }
        let editor = try await DocumentStore().dbLibEditor(at: url)
        let before = await editor.current.document
        #expect(try before.connectionFields() == .init(server: "127.0.0.1", port: 1, database: "parts", user: "reader"))
        let fields = DbLibConnectionFields(server: "127.0.0.1", port: port, database: "parts", user: "reader")
        let edited = try DbLibCommand.verified(.setConnection(fields), to: before).text
        #expect(try await DatabaseLibrary.probe(data: edited.originalData, options: options).database == "parts")
        #expect(try Data(contentsOf: url) == before.originalData)
        _ = try await editor.apply([.init(.setConnection(fields))], base: await editor.current.token, label: "Edit Connection")
        try await editor.save()
        #expect(try Data(contentsOf: url) == edited.originalData)
        #expect(try DatabaseLibrary.connection(in: Data(contentsOf: url)).login.password == "test;secret")
        #expect(try await DatabaseLibrary.probe(url, options: options).tables.map(\.name) == ["Parts", "Extras"])
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTIUM_LIVE_SQL"] != nil))
    func ownerLiveDatabaseCounts() async throws {
        let url = URL(filePath: ProcessInfo.processInfo.environment["SWIFTIUM_LIVE_SQL"]!)
        let session = try await DatabaseLibrary.connect(url, options: .init(encryption: .allowUnencrypted))
        let summary = await session.summary()
        print("Tables: \(summary.tables.count), rows: \(summary.counts.reduce(0, +))")
    }
    /// DF-1217: the merged Suppliers sort (`COALESCE(NULLIF(c, N'') COLLATE ..., ...)`) runs on the live server and orders by the first
    /// non-empty field of the group, both directions, both collations. SELECT only (pages); prints counts and column names, never rows.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTIUM_LIVE_SQL"] != nil))
    func ownerLiveMergedSupplierSort() async throws {
        let url = URL(filePath: ProcessInfo.processInfo.environment["SWIFTIUM_LIVE_SQL"]!)
        let session = try await DatabaseLibrary.connect(url, options: .init(encryption: .allowUnencrypted))
        // The group the view model builds (`mergedSortColumns`): Supplier n then Supplier Part Number n, in n order.
        func group(_ table: CatalogTable) -> [String] {
            func find(_ pattern: String, _ n: Int) -> String? { table.columns.first { $0.name.range(of: "^" + pattern + "\\s*\(n)$", options: [.regularExpression, .caseInsensitive]) != nil }?.name }
            return (1...20).flatMap { n in [find("Supplier", n), find("Supplier\\s*Part\\s*Number", n)].compactMap { $0 } }
        }
        let tables = await session.summary().tables
        let (table, names) = try #require(tables.map { ($0, group($0)) }.first { $0.1.count >= 2 })
        let lead = names[0], rest = Array(names.dropFirst())
        print("RESULT merged-supplier-sort table columns: \(names)")
        var laterOnly = 0
        for (mode, descending) in [(CatalogSearchMode.binary, false), (.binary, true), (.unicodeFolded, false), (.unicodeFolded, true)] {
            let sort = CatalogSort(column: lead, direction: descending ? .descending : .ascending, mode: mode, alternates: rest)
            let page = try await session.page("", schema: table.schema, table: table.name, sort: sort, limit: 200)
            let keys: [String] = page.rows.map { row in
                let cells = Dictionary(uniqueKeysWithValues: zip(row.columns.map(\.name), row.record.cells))
                return names.lazy.compactMap { cells[$0]?.text }.first { !$0.isEmpty } ?? ""
            }
            if mode == .binary && !descending {
                laterOnly = page.rows.filter { row in
                    let cells = Dictionary(uniqueKeysWithValues: zip(row.columns.map(\.name), row.record.cells))
                    return (cells[lead]?.text ?? "").isEmpty && names.contains { !((cells[$0]?.text ?? "").isEmpty) }
                }.count
            }
            // Empty keys sort first ascending (NULL), last descending; compare the non-empty ones' neighbours only.
            func ordered(_ a: String, _ b: String) -> Bool {
                if a.isEmpty || b.isEmpty { return descending ? b.isEmpty : a.isEmpty }
                let c = mode == .binary ? (Array(a.utf16).lexicographicallyPrecedes(Array(b.utf16)) ? -1 : a == b ? 0 : 1)
                    : (a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedAscending ? -1 : a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame ? 0 : 1)
                return descending ? c >= 0 : c <= 0
            }
            let violations = zip(keys, keys.dropFirst()).filter { !ordered($0, $1) }.count
            print("RESULT merged-supplier-sort mode=\(mode) desc=\(descending) rows=\(page.rows.count) total=\(page.total) nonEmpty=\(keys.filter { !$0.isEmpty }.count) violations=\(violations)")
            #expect(violations == 0 && !page.rows.isEmpty)
        }
        print("RESULT merged-supplier-sort rows placed by a later supplier (first page, asc binary): \(laterOnly)")
    }
    /// Timings only on the owner's live catalog (SELECT only: no apply, undo, redo, addColumn or saveMapping): row counts per enabled
    /// table, the Place Part steps on the largest table (open, two keystrokes, a repeat), a Records page, an inspect, the change probe and
    /// the alternative probes with their rights (sys.partitions, index usage stats, Change Tracking, @@DBTS, rowversion columns). Prints
    /// table names, counts and times only, never rows or credentials; a refused right is a row of the table, not a failure.
    /// Run with `SWIFTIUM_LIVE_SQL=<path of the owner's SQL.DbLib>`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTIUM_LIVE_SQL"] != nil))
    func ownerLiveTimings() async throws {
        let url = URL(filePath: ProcessInfo.processInfo.environment["SWIFTIUM_LIVE_SQL"]!), options = DatabaseConnectionOptions(encryption: .allowUnencrypted)
        func ms(_ d: Duration) -> String { String(format: "%.1f", Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15) }
        var report: [(String, String, String, String)] = []
        let start = ContinuousClock.now
        let connected = try await SQLServerCatalogBackend.connect(url, options: options), backend = connected.backend
        let session = CatalogSession(url: url, backend: backend, catalog: connected.catalog, counts: connected.counts, status: connected.status, options: options)
        let opened = ContinuousClock.now - start
        print(PerfBaseline.line("catalog-live-open", .loading, opened))
        report.append(("connect + discovery + counts", "ok", ms(opened), "2 statements"))
        let tables = await session.summary().tables
        for (table, count) in zip(tables, connected.counts) { print("RESULT live-rows \(table.schema).\(table.name): \(count)") }
        print("RESULT live-rows total: \(connected.counts.reduce(0, +)) in \(tables.count) tables")
        let largest = try #require(zip(tables, connected.counts).max { $0.1 < $1.1 }?.0)
        let category = PartCategoryID(source: url, schema: largest.schema, table: largest.name)
        func step(_ name: String, perf: String? = nil, _ body: () async throws -> Void) async {
            let before = backend.statementCount, start = ContinuousClock.now
            do {
                try await body()
                let elapsed = ContinuousClock.now - start
                if let perf { print(PerfBaseline.line(perf, .interactive, elapsed)) }
                report.append((name, "ok", ms(elapsed), "\(backend.statementCount - before) statements"))
            }
            catch { report.append((name, "error", ms(ContinuousClock.now - start), "\(type(of: error))")) }
        }
        // Place Part: categories (counts per table) plus the shown table's query, as the picker runs them on open and per keystroke.
        func placePart(_ text: String) async throws {
            _ = try await session.partCategories(source: url, text: text, filters: [:])
            _ = try await session.partQuery(PartQuery(category: category, text: text))
        }
        await step("Place Part open (\(largest.name))", perf: "catalog-live-part-query-refresh") { try await placePart("") }
        await step("keystroke 1 \"1\"") { try await placePart("1") }
        await step("keystroke 2 \"10\"") { try await placePart("10") }
        await step("repeat \"10\" (cache)") { try await placePart("10") }
        var first: CatalogRecordKey?
        await step("Records page (\(largest.name))", perf: "catalog-live-page") { first = try await session.page("", schema: largest.schema, table: largest.name).rows.first?.record.key }
        await step("Records page again (cache)") { _ = try await session.page("", schema: largest.schema, table: largest.name) }
        if let first { await step("row inspect") { _ = try await session.inspect(first) } }
        let keys = tables.map { CatalogTableKey(schema: $0.schema, table: $0.name) }, one = [CatalogTableKey(schema: largest.schema, table: largest.name)]
        await step("changeStamps, all tables (COUNT_BIG + CHECKSUM_AGG)") { _ = try await backend.changeStamps(keys) }
        await step("changeStamps, all tables again") { _ = try await backend.changeStamps(keys) }
        await step("changeStamps, largest table only (Records page probe)") { _ = try await backend.changeStamps(one) }
        // Alternative probes, raw SELECTs on a second connection of the same login.
        let (link, shapes) = backend.state.withLock { ($0.link, $0.shapes) }
        func open() async throws -> SQLServerConnection { try await DatabaseLibrary.open(link.configuration, options: link.options, trust: link.trust) }
        var raw = try await open()
        defer { raw.close() }
        func probe(_ name: String, _ text: String, _ detail: (SQLResult) -> String) async -> SQLResult? {
            let start = ContinuousClock.now
            do {
                let result = try await raw.query(SQLQuery(text: text))
                report.append((name, "ok", ms(ContinuousClock.now - start), detail(result)))
                return result
            } catch SQLServerError.server(let number, _) {
                // 229, 262, 297, 300, 916: a refused permission (the server text is not printed).
                report.append((name, [229, 262, 297, 300, 916].contains(number) ? "refused" : "error", ms(ContinuousClock.now - start), "server error \(number)"))
            } catch { report.append((name, "error", ms(ContinuousClock.now - start), "\(type(of: error))")) }
            // The client closes the connection on any failed request: the next probe logs in again.
            raw.close()
            if let next = try? await open() { raw = next }
            return nil
        }
        func scalar(_ r: SQLResult) -> String {
            guard let value = r.rows.first?.first else { return "no row" }
            if case let .integer(v) = value { return "\(v)" }
            return value == .null ? "NULL" : "\(value)"
        }
        let dbts = await probe("@@DBTS (start)", "SELECT CAST(@@DBTS AS BIGINT)", scalar)
        let ids = try shapes.map { shape in
            let name = try SQLQuery.quoteIdentifier(shape.table.schema) + "." + SQLQuery.quoteIdentifier(shape.table.name)
            return "OBJECT_ID(N'" + name.replacingOccurrences(of: "'", with: "''") + "')"
        }.joined(separator: ", ")
        let exact = connected.counts.reduce(0, +)
        _ = await probe("sys.partitions row counts", "SELECT p.object_id, SUM(p.rows) FROM sys.partitions AS p WHERE p.index_id IN (0, 1) AND p.object_id IN (\(ids)) GROUP BY p.object_id") { r in
            let sum = r.rows.reduce(Int64(0)) { if case let .integer(v)? = $1.last { $0 + v } else { $0 } }
            return "\(r.rows.count)/\(shapes.count) tables, sum \(sum) (COUNT_BIG \(exact))"
        }
        _ = await probe("dm_db_index_usage_stats", "SELECT CAST(DATEDIFF(SECOND, MAX(last_user_update), GETDATE()) AS BIGINT) FROM sys.dm_db_index_usage_stats WHERE database_id = DB_ID()") {
            "last user update \(scalar($0)) s ago"
        }
        _ = await probe("CHANGE_TRACKING_CURRENT_VERSION()", "SELECT CHANGE_TRACKING_CURRENT_VERSION()") { "version \(scalar($0)) (NULL: off)" }
        _ = await probe("sys.change_tracking_databases", "SELECT COUNT_BIG(*) FROM sys.change_tracking_databases WHERE database_id = DB_ID()") { "\(scalar($0)) row (1: CT on)" }
        _ = await probe("sys.change_tracking_tables", "SELECT COUNT_BIG(*) FROM sys.change_tracking_tables") { "\(scalar($0)) tracked tables" }
        _ = await probe("rowversion columns (database)", "SELECT COUNT_BIG(*) FROM sys.columns AS c JOIN sys.types AS t ON c.user_type_id = t.user_type_id WHERE t.name IN (N'timestamp', N'rowversion')") {
            "\(scalar($0)) in the database, \(shapes.filter { $0.rowversion != nil }.count) in enabled tables"
        }
        _ = await probe("@@DBTS (end)", "SELECT CAST(@@DBTS AS BIGINT)") { "\(scalar($0)) (start \(dbts.map(scalar) ?? "-"))" }
        let width = max(40, report.map(\.0.count).max() ?? 0)
        print("RESULT live-timings")
        print("| " + "method".padding(toLength: width, withPad: " ", startingAt: 0) + " | result  |       ms | detail")
        for (name, status, time, detail) in report {
            print("| " + name.padding(toLength: width, withPad: " ", startingAt: 0) + " | " + status.padding(toLength: 7, withPad: " ", startingAt: 0)
                + " | " + String(repeating: " ", count: max(0, 8 - time.count)) + time + " | " + detail)
        }
    }
}

@Suite struct DbLibConnectionPolicyTests {
    @Test func registryPersistsOnlyConnectionPolicy() async throws {
        let root = Corpus.package.appending(path: ".build/n6-policy/" + UUID().uuidString)
        let fixture = try CatalogFixture.make(directory: root); defer { try? FileManager.default.removeItem(at: root) }
        let url = try CatalogFixture.makeDbLib(for: fixture), config = root.appending(path: "libraries.json")
        let source = try String(contentsOf: url, encoding: .windowsCP1252).replacingOccurrences(of: "Provider=fixture", with: "Provider=SQLOLEDB;Initial Catalog=parts")
        try Data(source.utf8).write(to: url)
        let registry = try LibraryRegistry(url: config), entry = try #require(await registry.add([url]).first)
        #expect(entry.encryption == .required)
        let pin = String(repeating: "ab", count: 32)
        try await registry.setConnectionOptions(entry.id, encryption: .allowUnencrypted, pinnedCertificateSHA256: pin)
        let reopened = try LibraryRegistry(url: config), saved = try #require(await reopened.libraries().first)
        #expect(saved.encryption == .allowUnencrypted && saved.pinnedCertificateSHA256 == pin)
        #expect(saved.pinnedCertificateEndpoint == (try DatabaseLibrary.input(url).0.certificateEndpoint))
        let text = String(decoding: try Data(contentsOf: config), as: UTF8.self)
        #expect(!text.contains("fixture-secret") && !text.contains("fixture-user"))
        await #expect(throws: LibrarySettingsError.self) { try await registry.setConnectionOptions(entry.id, encryption: .required, pinnedCertificateSHA256: "bad") }
        #expect(try Data(contentsOf: config) == Data(text.utf8))
    }
    @Test func relinkDropsCertificateApproval() async throws {
        let server = try await CatalogTDSServer.start(); defer { server.close() }
        let root = Corpus.package.appending(path: ".build/n6-relink/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try server.makeDbLib(in: root), other = try server.makeDbLib(in: root.appending(path: "other"))
        let registry = try LibraryRegistry(url: root.appending(path: "libraries.json"))
        let entry = try #require(await registry.add([url]).first)
        let pin = String(repeating: "ab", count: 32)
        try await registry.setConnectionOptions(entry.id, encryption: .allowUnencrypted, pinnedCertificateSHA256: pin)
        let approved = try #require(await registry.libraries().first)
        let options = DatabaseConnectionOptions(encryption: .allowUnencrypted, pinnedCertificateSHA256: approved.pinnedCertificateSHA256,
            pinnedCertificateEndpoint: approved.pinnedCertificateEndpoint)
        let original = try String(contentsOf: url, encoding: .utf8)
        try Data(original.replacingOccurrences(of: "Initial Catalog=parts", with: "Initial Catalog=other").utf8).write(to: url)
        await #expect(throws: DatabaseConnectionError.self) { try await DatabaseLibrary.connect(url, options: options) }
        #expect(server.queries.isEmpty)
        try await registry.setLocation(entry.id, role: .source, url: other)
        let reopened = try LibraryRegistry(url: root.appending(path: "libraries.json"))
        let relinked = try #require(await reopened.libraries().first)
        #expect(relinked.pinnedCertificateSHA256 == nil && relinked.pinnedCertificateEndpoint == nil)
        let next = DatabaseConnectionOptions(encryption: relinked.encryption, pinnedCertificateSHA256: relinked.pinnedCertificateSHA256,
            pinnedCertificateEndpoint: relinked.pinnedCertificateEndpoint)
        guard case .system = try next.certificateTrust(for: DatabaseLibrary.input(other).0) else { Issue.record("Reused pin"); return }
        let session = try await DatabaseLibrary.connect(other, options: next)
        #expect(await session.summary().counts == [2, 1])
    }
}
