import Foundation
import AltiumFormats
import SwiftiumModel

/// The app and headless clients use one safe DbLib metadata/compatibility boundary.
public enum DatabaseLibrary {
    public static func definition(at url: URL) async throws -> DbLibDefinition {
        let task = Task.detached { try DbLibReader.read(url) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    public static func validate(_ definition: DbLibDefinition, session: CatalogSession) async throws {
        try DbLibReader.validate(definition, catalog: await session.definition())
    }
}
