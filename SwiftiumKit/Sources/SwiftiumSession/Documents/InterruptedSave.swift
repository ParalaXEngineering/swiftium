import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// DF-134: a file-only (in-place) save cut short by a crash or a failed rollback left the file different from both its
/// private backup and the bytes being saved. Every open of a file such a save can write refuses with this until the user
/// restores the backup or keeps the file as it is (`resolve`); nothing is restored silently.
public struct InterruptedSave: Error, LocalizedError, CustomStringConvertible, Sendable, Equatable {
    public enum Choice: String, Sendable { case restoreBackup, keepFile }
    let pending: SafeWrite.InterruptedWrite
    public var file: URL { pending.destination }
    public var fileSize: Int { pending.fileSize }
    public var backupSize: Int { pending.backupSize }
    /// When the interrupted save began.
    public var savedAt: Date? { pending.date }
    public var description: String {
        "An interrupted save left \(file.lastPathComponent) different from its backup. Restore the backup or keep the file as it is."
    }
    public var errorDescription: String? { description }

    /// Throws the decision pending for `url`. Call it off the main actor before reading `url`; `backups` is the caller's
    /// `SafeWrite.backupDirectory` (task-locals do not reach detached tasks).
    static func refuse(_ url: URL, backups: URL?) throws {
        if let pending = try SafeWrite.$backupDirectory.withValue(backups, operation: { try SafeWrite.interruptedWrite(at: url) }) {
            throw InterruptedSave(pending: pending)
        }
    }
    /// Maps any error that means an undecided interrupted save (this type, or FileIO's refusal to read or publish), so callers
    /// map in one place; nil for every other error.
    public init?(_ error: Error) {
        if let save = error as? InterruptedSave { self = save }
        else if let pending = error as? SafeWrite.DecisionPending { self.init(pending: pending.write) }
        else { return nil }
    }
    init(pending: SafeWrite.InterruptedWrite) { self.pending = pending }
    /// Runs `body` (reads of `url`) inside the same coordinated access as the inspection; throws the pending decision.
    static func checked<T>(_ url: URL, backups: URL?, _ body: (URL) throws -> T) throws -> T {
        do { return try SafeWrite.$backupDirectory.withValue(backups, operation: { try SafeWrite.withChecked(url, body) }) }
        catch { throw InterruptedSave(error) ?? error }
    }
    /// `url`'s bytes (owned), read inside the same coordinated access as the inspection; throws the pending decision.
    static func read(_ url: URL, backups: URL?) throws -> Data { try checked(url, backups: backups) { try Data(contentsOf: $0) } }
    /// For scripts and the CLI: `url`'s bytes unless a decision is pending for it (read in the same coordinated access).
    public static func checkedData(at url: URL) async throws -> Data {
        let backups = SafeWrite.backupDirectory
        return try await Task.detached(priority: .userInitiated) { try read(url, backups: backups) }.value
    }
    /// Runs a save, mapping the FileIO refusal to the typed decision (a save never buries an undecided backup).
    static func mapping<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw InterruptedSave(error) ?? error }
    }
    /// Applies the user's choice; refused when the file changed since this was reported (open it again for a new report).
    public func resolve(_ choice: Choice) async throws {
        let pending = pending
        guard try await Task.detached(priority: .userInitiated, operation: { try SafeWrite.resolve(pending, restore: choice == .restoreBackup) }).value else {
            throw CommandError.refused(reason: "\(file.lastPathComponent) changed since the interrupted save was reported; open it again")
        }
    }
    /// The decision now pending for `url` (a fresh report), nil when none.
    public static func pending(at url: URL) async throws -> InterruptedSave? {
        let backups = SafeWrite.backupDirectory
        do { try await Task.detached(priority: .userInitiated) { try refuse(url, backups: backups) }.value; return nil }
        catch let pending as InterruptedSave { return pending }
    }
    /// Inspects `url` and applies `choice` at once (scripts); false when no decision is pending.
    public static func resolve(at url: URL, _ choice: Choice) async throws -> Bool {
        let backups = SafeWrite.backupDirectory
        do { try await Task.detached(priority: .userInitiated) { try refuse(url, backups: backups) }.value; return false }
        catch let pending as InterruptedSave { try await pending.resolve(choice); return true }
    }
}
