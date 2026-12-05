import Foundation
import SwiftiumSession

public struct VariantParameterRequest: Identifiable {
    public let id = UUID()
    public let project: URL
    public let variant: String
    public let component: VariantMatrix.Component
    public init(project: URL, variant: String, component: VariantMatrix.Component) { self.project = project; self.variant = variant; self.component = component }
}
