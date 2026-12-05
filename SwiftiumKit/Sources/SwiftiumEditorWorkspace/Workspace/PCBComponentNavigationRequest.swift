import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor

public struct PCBComponentDestination: Identifiable, Sendable {
    public let tab: DocumentTab
    public let component: ComponentID
    public let version: VersionToken
    public let reference: String
    public let position: String
    public var id: ComponentID { component }
    public init(tab: DocumentTab, component: ComponentID, version: VersionToken, reference: String, position: String) {
        self.tab = tab; self.component = component; self.version = version; self.reference = reference; self.position = position
    }
}
public struct PCBComponentNavigationRequest: Identifiable {
    public let id = UUID()
    public let project: URL
    public let snapshot: CompiledSnapshot.ID
    public let destinations: [PCBComponentDestination]
    public init(project: URL, snapshot: CompiledSnapshot.ID, destinations: [PCBComponentDestination]) {
        self.project = project; self.snapshot = snapshot; self.destinations = destinations
    }
}
