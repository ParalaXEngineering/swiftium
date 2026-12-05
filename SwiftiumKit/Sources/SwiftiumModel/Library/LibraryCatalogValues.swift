public struct LibraryItem: Codable, Sendable {
    public let name, description: String
    public let storage: String?
    public let issue: String?
    public init(name: String, description: String, storage: String?, issue: String?) { self.name = name; self.description = description; self.storage = storage; self.issue = issue }
}
public struct IntegratedModel: Codable, Sendable {
    public let name, type: String
    public let path, sourcePath: String?
    public init(name: String, type: String, path: String?, sourcePath: String?) { self.name = name; self.type = type; self.path = path; self.sourcePath = sourcePath }
}
public struct IntegratedComponent: Codable, Sendable {
    public let name, symbolPath, description, sourcePath: String
    public let partCount: UInt32
    public let models: [IntegratedModel]
    public init(name: String, symbolPath: String, description: String, sourcePath: String, partCount: UInt32, models: [IntegratedModel]) { self.name = name; self.symbolPath = symbolPath; self.description = description; self.sourcePath = sourcePath; self.partCount = partCount; self.models = models }
}
