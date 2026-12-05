import Foundation
import Network
import Testing
@testable import SwiftiumSQL

private final class ServerCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, any Error>?
    private var continuation: CheckedContinuation<Void, any Error>?
    func finish(_ result: Result<Void, any Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result; let waiter = continuation; continuation = nil; lock.unlock()
        waiter?.resume(with: result)
    }
    func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result { lock.unlock(); continuation.resume(with: result) }
            else { self.continuation = continuation; lock.unlock() }
        }
    }
}

private final class FakeTDS: @unchecked Sendable {
    enum Mode: Sendable { case rows, loginError, serverError, stallPrelogin, stallQuery, refuseEncryption, loginOnlyEncryption, encrypted, loginOnlyTLS, forceTLS, trustFailure, tls13, badRecordType, badRecordLength }
    let listener: NWListener
    let mode: Mode
    let completion = ServerCompletion()
    let queryReceived = ServerCompletion()
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var sni: String?
    /// The TLS server name the client sent (`.tls13` only).
    var serverName: String? { lock.lock(); defer { lock.unlock() }; return sni }
    private let queue = DispatchQueue(label: "SwiftiumSQLTests.server")
    private init(mode: Mode) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        if mode == .tls13 { parameters.defaultProtocolStack.applicationProtocols = [try TDSServerTestFramer.options()] }
        listener = try NWListener(using: parameters)
        self.mode = mode
    }
    static func start(_ mode: Mode) async throws -> FakeTDS {
        let server = try FakeTDS(mode: mode)
        server.listener.newConnectionHandler = { [weak server] connection in
            guard let server else { connection.cancel(); return }
            server.lock.lock(); server.connections.append(connection); let ordinal = server.connections.count; server.lock.unlock()
            connection.start(queue: server.queue)
            Task {
                do { try await server.serve(connection, ordinal: ordinal); server.completion.finish(.success(())) }
                catch { server.completion.finish(.failure(error)) }
            }
        }
        let ready = AsyncThrowingStream<Void, any Error> { continuation in
            server.listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield(()); continuation.finish()
                case .failed(let error), .waiting(let error): continuation.finish(throwing: error)
                default: break
                }
            }
        }
        server.listener.start(queue: server.queue)
        do { for try await _ in ready { break }; return server }
        catch { server.close(); throw error }
    }
    var endpoint: SQLServerEndpoint { get throws { try .init("127.0.0.1,\(listener.port!.rawValue)") } }
    func close() {
        listener.cancel()
        lock.lock(); let current = connections; lock.unlock()
        for connection in current { connection.cancel() }
    }
    private func serve(_ connection: NWConnection, ordinal: Int) async throws {
        var tls: TLSTestPeer?
        // TDSServerTestFramer answers PRELOGIN and runs TLS 1.3 below this connection's reads.
        if mode != .tls13 {
            let prelogin = try await receive(connection, type: 0x12)
            let bad = mode == .badRecordType || mode == .badRecordLength
            let required = mode == .refuseEncryption || mode == .encrypted || mode == .trustFailure || bad || (mode == .forceTLS && ordinal > 1)
            #expect(try TDSCodec.preloginResponse(prelogin) == (required ? 1 : 2))
            if mode == .stallPrelogin { _ = try await read(connection, 1); return }
            // A hand-built PRELOGIN response with VERSION and ENCRYPTION options.
            let encryption: UInt8 = mode == .forceTLS && ordinal == 1 ? 3 : mode == .loginOnlyEncryption || mode == .loginOnlyTLS ? 0 : required && mode != .refuseEncryption ? 1 : 2
            try await send(connection, [0, 0, 11, 0, 6, 1, 0, 17, 0, 1, 255, 15, 0, 0, 0, 0, 0, encryption])
            if mode == .refuseEncryption { return }
            if mode == .forceTLS && ordinal == 1 { connection.cancel(); return }
            if mode == .loginOnlyEncryption || bad {
                let handshake = try await receive(connection, type: 0x12)
                #expect(handshake.first == 0x16) // TLS ClientHello, framed as PRELOGIN
                if !bad { connection.cancel(); return }
                // A raw record of a type outside 20-23, or longer than the TLSCiphertext bound.
                try await write(connection, mode == .badRecordType ? [0x30, 3, 3, 0, 1, 0] : [0x17, 3, 3, 0x48, 0x01])
                _ = try? await read(connection, 1); return
            }
            if mode == .encrypted || mode == .loginOnlyTLS || mode == .forceTLS || mode == .trustFailure {
                let peer = TLSTestPeer(connection)
                try await peer.start()
                tls = peer
            }
        }
        let login = try await receive(connection, type: 0x10, tls: tls)
        if mode == .tls13, let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
            #expect(sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata.securityProtocolMetadata) == .TLSv13)
            let name = sec_protocol_metadata_get_server_name(metadata.securityProtocolMetadata).map { String(cString: $0) }
            lock.withLock { sni = name }
        } else { #expect(mode != .tls13, "TLS metadata") }
        if mode == .loginOnlyTLS { tls = nil }
        #expect(Array(login[4..<8]) == [4, 0, 0, 0x74])
        let clearPassword = utf16("test-secret")
        #expect(!login.windows(ofCount: clearPassword.count).contains(clearPassword))
        if mode == .loginError { try await send(connection, message(18456, "Login denied") + done); return }
        let packetEnv = [UInt8(4)] + bstr("512") + bstr("4096")
        try await send(connection, ack + [0xe3] + le(UInt64(packetEnv.count), 2) + packetEnv + done, tls: tls)
        let query = try await receive(connection, type: 1, tls: tls)
        #expect(Array(query.prefix(22)) == [22, 0, 0, 0, 18, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0])
        #expect(String(bytes: query.dropFirst(22), encoding: .utf16LittleEndian) == "SELECT * FROM [dbo].[parts]")
        queryReceived.finish(.success(()))
        if mode == .stallQuery { _ = try await read(connection, 1); return }
        if mode == .serverError { try await send(connection, message(208, "Missing table") + done); return }
        let fields = column("id", 0x38) + column("name", 0xa7, [20, 0] + western) + column("enabled", 0x68, [1]) + column("price", 0x6a, [5, 9, 2])
        let rows: [UInt8] = [0xd1, 42, 0, 0, 0, 4, 0, 0x63, 0x61, 0x66, 0xe9, 1, 1, 5, 1, 0x39, 0x30, 0, 0, 0xd2, 15]
        let data = [0x81, 4, 0] + fields + rows + done
        // TDS token and value boundaries deliberately differ from packet and TCP boundaries.
        try await send(connection, Array(data.prefix(19)), end: false, id: 1, tls: tls)
        try await send(connection, Array(data[19..<83]), end: false, id: 2, tls: tls)
        try await send(connection, Array(data.dropFirst(83)), id: 3, tls: tls)
    }
    private func send(_ connection: NWConnection, _ bytes: [UInt8], end: Bool = true, id: UInt8 = 1, tls: TLSTestPeer? = nil) async throws {
        let length = bytes.count + 8
        let packet = [4, end ? 1 : 0, UInt8(length >> 8), UInt8(length & 255), 0, 0, id, 0] + bytes
        if let tls { try await tls.write(packet); return }
        for piece in [Array(packet.prefix(3)), Array(packet.dropFirst(3))] { try await write(connection, piece) }
    }
    private func write(_ connection: NWConnection, _ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
    private func receive(_ connection: NWConnection, type: UInt8, tls: TLSTestPeer? = nil) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        while true {
            let header = try await read(connection, 8, tls: tls)
            #expect(header[0] == type)
            bytes += try await read(connection, Int(header[2]) * 256 + Int(header[3]) - 8, tls: tls)
            if header[1] & 1 != 0 { return bytes }
        }
    }
    private func read(_ connection: NWConnection, _ count: Int, tls: TLSTestPeer? = nil) async throws -> [UInt8] {
        if let tls { return try await tls.read(count) }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: Array(data)) }
                else { continuation.resume(throwing: SQLServerError.closed) }
            }
        }
    }
}

private extension Array where Element == UInt8 {
    func windows(ofCount count: Int) -> [[UInt8]] {
        guard self.count >= count else { return [] }
        return (0...(self.count - count)).map { Array(self[$0..<($0 + count)]) }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct SQLConnectionTests {
    private func open(_ server: FakeTDS, timeout: TimeInterval = 3) async throws -> SQLServerConnection {
        try await SQLServerConnection.open(server.endpoint, login: .init(user: "reader", password: "test-secret"), database: "parts", encryption: .allowUnencrypted, timeout: timeout)
    }
    @Test(arguments: [FakeTDS.Mode.encrypted, .loginOnlyTLS, .forceTLS])
    private func tlsLoginAndSelect(mode: FakeTDS.Mode) async throws {
        let server = try await FakeTDS.start(mode); defer { server.close() }
        let certificate = try Data(contentsOf: Bundle.module.url(forResource: "localhost", withExtension: "der", subdirectory: "Fixtures")!)
        let connection = try await SQLServerConnection.open(server.endpoint, login: .init(user: "reader", password: "test-secret"), database: "parts",
            encryption: mode == .encrypted ? .required : .allowUnencrypted, trust: .certificateSHA256(SHA256Digest.hex(Array(certificate))), timeout: 5)
        defer { connection.close() }
        #expect(connection.encrypted == (mode != .loginOnlyTLS))
        let result = try await connection.query(.select(schema: "dbo", table: "parts"))
        #expect(result.rows.count == 2 && result.rows[0][0] == .integer(42))
        if mode != .forceTLS { try await server.completion.wait() }
    }
    /// Network TLS 1.3 server: fragmented framed handshake, raw records after it, SNI for DNS names only.
    @Test(arguments: ["localhost", "127.0.0.1"])
    private func tls13LoginAndSelect(host: String) async throws {
        let server = try await FakeTDS.start(.tls13); defer { server.close() }
        let certificate = try Data(contentsOf: Bundle.module.url(forResource: "localhost", withExtension: "der", subdirectory: "Fixtures")!)
        let connection = try await SQLServerConnection.open(.init("\(host),\(server.listener.port!.rawValue)"), login: .init(user: "reader", password: "test-secret"),
            database: "parts", encryption: .required, trust: .certificateSHA256(SHA256Digest.hex(Array(certificate))), timeout: 5)
        defer { connection.close() }
        #expect(connection.encrypted)
        let result = try await connection.query(.select(schema: "dbo", table: "parts"))
        #expect(result.rows.count == 2 && result.rows[0][0] == .integer(42))
        try await server.completion.wait()
        #expect(server.serverName == (host == "localhost" ? "localhost" : nil))
    }
    /// `localhost` resolves to ::1 and 127.0.0.1 while the peer listens on IPv4 only: the failing or
    /// slower address attempt must neither block nor fail the connection.
    @Test(arguments: 0..<5)
    private func racingAddressesPlaintext(round: Int) async throws {
        let server = try await FakeTDS.start(.rows); defer { server.close() }
        let connection = try await SQLServerConnection.open(.init("localhost,\(server.listener.port!.rawValue)"), login: .init(user: "reader", password: "test-secret"),
            database: "parts", encryption: .allowUnencrypted, timeout: 5)
        defer { connection.close() }
        #expect(try await connection.query(.select(schema: "dbo", table: "parts")).rows.count == 2)
    }
    @Test(arguments: [FakeTDS.Mode.badRecordType, .badRecordLength])
    private func malformedTLSRecordFailsFast(mode: FakeTDS.Mode) async throws {
        let server = try await FakeTDS.start(mode); defer { server.close() }
        await #expect(throws: SQLServerError.protocolError("TLS record")) {
            try await SQLServerConnection.open(server.endpoint, login: .init(user: "reader", password: "test-secret"), database: "parts", timeout: 3)
        }
    }
    @Test func directInputIsBounded() throws {
        let link = TDSLink(limit: 8), wait = TDSWait<[UInt8]>()
        #expect([UInt8](repeating: 0, count: 8).withUnsafeBytes { link.receive($0) })
        #expect(![UInt8](repeating: 0, count: 1).withUnsafeBytes { link.receive($0) })
        link.read(4, wait)
        #expect(throws: SQLServerError.limitExceeded) { try wait.value(deadline: .now()) }
    }
    @Test func tlsTrustFailureCarriesFingerprint() async throws {
        let server = try await FakeTDS.start(.trustFailure); defer { server.close() }
        let certificate = try Data(contentsOf: Bundle.module.url(forResource: "localhost", withExtension: "der", subdirectory: "Fixtures")!)
        await #expect(throws: SQLServerError.trustFailure(fingerprint: SHA256Digest.hex(Array(certificate)))) {
            try await SQLServerConnection.open(server.endpoint, login: .init(user: "reader", password: "test-secret"), database: "parts", timeout: 3)
        }
    }
    @Test func plaintextLoginAndSelect() async throws {
        let server = try await FakeTDS.start(.rows); defer { server.close() }
        let connection = try await open(server); defer { connection.close() }
        #expect(!connection.encrypted)
        let result = try await connection.query(.select(schema: "dbo", table: "parts"))
        #expect(result.columns.map(\.name) == ["id", "name", "enabled", "price"])
        #expect(result.rows == [[.integer(42), .text("café"), .bool(true), .decimal("123.45")], [.null, .null, .null, .null]])
        try await server.completion.wait()
        connection.close()
        await #expect(throws: SQLServerError.closed) { try await connection.query(.tables) }
    }
    @Test func rowCallback() async throws {
        let server = try await FakeTDS.start(.rows); defer { server.close() }
        let connection = try await open(server); defer { connection.close() }
        let columns = try await connection.forEachRow(.select(schema: "dbo", table: "parts")) { row in
            #expect(row.count == 4)
            #expect(row[0] == .integer(42) || row[0] == .null)
        }
        #expect(columns.count == 4)
        try await server.completion.wait()
    }
    @Test func loginError() async throws {
        let server = try await FakeTDS.start(.loginError); defer { server.close() }
        await #expect(throws: SQLServerError.loginFailed(number: 18456, message: "Login denied")) { try await open(server) }
        try await server.completion.wait()
    }
    @Test func serverError() async throws {
        let server = try await FakeTDS.start(.serverError); defer { server.close() }
        let connection = try await open(server); defer { connection.close() }
        await #expect(throws: SQLServerError.server(number: 208, message: "Missing table")) { try await connection.query(.select(schema: "dbo", table: "parts")) }
        try await server.completion.wait()
    }
    /// Premise of `TDSLink.claim`: a framer starts only after its TCP connection is established, so a
    /// connection to a closed port never starts a framer (`connect` would return) and fails instead.
    @Test func framerNeverStartsOnClosedPort() throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let bound = DispatchSemaphore(value: 0)
        listener.newConnectionHandler = { $0.cancel() }
        listener.stateUpdateHandler = { if case .ready = $0 { bound.signal() } }
        listener.start(queue: .global())
        #expect(bound.wait(timeout: .now() + 5) == .success)
        let port = listener.port!.rawValue
        listener.cancel()
        Thread.sleep(forTimeInterval: 0.2)
        let channel = TDSChannel(host: "127.0.0.1", port: port, deadline: .now() + 3)
        defer { channel.cancel() }
        #expect(throws: (any Error).self) { try channel.connect() }
    }
    @Test func preloginTimeout() async throws {
        let server = try await FakeTDS.start(.stallPrelogin); defer { server.close() }
        await #expect(throws: SQLServerError.timeout) { try await open(server, timeout: 0.05) }
    }
    @Test func queryTimeout() async throws {
        let server = try await FakeTDS.start(.stallQuery); defer { server.close() }
        let connection = try await open(server, timeout: 0.5); defer { connection.close() }
        await #expect(throws: SQLServerError.timeout) { try await connection.query(.select(schema: "dbo", table: "parts")) }
    }
    @Test func cancellationClosesConnection() async throws {
        let server = try await FakeTDS.start(.stallQuery); defer { server.close() }
        let connection = try await open(server); defer { connection.close() }
        let query = Task { try await connection.query(.select(schema: "dbo", table: "parts")) }
        try await server.queryReceived.wait()
        query.cancel()
        do { _ = try await query.value; Issue.record("Cancelled query succeeded") }
        catch { #expect(error is CancellationError) }
        await #expect(throws: SQLServerError.closed) { try await connection.query(.tables) }
    }
    @Test func requiredEncryptionNeverSendsLoginInPlaintext() async throws {
        let server = try await FakeTDS.start(.refuseEncryption); defer { server.close() }
        await #expect(throws: SQLServerError.encryptionRequired) {
            try await SQLServerConnection.open(server.endpoint, login: .init(user: "reader", password: "test-secret"), database: "parts", timeout: 3)
        }
        try await server.completion.wait()
    }
    @Test func encryptOffStartsFramedTLS() async throws {
        let server = try await FakeTDS.start(.loginOnlyEncryption); defer { server.close() }
        do { _ = try await open(server); Issue.record("Incomplete TLS server accepted") }
        catch { #expect(error as? SQLServerError != .encryptionRequired) }
        try await server.completion.wait()
    }
}
