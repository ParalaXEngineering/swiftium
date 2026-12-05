import Foundation
import Network
import Security

final class TDSWait<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var result: Result<Value, any Error>?
    func finish(_ value: Result<Value, any Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = value; lock.unlock(); signal.signal()
    }
    func value(deadline: DispatchTime) throws -> Value {
        guard signal.wait(timeout: deadline) == .success else { throw SQLServerError.timeout }
        lock.lock(); defer { lock.unlock() }
        return try result!.get()
    }
}

/// State shared by a TCP channel and its framer, which runs on Network's framer context.
final class TDSLink: @unchecked Sendable {
    /// `direct`: plaintext buffered for the channel, `handshake`: TLS records travel in PRELOGIN
    /// packets, `stream`: TLS records run on TCP.
    enum Mode { case direct, handshake, stream }
    private let lock = NSLock()
    private let limit: Int
    private var current = Mode.direct
    private var input = ArraySlice<UInt8>()
    private var reader: (count: Int, wait: TDSWait<[UInt8]>)?
    private var failure: (any Error)?
    private var owner: ObjectIdentifier?
    let started = TDSWait<NWProtocolFramer.Instance>()
    /// A framer failure ends a pending ready wait: `markFailed` does not always fail the connection.
    let ready = TDSWait<Bool>()
    /// Direct mode has no flow control, so the buffer is bounded like decoded values.
    init(limit: Int = 64 * 1024 * 1024) { self.limit = limit }
    var mode: Mode {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
    var buffered: Bool { lock.lock(); defer { lock.unlock() }; return !input.isEmpty }
    /// Racing address attempts each get a framer; the first one started serves the channel. Network
    /// starts a framer only after its TCP connection is established (test
    /// `framerNeverStartsOnClosedPort`), so the claim goes to the first TCP-connected address, as the
    /// former SecureTransport transport did. Limit: if that attempt's server stalls or fails PRELOGIN,
    /// the connection fails (timeout or error); there is no failover to another address. Later framers
    /// stay inert (no link, no-op cleanup) until Network cancels them.
    func claim(_ framer: AnyObject) -> Bool {
        lock.lock(); defer { lock.unlock() }
        owner = owner ?? ObjectIdentifier(framer)
        return owner == ObjectIdentifier(framer)
    }
    func receive(_ bytes: UnsafeRawBufferPointer) -> Bool {
        lock.lock()
        guard failure == nil, bytes.count <= limit - input.count else { lock.unlock(); fail(SQLServerError.limitExceeded); return false }
        input.append(contentsOf: bytes); take(); return true
    }
    func read(_ count: Int, _ wait: TDSWait<[UInt8]>) {
        lock.lock()
        if let failure { lock.unlock(); wait.finish(.failure(failure)); return }
        reader = (count, wait); take()
    }
    /// Called locked; unlocks.
    private func take() {
        guard let pending = reader, input.count >= pending.count else { lock.unlock(); return }
        let bytes = Array(input.prefix(pending.count)); input = input.dropFirst(pending.count); reader = nil
        lock.unlock(); pending.wait.finish(.success(bytes))
    }
    /// Keeps the first failure, which names the cause better than the connection teardown.
    @discardableResult func fail(_ error: any Error) -> any Error {
        lock.lock()
        let first = failure ?? error; failure = first
        let pending = reader; reader = nil; lock.unlock()
        pending?.wait.finish(.failure(first)); started.finish(.failure(first)); ready.finish(.failure(first))
        return first
    }
}

/// Sits below TLS. TDS 7.x sends PRELOGIN in plaintext, then wraps TLS handshake records in
/// PRELOGIN packets; Network adds TLS above the framer once it is marked ready.
private final class TDSFramer: NWProtocolFramerImplementation {
    static let label = "TDS"
    static let definition = NWProtocolFramer.Definition(implementation: TDSFramer.self)
    /// TLSCiphertext bound of RFC 5246 6.2.3 (RFC 8446 allows less).
    static let maximumRecord = 16384 + 2048
    private let candidate: TDSLink?
    private var link: TDSLink?
    init(framer: NWProtocolFramer.Instance) { candidate = framer.options["link"] as? TDSLink }
    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        if let candidate, candidate.claim(self) { link = candidate; candidate.started.finish(.success(framer)) }
        return .willMarkReady
    }
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) { link?.fail(SQLServerError.closed); link = nil }
    private func fail(_ framer: NWProtocolFramer.Instance, _ error: SQLServerError) -> Int {
        link?.fail(error); framer.markFailed(error: nil); return 0
    }
    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard let link else { return 0 }
        while true {
            if link.mode == .direct {
                var accepted = true
                let parsed = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { buffer, _ in
                    guard let buffer else { return 0 }
                    accepted = link.receive(UnsafeRawBufferPointer(buffer)); return buffer.count
                }
                if !accepted { return fail(framer, .limitExceeded) }
                if parsed { continue } else { return 0 }
            }
            // TDS packet types (0x12, 0x04) never collide with TLS record types (20-23), so
            // framed handshake records and raw records are both accepted at the boundary.
            var header: [UInt8] = []
            func peek(_ minimum: Int) -> Bool {
                framer.parseInput(minimumIncompleteLength: minimum, maximumLength: 8) { buffer, _ in
                    header = buffer.map { Array($0) } ?? []; return 0
                } && header.count >= minimum
            }
            guard peek(5) else { return 5 }
            let length: Int
            if header[0] == 0x12 || header[0] == 4 {
                // Fragmentation can leave only 5-7 contiguous bytes: ask again for the whole header.
                guard header.count == 8 || peek(8) else { return 8 }
                guard let packet = try? TDSPacket(header: header) else { return fail(framer, .protocolError("TLS handshake packet")) }
                _ = framer.parseInput(minimumIncompleteLength: 8, maximumLength: 8) { _, _ in 8 }
                length = packet.length - 8
            } else {
                length = (Int(header[3]) << 8 | Int(header[4])) + 5
                guard (20...23).contains(header[0]), length <= Self.maximumRecord + 5 else { return fail(framer, .protocolError("TLS record")) }
            }
            guard framer.deliverInputNoCopy(length: length, message: .init(instance: framer), isComplete: false) else { return 0 }
        }
    }
    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        guard link?.mode == .handshake else {
            try? framer.writeOutputNoCopy(length: messageLength); framer.passThroughOutput(); return
        }
        _ = framer.parseOutput(minimumIncompleteLength: messageLength, maximumLength: messageLength) { buffer, _ in
            guard let buffer, let packets = try? TDSPacket.encode(Array(buffer), type: 0x12) else { return 0 }
            for packet in packets { framer.writeOutput(data: packet) }
            return buffer.count
        }
    }
}

/// Blocking calls run only on the driver's private serial worker.
final class TDSChannel: @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "SwiftiumSQL.network")
    private let lock = NSLock()
    private var cancelled = false
    private var wake: (@Sendable () -> Void)?
    var deadline: DispatchTime
    var packetSize = 4096
    private let link: TDSLink?
    private let ready: TDSWait<Bool>
    private var framer: NWProtocolFramer.Instance?
    /// False while I/O bypasses the stack above the framer: PRELOGIN and ENCRYPT_OFF after LOGIN7.
    private var viaConnection = false

    init(host: String, port: UInt16, udp: Bool = false, deadline: DispatchTime) {
        let parameters: NWParameters
        if udp { parameters = .udp; link = nil; ready = TDSWait() } else {
            let link = TDSLink(), framer = NWProtocolFramer.Options(definition: TDSFramer.definition)
            framer["link"] = link
            parameters = NWParameters(tls: nil, tcp: .init())
            parameters.defaultProtocolStack.applicationProtocols = [framer]
            self.link = link; ready = link.ready
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        self.deadline = deadline
    }
    func cancel() {
        lock.lock(); cancelled = true; let notify = wake; lock.unlock()
        notify?(); connection.cancel()
    }
    private func wait<T>(_ value: TDSWait<T>, _ start: () -> Void) throws -> T where T: Sendable {
        lock.lock()
        guard !cancelled else { lock.unlock(); throw SQLServerError.closed }
        wake = { value.finish(.failure(SQLServerError.closed)) }; lock.unlock()
        defer { lock.lock(); wake = nil; lock.unlock() }
        start()
        do { return try value.value(deadline: deadline) }
        catch { cancel(); throw error }
    }
    func connect() throws {
        connection.stateUpdateHandler = { [ready, link] state in
            var error: any Error
            switch state {
            case .ready: ready.finish(.success(true)); return
            // Network reports TLS handshake failures as waiting; it would retry them.
            case .failed(.tls(let status)), .waiting(.tls(let status)): error = SQLServerError.tls(status)
            case .failed: error = SQLServerError.transport
            case .cancelled: error = SQLServerError.closed
            default: return
            }
            if let link { error = link.fail(error) }
            ready.finish(.failure(error))
        }
        // TCP is usable once the framer starts; it reports ready only after TLS, if any.
        if let link { framer = try wait(link.started) { connection.start(queue: queue) } }
        else { _ = try wait(ready) { connection.start(queue: queue) } }
    }
    func rawWrite(_ bytes: [UInt8]) throws {
        let value = TDSWait<Bool>()
        _ = try wait(value) {
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                value.finish(error == nil ? .success(true) : .failure(SQLServerError.transport))
            })
        }
    }
    func rawRead(_ count: Int) throws -> [UInt8] {
        let value = TDSWait<[UInt8]>()
        return try wait(value) {
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                guard error == nil, let data, data.count == count else { value.finish(.failure(SQLServerError.transport)); return }
                value.finish(.success(Array(data)))
            }
        }
    }
    func datagram() throws -> [UInt8] {
        let value = TDSWait<[UInt8]>()
        return try wait(value) {
            connection.receiveMessage { data, _, _, error in
                guard error == nil, let data else { value.finish(.failure(SQLServerError.transport)); return }
                value.finish(.success(Array(data)))
            }
        }
    }
    /// Plaintext goes through the framer directly; TLS sessions use the connection.
    func write(_ bytes: [UInt8]) throws {
        guard !viaConnection, let framer else { try rawWrite(bytes); return }
        lock.lock(); let stopped = cancelled; lock.unlock()
        guard !stopped else { throw SQLServerError.closed }
        framer.async { framer.writeOutput(data: bytes) }
    }
    func read(_ count: Int) throws -> [UInt8] {
        guard !viaConnection, let link else { return try rawRead(count) }
        let value = TDSWait<[UInt8]>()
        return try wait(value) { link.read(count, value) }
    }
    func send(_ bytes: [UInt8], type: UInt8) throws {
        for packet in try TDSPacket.encode(bytes, type: type, size: packetSize) { try write(packet) }
    }
    func response() throws -> TDSInput {
        var ended = false
        return TDSInput([], refill: { [self] in
            if ended { return nil }
            let packet = try TDSPacket(header: read(8))
            guard packet.type == 4, packet.length <= packetSize else { throw SQLServerError.protocolError("response packet") }
            ended = packet.end
            return try read(packet.length - 8)
        })
    }
    func receivePrelogin() throws -> UInt8 {
        var data: [UInt8] = []
        while true {
            let packet = try TDSPacket(header: read(8))
            guard packet.type == 4, data.count + packet.length <= 65536 else { throw SQLServerError.protocolError("PRELOGIN packet") }
            data += try read(packet.length - 8)
            if packet.end { break }
        }
        return try TDSCodec.preloginResponse(data)
    }

    /// ENCRYPT_NOT_SUP: the framer steps aside, so plaintext reads get Network's flow control.
    func startPlaintext() throws {
        guard let link, let framer, !link.buffered else { throw SQLServerError.protocolError("PRELOGIN boundary") }
        _ = try wait(ready) { framer.async { framer.passThroughInput(); framer.passThroughOutput(); framer.markReady() } }
        viaConnection = true
    }
    func startTLS(host: String, trust: SQLServerTrust) throws {
        guard let link, let framer, !link.buffered else { throw SQLServerError.protocolError("TLS handshake boundary") }
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
        // RFC 6066 3: SNI carries DNS names only, never address literals.
        if IPv4Address(host) == nil, IPv6Address(host) == nil { sec_protocol_options_set_tls_server_name(security, host) }
        sec_protocol_options_set_verify_block(security, { _, peer, complete in
            do { try Self.verify(sec_trust_copy_ref(peer).takeRetainedValue(), host: host, trust: trust); complete(true) }
            catch { link.fail(error); complete(false) }
        }, queue)
        link.mode = .handshake
        _ = try wait(ready) {
            framer.async {
                do { try framer.prependApplicationProtocol(options: options); framer.markReady() }
                catch { link.fail(error); framer.markFailed(error: nil) }
            }
        }
        // TLS hands its last handshake flight to the framer before it reports ready, and the framer
        // context is serial: switching there keeps every handshake record framed, LOGIN7 raw.
        let switched = TDSWait<Bool>()
        _ = try wait(switched) { framer.async { link.mode = .stream; switched.finish(.success(true)) } }
        viaConnection = true
    }
    static func verify(_ peer: SecTrust, host: String, trust: SQLServerTrust) throws {
        guard let certificates = SecTrustCopyCertificateChain(peer) as? [SecCertificate], let certificate = certificates.first else {
            throw SQLServerError.tls(errSSLBadCert)
        }
        let fingerprint = SHA256Digest.hex(Array(SecCertificateCopyData(certificate) as Data))
        let accepted: Bool
        switch trust {
        case .system:
            guard SecTrustSetPolicies(peer, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
                  SecTrustSetNetworkFetchAllowed(peer, false) == errSecSuccess else { throw SQLServerError.tls(errSSLBadCert) }
            accepted = SecTrustEvaluateWithError(peer, nil)
        case .certificateSHA256(let pin):
            let normalized = pin.replacingOccurrences(of: ":", with: "").lowercased()
            accepted = normalized.count == 64 && normalized == fingerprint
        }
        guard accepted else { throw SQLServerError.trustFailure(fingerprint: fingerprint) }
    }

    /// ENCRYPT_OFF protects LOGIN7 only; the login response and later batches are plaintext.
    func sendLoginOnlyTLS(_ login: [UInt8]) throws {
        link?.mode = .direct // The server answers LOGIN7 in plaintext, so buffer before sending it.
        try send(login, type: 0x10)
        viaConnection = false
    }
}

final class TDSDriver: @unchecked Sendable {
    private let worker = DispatchQueue(label: "SwiftiumSQL.worker", qos: .userInitiated)
    private let lock = NSLock()
    private var channel: TDSChannel?
    private var cancelled = false
    private let timeout: TimeInterval
    private var password = ""
    private(set) var encrypted = false
    init(timeout: TimeInterval) { self.timeout = timeout }
    func cancel() {
        lock.lock(); cancelled = true; let current = channel; lock.unlock()
        current?.cancel()
    }
    func perform<T: Sendable>(_ body: @escaping @Sendable (TDSDriver) throws -> T) async throws -> T {
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let value: T = try await withCheckedThrowingContinuation { continuation in
                    worker.async { [self] in
                        do {
                            lock.lock(); let stopped = cancelled; let current = channel; lock.unlock()
                            guard !stopped else { throw SQLServerError.closed }
                            current?.deadline = .now() + timeout
                            continuation.resume(returning: try body(self))
                        } catch { cancel(); continuation.resume(throwing: error) }
                    }
                }
                try Task.checkCancellation()
                return value
            } onCancel: { self.cancel() }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    private func replace(host: String, port: UInt16, udp: Bool = false, deadline: DispatchTime) throws -> TDSChannel {
        let next = TDSChannel(host: host, port: port, udp: udp, deadline: deadline)
        lock.lock()
        guard !cancelled else { lock.unlock(); throw SQLServerError.closed }
        let previous = channel; channel = next; lock.unlock()
        previous?.cancel(); try next.connect(); return next
    }
    func open(_ endpoint: SQLServerEndpoint, login: SQLLogin, database: String, encryption: SQLEncryption, trust: SQLServerTrust) throws {
        // Validate credentials before connecting; never include field values in errors.
        let loginBytes = try TDSCodec.login(login, host: endpoint.host, database: database)
        password = login.password
        let deadline = DispatchTime.now() + timeout
        let port: UInt16
        if let instance = endpoint.instance {
            let browser = try replace(host: endpoint.host, port: 1434, udp: true, deadline: deadline)
            try browser.rawWrite(TDSCodec.browserRequest(instance))
            port = try TDSCodec.browserPort(browser.datagram(), instance: instance)
        } else { port = endpoint.port }
        var stream = try replace(host: endpoint.host, port: port, deadline: deadline)
        try stream.send(TDSCodec.prelogin(encryption: encryption == .required ? 1 : 2, instance: endpoint.instance), type: 0x12)
        var negotiated = try stream.receivePrelogin()
        if encryption == .allowUnencrypted, negotiated == 3 {
            // MS-TDS permits the server to close after NOT_SUP/REQ. Restart before any credentials.
            stream = try replace(host: endpoint.host, port: port, deadline: deadline)
            try stream.send(TDSCodec.prelogin(encryption: 1, instance: endpoint.instance), type: 0x12)
            negotiated = try stream.receivePrelogin()
            guard negotiated == 1 || negotiated == 3 else { throw SQLServerError.encryptionRequired }
        }
        guard encryption != .required || negotiated == 1 || negotiated == 3 else { throw SQLServerError.encryptionRequired }
        if negotiated == 2 { try stream.startPlaintext() } else { try stream.startTLS(host: endpoint.host, trust: trust) }
        if negotiated == 0 { try stream.sendLoginOnlyTLS(loginBytes) } else { try stream.send(loginBytes, type: 0x10) }
        encrypted = negotiated == 1 || negotiated == 3
        var response = TDSResponse()
        try response.decode(stream.response(), password: password)
        guard response.loginAcknowledged else { throw SQLServerError.protocolError("missing LOGINACK") }
        if let size = response.packetSize { stream.packetSize = size }
    }
    func query(_ query: SQLQuery, onRow: (@Sendable ([SQLValue]) throws -> Void)? = nil) throws -> SQLResult {
        lock.lock(); let stream = channel; lock.unlock()
        guard let stream else { throw SQLServerError.closed }
        try stream.send(TDSCodec.batch(query), type: 1)
        var response = TDSResponse()
        try response.decode(stream.response(), password: password, onRow: onRow)
        return .init(columns: response.columns, rows: response.rows, messages: response.messages)
    }
}
