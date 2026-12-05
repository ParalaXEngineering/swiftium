import AltiumFormats
import Foundation
import SwiftiumFileIO
import SwiftiumModel
import SwiftiumSQL

/// One D1 DbLib edit, verified by reopening: the reader must see exactly the changed values and nothing else different.
public struct DbLibCommand: Command {
    public let edit: DbLibEdit
    public init(_ edit: DbLibEdit) { self.edit = edit }
    public func apply(to document: DbLibText) throws(CommandError) -> DbLibText {
        do { return try Self.verified(edit, to: document).text }
        catch { throw .refused(reason: String(describing: error)) }
    }
    public static func verified(_ edit: DbLibEdit, to document: DbLibText) throws -> (text: DbLibText, changes: [DbLibChange]) {
        let result = try document.applying(edit)
        let before = try DbLibReader.read(data: document.originalData)
        guard let after = try? DbLibReader.read(data: result.text.originalData) else { throw DbLibWriteError.refused("the edited file does not reopen") }
        let touched = Set(result.changes.map { [$0.section, $0.key] })
        func untouched(_ sections: [DbLibDefinition.Section]) -> [DbLibDefinition.Section] {
            sections.map { section in .init(name: section.name, options: section.options.filter { !touched.contains([section.name, $0.first ?? ""]) }) }
        }
        // Add and remove shift the list (a removal renumbers what follows): the other mappings are compared in file order, without their names.
        let kept: Bool
        switch edit {
        case .addFieldMap:
            kept = after.mappings.dropLast().map(\.options) == before.mappings.map(\.options) && after.mappings.last?.name == result.changes.first?.section
        case let .removeFieldMap(mapping):
            let removed = mapping.trimmingCharacters(in: .whitespaces).lowercased()
            kept = after.mappings.map(\.options) == before.mappings.filter { $0.name != removed }.map(\.options)
        default:
            kept = untouched(after.mappings) == untouched(before.mappings)
        }
        guard kept, after.defaults == before.defaults, untouched(after.tables) == untouched(before.tables),
              result.changes.allSatisfy({ change in change.key == "section" || change.section == "databaselinks" || (after.tables + after.mappings).first { $0.name == change.section }?.value(change.key) == change.new }) else {
            throw DbLibWriteError.refused("the edited file does not read back as intended")
        }
        if case let .setConnection(fields) = edit {
            // The live reader's own view of the new string: the endpoint, database and login user the fields name.
            let connection: DbLibConnection
            do { connection = try DatabaseLibrary.connection(in: result.text.originalData) }
            catch let error as DatabaseConnectionError { throw DbLibWriteError.refused("the edited connection is not usable: \(error)") }
            catch { throw DbLibWriteError.refused("the edited connection is not usable") }
            let source = fields.source.hasPrefix("tcp:") ? String(fields.source.dropFirst(4)) : fields.source
            guard (try? SQLServerEndpoint(source)) == connection.endpoint, connection.database == fields.database, connection.login.user == fields.user else {
                throw DbLibWriteError.refused("the edited connection does not read back as intended")
            }
        }
        return result
    }
}

public struct DbLibArchive: EditingArchive {
    public typealias Document = DbLibText
    public typealias Edit = DbLibCommand
    public func check(_ next: DbLibText, from current: DbLibText) async throws { _ = try await savedData(next) }
    public func savedData(_ document: DbLibText) async throws -> Data {
        _ = try DbLibReader.read(data: document.originalData)
        return document.originalData
    }
    // Recovery stays unsupported (the protocol default): a snapshot would copy the connection string into the recovery folder.
}

public typealias DbLibEditingSession = EditingSession<DbLibArchive>

extension EditingSession where Archive == DbLibArchive {
    public static func open(at url: URL) async throws -> DbLibEditingSession {
        let backing = URL(filePath: DocumentStore.locator(url.path)), backups = SafeWrite.backupDirectory
        let data = try await Task.detached {
            // The size-checked URL pass and the bytes are read in one coordinated access with the inspection.
            let data = try InterruptedSave.checked(url, backups: backups) { url -> Data in
                _ = try DbLibReader.read(url)
                return try Data(contentsOf: url)
            }
            _ = try DbLibReader.read(data: data)
            return data
        }.value
        let session = DocumentSession(DbLibText(originalData: data), historyLimit: 100, historyCost: { $0.originalData.count + $1.originalData.count },
            changes: { _, _ in .init(categories: ["dblib"]) }, equal: { $0.originalData == $1.originalData })
        return .init(archive: DbLibArchive(), session: session, url: url, backingURL: backing, diskBytes: data)
    }
    /// The reader's sanitized metadata of the current version (no connection string).
    public func definition() async throws -> DbLibDefinition { try DbLibReader.read(data: await current.document.originalData) }
    /// The state and the definition of that same document (one snapshot), parsed on this actor, off the caller's.
    public func stateAndDefinition() async throws -> (state: EditingState<DbLibText>, definition: DbLibDefinition) {
        let state = await state()
        return (state, try DbLibReader.read(data: state.document.originalData))
    }
}
