import Foundation

/// Read-only DbLib metadata with exact in-process comparisons and a restricted JSON projection.
public struct DbLibDefinition: Codable, Equatable, Sendable {
    public struct Section: Codable, Equatable, Sendable {
        public let name: String
        public let options: [[String]]
        public init(name: String, options: [[String]]) { self.name = name; self.options = options }
        public func value(_ key: String) -> String? { options.last { $0.count == 2 && $0[0] == key.lowercased() }?[1] }
        private enum CodingKeys: String, CodingKey { case name, options }
        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(name, forKey: .name)
            try values.encode(DbLibDefinition.exported(options), forKey: .options)
        }
    }
    public let tables, mappings: [Section]
    public let defaults: [[String]]
    public init(tables: [Section], mappings: [Section], defaults: [[String]]) {
        self.tables = tables; self.mappings = mappings; self.defaults = defaults
    }
    // JSON is a safe inspection projection; exact comparison-only values remain in process.
    private static func exported(_ options: [[String]]) -> [[String]] {
        options.filter { pair in
            guard let key = pair.first?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
            return !["userwheretext", "userwheretext_sha256", "librarysearchpath"].contains(key)
        }
    }
    private enum CodingKeys: String, CodingKey { case tables, mappings, defaults }
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(tables, forKey: .tables); try values.encode(mappings, forKey: .mappings)
        try values.encode(Self.exported(defaults), forKey: .defaults)
    }
}

public enum RegisteredLibraryKind: String, Codable, Sendable {
    case dblib, schlib, pcblib, intlib, sqlite
    public init?(url: URL) { self.init(rawValue: url.pathExtension.lowercased()) }
}
public enum LibraryLocationRole: String, Codable, CodingKeyRepresentable, CaseIterable, Sendable {
    case source, catalog, libraryRoot, catalogFolder
}
public enum LibraryEncryption: String, Codable, Sendable { case required, allowUnencrypted }

/// Certificate approval names the configured destination, not a discovered SQL Browser port.
public struct LibraryCertificateEndpoint: Codable, Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let instance: String?
    public let database: String
    public init(host: String, port: UInt16, instance: String?, database: String) {
        self.host = host.lowercased(); self.port = port; self.instance = instance?.lowercased(); self.database = database
    }
}

public struct RegisteredLibrary: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let kind: RegisteredLibraryKind
    public let enabled: Bool
    public let locations: [LibraryLocationRole: String]
    public let encryption: LibraryEncryption
    public let pinnedCertificateSHA256: String?
    public let pinnedCertificateEndpoint: LibraryCertificateEndpoint?
    public var name: String { URL(filePath: locations[.source] ?? "").lastPathComponent }
    public init(id: UUID, kind: RegisteredLibraryKind, enabled: Bool, locations: [LibraryLocationRole: String], encryption: LibraryEncryption = .required, pinnedCertificateSHA256: String? = nil, pinnedCertificateEndpoint: LibraryCertificateEndpoint? = nil) {
        self.id = id; self.kind = kind; self.enabled = enabled; self.locations = locations
        self.encryption = encryption; self.pinnedCertificateSHA256 = pinnedCertificateEndpoint == nil ? nil : pinnedCertificateSHA256
        self.pinnedCertificateEndpoint = pinnedCertificateEndpoint
    }
}
extension RegisteredLibrary {
    private enum CodingKeys: String, CodingKey { case id, kind, enabled, locations, encryption, pinnedCertificateSHA256, pinnedCertificateEndpoint }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(UUID.self, forKey: .id), kind: try values.decode(RegisteredLibraryKind.self, forKey: .kind),
            enabled: try values.decode(Bool.self, forKey: .enabled), locations: try values.decode([LibraryLocationRole: String].self, forKey: .locations),
            encryption: try values.decodeIfPresent(LibraryEncryption.self, forKey: .encryption) ?? .required,
            pinnedCertificateSHA256: try values.decodeIfPresent(String.self, forKey: .pinnedCertificateSHA256),
            pinnedCertificateEndpoint: try values.decodeIfPresent(LibraryCertificateEndpoint.self, forKey: .pinnedCertificateEndpoint))
    }
}
public struct LibraryLocationStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case ready, stale, missing, unavailable }
    public let role: LibraryLocationRole
    public let path: String
    public let state: State
    public init(role: LibraryLocationRole, path: String, state: State) { self.role = role; self.path = path; self.state = state }
}
public struct RegisteredLibraryStatus: Codable, Sendable {
    public let library: RegisteredLibrary
    public let locations: [LibraryLocationStatus]
    public init(library: RegisteredLibrary, locations: [LibraryLocationStatus]) { self.library = library; self.locations = locations }
}
public struct ResolvedLibraryLocations: Codable, Sendable {
    public let library: RegisteredLibrary
    public let urls: [LibraryLocationRole: URL]
    public let unavailable: [LibraryLocationRole]
    public init(library: RegisteredLibrary, urls: [LibraryLocationRole: URL], unavailable: [LibraryLocationRole]) {
        self.library = library; self.urls = urls; self.unavailable = unavailable
    }
    private enum CodingKeys: String, CodingKey { case library, urls, unavailable }
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(library, forKey: .library)
        try values.encode(urls.mapValues(\.path), forKey: .urls)
        try values.encode(unavailable, forKey: .unavailable)
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        library = try values.decode(RegisteredLibrary.self, forKey: .library)
        urls = try values.decode([LibraryLocationRole: String].self, forKey: .urls).mapValues { URL(filePath: $0) }
        unavailable = try values.decode([LibraryLocationRole].self, forKey: .unavailable)
    }
}

public enum LibrarySettingsError: Error, CustomStringConvertible, Sendable {
    case invalid(String)
    public var description: String { switch self { case let .invalid(message): "Library settings: \(message)" } }
}
