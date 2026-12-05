// Commands, queries and transactions (Architecture 5.2, 5.3).

/// Names one published version of a document. Every publication gets a fresh token,
/// including one reached by undo or redo (Architecture 8), so a token never comes back.
public struct VersionToken: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UInt64
    public init(_ rawValue: UInt64) { self.rawValue = rawValue }
    public init(from decoder: any Decoder) throws { rawValue = try UInt64(from: decoder) }
    public func encode(to encoder: any Encoder) throws { try rawValue.encode(to: encoder) }
    public var description: String { "v\(rawValue)" }
}

/// Changes a document. Commands are the only way to change a design; they run on an
/// immutable version and return the next one, or refuse with an error.
public protocol Command<Document>: Sendable {
    associatedtype Document
    func apply(to document: Document) throws(CommandError) -> Document
}

/// Reads a document without changing it.
public protocol Query<Document>: Sendable {
    associatedtype Document
    associatedtype Output: Codable & Sendable
    func run(on document: Document) throws(CommandError) -> Output
}

/// Commands applied together as one undo entry, based on the version the caller saw.
public struct Transaction<Document>: Sendable {
    public var label: String
    public var base: VersionToken
    public var commands: [any Command<Document>]

    public init(_ label: String, base: VersionToken, commands: [any Command<Document>]) {
        self.label = label
        self.base = base
        self.commands = commands
    }

    /// Runs every command in order; a refusal anywhere leaves nothing applied.
    public func apply(to document: Document) throws(CommandError) -> Document {
        var document = document
        for command in commands { document = try command.apply(to: document) }
        return document
    }
}

/// Outcome of a transaction, undo or redo: the label of the edit and the version now current.
public struct TransactionResult: Hashable, Codable, Sendable {
    public var label: String
    public var version: VersionToken
    public var changes: ChangeSet
    /// Something the user is told about a committed transaction (a SQL Server undo re-inserted a deleted row with a new identity value, Q16).
    public var notice: String?
    private enum CodingKeys: String, CodingKey { case label, version, changes, notice }
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decode(String.self, forKey: .label)
        version = try container.decode(VersionToken.self, forKey: .version)
        changes = try container.decodeIfPresent(ChangeSet.self, forKey: .changes) ?? .init()
        notice = try container.decodeIfPresent(String.self, forKey: .notice)
    }

    public init(label: String, version: VersionToken, changes: ChangeSet = .init(), notice: String? = nil) {
        self.label = label
        self.version = version
        self.changes = changes
        self.notice = notice
    }
}

public enum CommandError: Error, Hashable, Codable, Sendable {
    /// The transaction was based on a version that is no longer current.
    case staleVersion(base: VersionToken, current: VersionToken)
    /// The edit is not allowed, for example by the capability check (Architecture 5.2).
    case refused(reason: String)
    case invalidArgument(String)
    case nothingToUndo
    case nothingToRedo
    /// Another controller holds the document (dev plan section 4).
    case controlHeld(client: String)
    /// The caller's lease was revoked by the user.
    case controlRevoked
    /// The caller does not hold the lease it presented.
    case notController
}


/// Document-qualified objects affected by one atomic publication. Catalog rows have no bounds.
public struct ChangeSet: Hashable, Codable, Sendable {
    public struct Object: Hashable, Codable, Sendable {
        public let document: DocumentID
        public let kind: String
        public let slot: UInt32
        public let catalogKey: CatalogRecordKey?
        public init(document: DocumentID, kind: String, slot: UInt32, catalogKey: CatalogRecordKey? = nil) {
            self.document = document; self.kind = kind; self.slot = slot; self.catalogKey = catalogKey
        }
    }
    public struct Bounds: Hashable, Codable, Sendable {
        public let minX, minY, maxX, maxY: Int64
        public init(minX: Int64, minY: Int64, maxX: Int64, maxY: Int64) {
            self.minX = minX; self.minY = minY; self.maxX = maxX; self.maxY = maxY
        }
    }
    public var added, removed, changed: [Object]
    public var oldBounds, newBounds: Bounds?
    public var categories: [String]
    public init(added: [Object] = [], removed: [Object] = [], changed: [Object] = [],
                oldBounds: Bounds? = nil, newBounds: Bounds? = nil, categories: [String] = []) {
        self.added = added; self.removed = removed; self.changed = changed
        self.oldBounds = oldBounds; self.newBounds = newBounds; self.categories = categories
    }
}
