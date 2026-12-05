import Foundation
import Network
import Security
import Testing

/// An independent TLS server fixture. The only identity is a generated, public test identity.
final class TLSTestPeer: @unchecked Sendable {
    private let connection: NWConnection
    private let worker = DispatchQueue(label: "SwiftiumSQLTests.TLS")
    private var context: SSLContext?
    private var negotiating = true
    private var incoming: [UInt8] = []
    private var outgoing: [UInt8] = []
    private var ioError: (any Error)?
    init(_ connection: NWConnection) { self.connection = connection }

    func start() async throws {
        try await run { peer in
            let identity = try Self.identity()
            let context = try #require(SSLCreateContext(nil, .serverSide, .streamType))
            peer.context = context
            try peer.check(SSLSetCertificate(context, [identity] as CFArray))
            try peer.check(SSLSetProtocolVersionMin(context, .tlsProtocol12))
            try peer.check(SSLSetProtocolVersionMax(context, .tlsProtocol12))
            try peer.check(SSLSetConnection(context, Unmanaged.passUnretained(peer).toOpaque()))
            try peer.check(SSLSetIOFuncs(context, { ref, data, length in
                let peer = Unmanaged<TLSTestPeer>.fromOpaque(ref).takeUnretainedValue()
                do {
                    let bytes = try peer.readWire(length.pointee)
                    bytes.withUnsafeBytes { data.copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }
                    return noErr
                } catch { peer.ioError = error; length.pointee = 0; return errSSLClosedAbort }
            }, { ref, data, length in
                let peer = Unmanaged<TLSTestPeer>.fromOpaque(ref).takeUnretainedValue()
                do { try peer.writeWire(Array(UnsafeRawBufferPointer(start: data, count: length.pointee))); return noErr }
                catch { peer.ioError = error; length.pointee = 0; return errSSLClosedAbort }
            }))
            while true {
                let status = SSLHandshake(context)
                if let error = peer.ioError { throw error }
                if status == noErr { break }
                guard status == errSSLWouldBlock else { try peer.check(status); continue }
            }
            #expect(peer.incoming.isEmpty && peer.outgoing.isEmpty)
            peer.negotiating = false
        }
    }
    static func identity() throws -> SecIdentity {
        let data = try Data(contentsOf: Bundle.module.url(forResource: "localhost", withExtension: "p12", subdirectory: "Fixtures")!)
        var items: CFArray?
        let options = [kSecImportExportPassphrase: "fixture", kSecImportToMemoryOnly: true] as CFDictionary
        guard SecPKCS12Import(data as CFData, options, &items) == errSecSuccess else { throw PeerError.packet }
        let values = try #require(items as? [[String: Any]])
        return try #require(values.first?[kSecImportItemIdentity as String]) as! SecIdentity
    }
    func read(_ count: Int) async throws -> [UInt8] {
        try await run { peer in
            let context = peer.context!
            var bytes = [UInt8](repeating: 0, count: count), offset = 0
            while offset < count {
                var processed = 0
                let remaining = count - offset
                let status = bytes.withUnsafeMutableBytes { SSLRead(context, $0.baseAddress!.advanced(by: offset), remaining, &processed) }
                if let error = peer.ioError { throw error }
                guard status == noErr || status == errSSLWouldBlock else { try peer.check(status); continue }
                guard processed > 0 else { throw PeerError.closed }
                offset += processed
            }
            return bytes
        }
    }
    func write(_ bytes: [UInt8]) async throws {
        try await run { peer in
            var processed = 0
            let status = bytes.withUnsafeBytes { SSLWrite(peer.context!, $0.baseAddress!, bytes.count, &processed) }
            if let error = peer.ioError { throw error }
            try peer.check(status)
            #expect(processed == bytes.count)
        }
    }
    private func run<T: Sendable>(_ body: @escaping @Sendable (TLSTestPeer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            worker.async { [self] in
                do { continuation.resume(returning: try body(self)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    private func check(_ status: OSStatus) throws { if status != noErr { throw PeerError.tls(status) } }
    private enum PeerError: Error { case closed, timeout, tls(OSStatus), packet }
    private func readWire(_ count: Int) throws -> [UInt8] {
        if !negotiating { return try rawRead(count) }
        var result: [UInt8] = []
        while result.count < count {
            if incoming.isEmpty {
                let header = try rawRead(8)
                guard header[0] == 0x12 else { throw PeerError.packet }
                let length = Int(header[2]) * 256 + Int(header[3])
                guard length > 8 else { throw PeerError.packet }
                incoming = try rawRead(length - 8)
            }
            let take = min(count - result.count, incoming.count)
            result += incoming.prefix(take); incoming.removeFirst(take)
        }
        return result
    }
    private func writeWire(_ bytes: [UInt8]) throws {
        if !negotiating { try rawWrite(bytes); return }
        outgoing += bytes
        while outgoing.count >= 5 {
            let count = Int(outgoing[3]) * 256 + Int(outgoing[4]) + 5
            if outgoing.count < count { break }
            let record = Array(outgoing.prefix(count)); outgoing.removeFirst(count)
            let length = record.count + 8
            try rawWrite([0x12, 1, UInt8(length >> 8), UInt8(length & 255), 0, 0, 1, 0] + record)
        }
    }
    private func rawRead(_ count: Int) throws -> [UInt8] {
        let result = PeerWait<[UInt8]>()
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
            if let error { result.finish(.failure(error)) }
            else if let data, data.count == count { result.finish(.success(Array(data))) }
            else { result.finish(.failure(PeerError.closed)) }
        }
        return try result.wait()
    }
    private func rawWrite(_ bytes: [UInt8]) throws {
        let result = PeerWait<Bool>()
        connection.send(content: Data(bytes), completion: .contentProcessed { error in
            result.finish(error.map { .failure($0) } ?? .success(true))
        })
        _ = try result.wait()
    }
    private final class PeerWait<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private let signal = DispatchSemaphore(value: 0)
        private var result: Result<T, any Error>?
        func finish(_ value: Result<T, any Error>) { lock.lock(); result = value; lock.unlock(); signal.signal() }
        func wait() throws -> T {
            guard signal.wait(timeout: .now() + 3) == .success else { throw PeerError.timeout }
            lock.lock(); defer { lock.unlock() }
            return try result!.get()
        }
    }
}

/// Independent TDS 7.x server side for Network TLS 1.3: answers PRELOGIN with ENCRYPT_ON, then carries
/// its handshake in small type-4 packets, so every record spans packets. Like SQL Server it fails
/// the connection unless the client's whole handshake, up to its encrypted Finished (the first
/// type-23 record), arrives in PRELOGIN packets and only raw records follow.
final class TDSServerTestFramer: NWProtocolFramerImplementation {
    static let label = "TDSServerTest"
    static let definition = NWProtocolFramer.Definition(implementation: TDSServerTestFramer.self)
    static func options() throws -> NWProtocolFramer.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, try #require(sec_identity_create(TLSTestPeer.identity())))
        let options = NWProtocolFramer.Options(definition: definition)
        options["tls"] = tls
        return options
    }
    private let tls: NWProtocolTLS.Options?
    private var phase = 0 // 0: PRELOGIN, 1: TLS handshake in packets, 2: raw TLS records
    private var framed: [UInt8] = [] // client handshake bytes not yet split into records
    private var framedFinished = false
    init(framer: NWProtocolFramer.Instance) { tls = framer.options["tls"] as? NWProtocolTLS.Options }
    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
    private func bytes(_ framer: NWProtocolFramer.Instance, _ count: Int, consume: Bool) -> [UInt8]? {
        var result: [UInt8]?
        _ = framer.parseInput(minimumIncompleteLength: count, maximumLength: count) { buffer, _ in
            guard let buffer, buffer.count == count else { return 0 }
            result = Array(buffer); return consume ? count : 0
        }
        return result
    }
    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while true {
            guard let start = bytes(framer, 5, consume: false) else { return 5 }
            if start[0] == 0x12, phase < 2 {
                guard let header = bytes(framer, 8, consume: false) else { return 8 }
                let length = Int(header[2]) << 8 | Int(header[3])
                guard length > 8 else { framer.markFailed(error: nil); return 0 }
                guard let packet = bytes(framer, length, consume: true) else { return length }
                if phase == 0 {
                    let response: [UInt8] = [0, 0, 11, 0, 6, 1, 0, 17, 0, 1, 255, 15, 0, 0, 0, 0, 0, 1]
                    framer.writeOutput(data: [4, 1, 0, UInt8(response.count + 8), 0, 0, 1, 0] + response)
                    guard let tls, (try? framer.prependApplicationProtocol(options: tls)) != nil else { framer.markFailed(error: nil); return 0 }
                    phase = 1; framer.markReady(); continue
                }
                framed += packet.dropFirst(8)
                while framed.count >= 5, framed.count >= (Int(framed[3]) << 8 | Int(framed[4])) + 5 {
                    if framed[0] == 23 { framedFinished = true }
                    framed.removeFirst((Int(framed[3]) << 8 | Int(framed[4])) + 5)
                }
                framer.deliverInput(data: Data(packet.dropFirst(8)), message: .init(instance: framer), isComplete: false)
            } else if (20...23).contains(start[0]), phase == 2 || (phase == 1 && framedFinished && framed.isEmpty) {
                phase = 2
                let length = (Int(start[3]) << 8 | Int(start[4])) + 5
                guard let record = bytes(framer, length, consume: true) else { return length }
                framer.deliverInput(data: Data(record), message: .init(instance: framer), isComplete: false)
            } else { framer.markFailed(error: nil); return 0 }
        }
    }
    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        guard phase < 2 else { try? framer.writeOutputNoCopy(length: messageLength); framer.passThroughOutput(); return }
        _ = framer.parseOutput(minimumIncompleteLength: messageLength, maximumLength: messageLength) { buffer, _ in
            guard let buffer else { return 0 }
            for (index, offset) in stride(from: 0, to: buffer.count, by: 100).enumerated() {
                let end = min(buffer.count, offset + 100), length = end - offset + 8
                // The first header is split 5+3 with a pause, so the client sees five contiguous bytes first.
                let header: [UInt8] = [4, end == buffer.count ? 1 : 0, 0, UInt8(length), 0, 0, UInt8(truncatingIfNeeded: index + 1), 0]
                framer.writeOutput(data: Array(header.prefix(5)))
                if index == 0 { Thread.sleep(forTimeInterval: 0.02) }
                framer.writeOutput(data: Array(header.dropFirst(5)))
                framer.writeOutput(data: Array(buffer[offset..<end]))
            }
            return buffer.count
        }
    }
}
