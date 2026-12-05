import CryptoKit
import Darwin
import Dispatch
import Foundation
import Synchronization

/// Shared by session operations and their lower-level preserving writers.
public enum SafeWrite {
    public enum Step: Sendable, CaseIterable { case createTemporary, write, sync, replace, directorySync }
    public typealias Checkpoint = @Sendable (Step, URL) throws -> Void
    /// Serialize final authorization and replacement against a controller being revoked.
    public typealias Publication = @Sendable (() throws -> Void) throws -> Void
    @TaskLocal public static var checkpoint: Checkpoint?
    @TaskLocal public static var backupDirectory: URL?
    @TaskLocal public static var beforeBackupLink: (@Sendable (URL) throws -> Void)?
    /// Failure injection: runs before an in-place write's rollback (read where `Stage` is made, like `beforeBackupLink`).
    @TaskLocal public static var beforeRollback: (@Sendable (URL) throws -> Void)?
    private static var backupFolder: URL { backupDirectory ?? SupportFolder.url.appending(path: "SaveBackups") }
    private static let inPlaceAllowed = Mutex(true)
    /// DF-134 (owner decision 2026-11-03): the command line never saves in place; set once at startup. The app keeps the fallback.
    public static func disableInPlaceFallback() { inPlaceAllowed.withLock { $0 = false } }
    /// A save whose folder cannot be written, in a process that never writes in place.
    public struct InPlaceDisabled: Error, LocalizedError, CustomStringConvertible, Sendable {
        public var description: String { errorDescription ?? "" }
        public let file: String, underlying: any Error
        public var errorDescription: String? { "\(file): Swiftium needs write access to its folder to save it; the command line does not save in place (\(underlying.localizedDescription))" }
    }
    public static func privateDirectory() throws -> URL {
        let directory = backupFolder
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }

    /// DF-134: an in-place write (file-only grant) cut short by a crash or a failed rollback left its destination different
    /// from both the old bytes (its private backup) and the new ones. Only the user can tell a torn write from an edit made
    /// since: `resolve` restores the backup or keeps the file.
    public struct InterruptedWrite: Sendable, Equatable {
        public let destination, journal: URL
        /// SHA-256 of the destination bytes inspected; `resolve` refuses once they changed.
        public let fingerprint: Data
        public let fileSize, backupSize: Int
        /// When the interrupted write began.
        public let date: Date?
    }
    /// Thrown instead of reading or publishing a file that has an undecided interrupted write (see `interruptedWrite`).
    public struct DecisionPending: Error, LocalizedError, Sendable, Equatable {
        public let write: InterruptedWrite
        public init(write: InterruptedWrite) { self.write = write }
        public var errorDescription: String? {
            "An interrupted save left \(write.destination.lastPathComponent) different from its backup. Restore the backup or keep the file as it is."
        }
    }
    /// Inspects `url` inside a coordinated read of it (a writer that journals waits for, or finished before, the scan; the
    /// caller must not be within a coordinated write of `url`). Nothing is pending without a journal naming `url` (by path or
    /// by file identity), while its writer still runs (journal locked), while `url` or the backup folder is missing; a
    /// destination holding the old or the new bytes, or a journal whose backup is gone (decided), is cleaned up silently.
    /// Only a confirmed absent file counts as missing: any other read failure throws and keeps every recovery file.
    public static func interruptedWrite(at url: URL) throws -> InterruptedWrite? {
        try coordinateRead(at: url) { _ in try pendingLocked(url) }
    }
    /// A matching journal is locked by a running writer (typically of the same file under another path): not absence, so the
    /// inspection refuses transiently instead of letting the caller proceed without a decision.
    public struct SaveInProgress: Error, LocalizedError, Sendable, Equatable {
        public let file: URL
        public init(file: URL) { self.file = file }
        public var errorDescription: String? { "A save of \(file.lastPathComponent) is in progress; try again." }
    }
    /// Runs `body` (reads of `url`) inside the same coordinated access as the inspection; throws `DecisionPending`. Copy what
    /// is read out of any mapping: it can change once the coordination ends.
    public static func withChecked<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        try coordinateRead(at: url) { _ in
            if let pending = try pendingLocked(url) { throw DecisionPending(write: pending) }
            return try body(url)
        }
    }
    /// The bytes of `url` (owned, never mapped), read inside the same coordinated access as the inspection.
    public static func readChecked(_ url: URL) throws -> Data { try withChecked(url) { try Data(contentsOf: $0) } }
    /// Inside a coordination of `url`.
    static func pendingLocked(_ url: URL) throws -> InterruptedWrite? {
        let identity = fileIdentity(url)
        for journal in try journalFiles(in: backupFolder) {
            guard let lock = try lockedJournal(journal, naming: url, identity: identity) else { continue }
            defer { close(lock) }
            guard let current = try readIfPresent(url) else { continue }
            guard let old = try readIfPresent(copy(of: journal, "backup")), current != old,
                  try readIfPresent(copy(of: journal, "tmp")) != current else { discard(journal); continue }
            let date = (try? FileManager.default.attributesOfItem(atPath: journal.path))?[.modificationDate] as? Date
            return InterruptedWrite(destination: url, journal: journal, fingerprint: Data(SHA256.hash(data: current)),
                                    fileSize: current.count, backupSize: old.count, date: date)
        }
        return nil
    }
    /// The user's decision: write the backup back in place (`restore`) or keep the destination as it is. Returns false, having
    /// changed nothing, when the destination or the journal changed since `pending` was inspected. Never call it within a
    /// coordinated write of the destination.
    public static func resolve(_ pending: InterruptedWrite, restore: Bool) throws -> Bool {
        try coordinateWrite(at: pending.destination) { _ in
            guard let lock = try lockedJournal(pending.journal, naming: pending.destination, identity: fileIdentity(pending.destination)) else { return false }
            defer { close(lock) }
            guard let current = try readIfPresent(pending.destination), Data(SHA256.hash(data: current)) == pending.fingerprint else { return false }
            if restore {
                // In place, as the interrupted write: a crash here leaves the journal for the same decision.
                let old = try Data(contentsOf: copy(of: pending.journal, "backup")), handle = try FileHandle(forWritingTo: pending.destination)
                defer { try? handle.close() }
                try Stage.overwrite(handle, with: old)
                guard try Data(contentsOf: pending.destination) == old else { throw CocoaError(.fileWriteUnknown) }
            }
            discard(pending.journal)
            return true
        }
    }
    static func isMissing(_ error: Error) -> Bool {
        let failure = error as NSError
        return (failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError)
            || (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT))
            || ((failure.userInfo[NSUnderlyingErrorKey] as? NSError).map { $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOENT) } ?? false)
    }
    /// Nil only for a confirmed absent file.
    static func readIfPresent(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) } catch where isMissing(error) { return nil }
    }
    private static func journalFiles(in folder: URL) throws -> [URL] {
        do { return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "journal" } }
        catch where isMissing(error) { return [] }
    }
    fileprivate struct Identity: Equatable { let device: dev_t, inode: ino_t }
    private static func fileIdentity(_ url: URL) -> Identity? {
        var status = stat()
        return stat(url.path, &status) == 0 ? Identity(device: status.st_dev, inode: status.st_ino) : nil
    }
    /// A journal holds the destination's path, then its device and inode: a file renamed since still matches by identity, and
    /// when the journal recorded an identity a different file now at the path does not match by path.
    private static func names(_ journal: URL, _ url: URL, _ identity: Identity?) throws -> Bool {
        guard let data = try readIfPresent(journal) else { return false }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let recorded = lines.count > 1 ? lines[1] : nil
        let same = identity.map { "\($0.device) \($0.inode)" == recorded }
        if URL(filePath: lines[0]).resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path { return same ?? true || recorded == nil }
        return same ?? false
    }
    /// The journal's lock, unless it is gone or names another file. A matching journal still locked by its writer throws
    /// `SaveInProgress`.
    fileprivate static func lockedJournal(_ journal: URL, naming url: URL, identity: Identity?) throws -> Int32? {
        let lock = open(journal.path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
        guard lock >= 0 else {
            if errno == ENOENT { return nil }
            guard errno == EWOULDBLOCK else { throw Stage.posixError() }
            if try names(journal, url, identity) { throw SaveInProgress(file: url) }
            return nil
        }
        do { if try names(journal, url, identity) { return lock } } catch { close(lock); throw error }
        close(lock); return nil
    }
    static func copy(of journal: URL, _ kind: String) -> URL { journal.deletingPathExtension().appendingPathExtension(kind) }
    /// Backup first, journal last: a journal left without its backup is a decided write.
    static func discard(_ journal: URL) {
        for kind in ["backup", "tmp"] { try? FileManager.default.removeItem(at: copy(of: journal, kind)) }
        unlink(journal.path)
    }
    public static func permissionDenied(_ error: Error) -> Bool {
        let failure = error as NSError
        return (failure.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(failure.code))
            || (failure.domain == NSCocoaErrorDomain && failure.code == NSFileWriteNoPermissionError)
    }
    /// Whether this process can create a file in `folder` now, security scopes included: the same create a `Stage` starts with.
    public static func canCreateFiles(in folder: URL) -> Bool {
        let probe = folder.appending(path: ".swiftium-\(UUID().uuidString).tmp")
        let descriptor = open(probe.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard descriptor >= 0 else { return false }
        close(descriptor); unlink(probe.path)
        return true
    }
    public static func write(_ bytes: Data, to url: URL, replacing: Bool = true) throws {
        let stage = try Stage(bytes, to: url, replacing: replacing)
        defer { stage.remove() }
        try stage.commit()
    }

    /// The members have already been durably written; publish a new complete output set exclusively.
    public static func publishDirectory(_ stage: URL, to url: URL) throws {
        try Task.checkCancellation()
        let descriptor = open(url.deletingLastPathComponent().path, O_RDONLY)
        guard descriptor >= 0 else { throw Stage.posixError() }
        defer { close(descriptor) }
        try checkpoint?(.replace, url)
        guard renamex_np(stage.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw Stage.posixError() }
        do { try checkpoint?(.directorySync, url); try Stage.syncDirectory(descriptor) }
        catch {
            guard rename(url.path, stage.path) == 0 else { throw Stage.posixError() }
            try? Stage.syncDirectory(descriptor)
            throw error
        }
    }

    /// Takes ownership of staged output sets. Keep every old set until all directory publications succeed.
    public static func replaceDirectories(_ sets: [(stage: URL, destination: URL)]) throws {
        var published: [(stage: URL, destination: URL, existed: Bool)] = []
        var retained = Set<URL>()
        defer {
            for set in sets where !retained.contains(set.stage) { try? FileManager.default.removeItem(at: set.stage) }
        }
        do {
            for set in sets {
                try Task.checkCancellation()
                let descriptor = open(set.destination.deletingLastPathComponent().path, O_RDONLY)
                guard descriptor >= 0 else { throw Stage.posixError() }
                defer { close(descriptor) }
                let attributes = try? FileManager.default.attributesOfItem(atPath: set.destination.path)
                let existed = attributes != nil
                if existed, attributes?[.type] as? FileAttributeType != .typeDirectory { throw CocoaError(.fileWriteUnsupportedScheme) }
                try checkpoint?(.replace, set.destination)
                let flags = existed ? RENAME_SWAP : RENAME_EXCL
                guard renamex_np(set.stage.path, set.destination.path, UInt32(flags)) == 0 else { throw Stage.posixError() }
                published.append((set.stage, set.destination, existed))
                try checkpoint?(.directorySync, set.destination)
                try Stage.syncDirectory(descriptor)
                try Task.checkCancellation()
            }
        } catch {
            var rollbackError: Error?
            for set in published.reversed() {
                let result = set.existed
                    ? renamex_np(set.stage.path, set.destination.path, UInt32(RENAME_SWAP))
                    : rename(set.destination.path, set.stage.path)
                if result != 0 {
                    // A failed rollback must leave the previous set at its staging path for recovery.
                    retained.insert(set.stage); rollbackError = Stage.posixError()
                }
                let descriptor = open(set.destination.deletingLastPathComponent().path, O_RDONLY)
                if descriptor >= 0 { try? Stage.syncDirectory(descriptor); close(descriptor) }
            }
            throw rollbackError ?? error
        }
    }

    /// Split staging from publication so asynchronous format/conflict checks still precede replacement.
    public struct Stage: Sendable {
        public let bytes: Data
        private let url, temporary: URL
        private let replacing, inPlace: Bool
        private let posixMode: UInt16?
        private let hook: Checkpoint?
        private let backupLinkHook, rollbackHook: (@Sendable (URL) throws -> Void)?

        public init(_ bytes: Data, to url: URL, posixMode: UInt16? = nil, replacing: Bool = true) throws {
            self.url = url; self.replacing = replacing; self.posixMode = posixMode; hook = SafeWrite.checkpoint
            backupLinkHook = SafeWrite.beforeBackupLink; rollbackHook = SafeWrite.beforeRollback
            let folder = url.deletingLastPathComponent()
            var temporary = folder.appending(path: ".swiftium-\(UUID().uuidString).tmp")
            var inPlace = false
            let descriptor: Int32
            do {
                try hook?(.createTemporary, url)
                descriptor = try Self.create(temporary)
            } catch {
                guard SafeWrite.permissionDenied(error), replacing, FileManager.default.fileExists(atPath: url.path) else { throw error }
                guard SafeWrite.inPlaceAllowed.withLock({ $0 }) else { throw InPlaceDisabled(file: url.lastPathComponent, underlying: error) }
                // A file-only security grant cannot rename siblings: write in place with a durable private backup and a
                // journal, so a rollback or the user (`SafeWrite.interruptedWrite`) restores it. Grant the folder for atomic saves.
                temporary = try SafeWrite.privateDirectory().appending(path: ".swiftium-\(UUID().uuidString).tmp")
                descriptor = try Self.create(temporary); inPlace = true
            }
            self.temporary = temporary; self.inPlace = inPlace
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            do {
                try hook?(.write, url)
                try handle.write(contentsOf: bytes)
                try hook?(.sync, url)
                try handle.synchronize(); try handle.close()
                let reread = try Data(contentsOf: temporary)
                guard reread == bytes else { throw CocoaError(.fileWriteUnknown) }
                self.bytes = reread
            } catch { try? handle.close(); try? FileManager.default.removeItem(at: temporary); throw error }
        }
        private static func create(_ url: URL) throws -> Int32 {
            let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL, mode_t(0o600))
            guard descriptor >= 0 else { throw posixError(in: url.deletingLastPathComponent()) }
            return descriptor
        }
        private var journal: URL { SafeWrite.copy(of: temporary, "journal") }
        /// Keeps the staged bytes of an in-place write whose rollback failed: its journal stays for `interruptedWrite`.
        public func remove() {
            if inPlace, FileManager.default.fileExists(atPath: journal.path) { return }
            try? FileManager.default.removeItem(at: temporary)
        }
        /// Foundation replacement may wait on file services; keep it off Swift's cooperative executor.
        public func commitAsync(publication: @escaping Publication = { try $0() }) async throws {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try commit(publication: publication) })
                }
            }
        }
        /// From the capture of the rollback source through the caller's final checks (in `publication`), the publication
        /// and its rollback, cooperating writers of `url` wait (`coordinateWrite`). Never call it within a coordinated write
        /// of `url`.
        public func commit(publication: Publication = { try $0() }) throws {
            try Task.checkCancellation()
            try SafeWrite.coordinateWrite(at: url) { _ in
                // Only `resolve` clears an undecided interrupted write: a save must not bury its backup or be undone by it.
                if let pending = try SafeWrite.pendingLocked(url) { throw DecisionPending(write: pending) }
                if inPlace { try hook?(.replace, url); try publication { try commitInPlace() } } else { try commitAtomic(publication: publication) }
            }
        }
        private func commitAtomic(publication: Publication) throws {
            let manager = FileManager.default, folder = url.deletingLastPathComponent()
            let directory = open(folder.path, O_RDONLY)
            guard directory >= 0 else { throw Self.posixError(in: folder) }
            defer { close(directory) }
            let backup = folder.appending(path: ".swiftium-\(UUID().uuidString).backup")
            var keepBackup = false
            defer { if !keepBackup { try? manager.removeItem(at: backup) } }
            let exists = manager.fileExists(atPath: url.path)
            if exists {
                guard replacing else { throw POSIXError(.EEXIST) }
                let attributes = try manager.attributesOfItem(atPath: url.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileWriteUnsupportedScheme) }
            }
            try hook?(.replace, url)
            try publication {
                // The rollback source is the file the caller's final check just accepted.
                if exists {
                    do {
                        try backupLinkHook?(url)
                        try manager.linkItem(at: url, to: backup)
                    } catch {
                        // Filesystems without hard links still support atomic replacement with a synced rollback copy.
                        try manager.copyItem(at: url, to: backup)
                        let saved = try FileHandle(forWritingTo: backup)
                        do { try saved.synchronize(); try saved.close() } catch { try? saved.close(); throw error }
                    }
                }
                var published = false
                do {
                    if exists {
                        // Foundation retains the original file's permissions, ACLs and extended attributes.
                        _ = try manager.replaceItemAt(url, withItemAt: temporary)
                    } else {
                        if let posixMode { try manager.setAttributes([.posixPermissions: NSNumber(value: posixMode)], ofItemAtPath: temporary.path) }
                        guard renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw Self.posixError(in: folder) }
                    }
                    published = true
                    let saved = try FileHandle(forWritingTo: url)
                    do { try saved.synchronize(); try saved.close() } catch { try? saved.close(); throw error }
                    try hook?(.directorySync, url)
                    try Self.syncDirectory(directory)
                    if exists { try manager.removeItem(at: backup) }
                } catch {
                    // Keep the backup if rollback itself fails: never delete the only original copy.
                    if exists {
                        guard rename(backup.path, url.path) == 0 else { keepBackup = true; throw Self.posixError() }
                    } else if published { try manager.removeItem(at: url) }
                    try? Self.syncDirectory(directory)
                    throw error
                }
                // Cleanup follows the durable publication. A second sync persists removal of the backup.
                try? Self.syncDirectory(directory)
            }
        }
        /// Runs inside the coordination and after the caller's final check, so the rollback source and the written handle
        /// are the file that check accepted.
        private func commitInPlace() throws {
            let original = try Data(contentsOf: url)
            // Until the write is decided, the journal names the destination of `temporary` (new bytes) and its backup (old
            // ones); its lock marks this writer live. Journal first: one left without a backup is decided. A failed rollback
            // keeps all three for `SafeWrite.interruptedWrite`.
            let lock = try Self.createJournal(journal, naming: url)
            var keep = false
            defer { if !keep { SafeWrite.discard(journal) }; close(lock) }
            // Do not inherit failure injection while making the safety copy.
            try SafeWrite.$checkpoint.withValue(nil) { try SafeWrite.write(original, to: SafeWrite.copy(of: journal, "backup"), replacing: false) }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            do {
                try Self.overwrite(handle, with: bytes)
                try hook?(.directorySync, url)
                guard try Data(contentsOf: url) == bytes else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                do {
                    try rollbackHook?(url); try Self.overwrite(handle, with: original)
                    guard try Data(contentsOf: url) == original else { throw CocoaError(.fileWriteUnknown) }
                } catch { keep = true; throw error }
                throw error
            }
        }
        /// Writes `bytes` over the whole file in place, durably.
        static func overwrite(_ handle: FileHandle, with bytes: Data) throws {
            try handle.seek(toOffset: 0); try handle.write(contentsOf: bytes)
            try handle.truncate(atOffset: UInt64(bytes.count)); try handle.synchronize()
        }
        /// Creates the locked journal of an in-place write naming `url` and makes it durable.
        private static func createJournal(_ journal: URL, naming url: URL) throws -> Int32 {
            let descriptor = open(journal.path, O_RDWR | O_CREAT | O_EXCL | O_EXLOCK, mode_t(0o600))
            guard descriptor >= 0 else { throw posixError() }
            var status = stat()
            let identity = stat(url.path, &status) == 0 ? "\n\(status.st_dev) \(status.st_ino)" : ""
            let path = Array((url.resolvingSymlinksInPath().path + identity).utf8), folder = open(journal.deletingLastPathComponent().path, O_RDONLY)
            defer { if folder >= 0 { close(folder) } }
            guard Darwin.write(descriptor, path, path.count) == path.count, fsync(descriptor) == 0, folder >= 0, (try? syncDirectory(folder)) != nil else {
                let failure = posixError(); unlink(journal.path); close(descriptor); throw failure
            }
            return descriptor
        }
        fileprivate static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        /// The same errno, naming the folder the failed call worked in (`NSFilePathErrorKey`), so a message can say which path was denied.
        fileprivate static func posixError(in folder: URL) -> NSError {
            NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: folder.path])
        }
        fileprivate static func syncDirectory(_ descriptor: Int32) throws {
            if fsync(descriptor) != 0, errno != EINVAL, errno != ENOTSUP { throw posixError() }
        }
    }
}
