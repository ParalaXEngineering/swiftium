import Foundation
import SwiftiumSession

/// A PDF/print request for a schematic (the app's `data(currentSheet:monochrome:)` renders it).
public struct SchematicOutputRequest: Identifiable, Sendable {
    public let id = UUID()
    public let project: ProjectSession
    public let sheet: String
    public let variant: String?
    public let copy: String?
    public let printing: Bool
    public init(project: ProjectSession, sheet: String, variant: String?, copy: String?, printing: Bool) {
        self.project = project; self.sheet = sheet; self.variant = variant; self.copy = copy; self.printing = printing
    }
}
