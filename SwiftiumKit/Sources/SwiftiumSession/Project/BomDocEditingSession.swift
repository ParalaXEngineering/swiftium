import AltiumFormats
import Foundation
import SwiftiumFileIO
import SwiftiumModel

/// One RA7 BomDoc edit: the byte-preserving splice of `BomDocText.replacing`, verified by its own reopen.
public struct BomDocCommand: Command {
    public let edit: BomDocEdit
    public init(_ edit: BomDocEdit) { self.edit = edit }
    public func apply(to document: BomDocText) throws(CommandError) -> BomDocText {
        do { return try document.replacing(edit) }
        catch { throw .refused(reason: error.description) }
    }
}

public struct BomDocArchive: EditingArchive {
    public typealias Document = BomDocText
    public typealias Edit = BomDocCommand
    public func check(_ next: BomDocText, from current: BomDocText) async throws {}
    /// Every edit verified its bytes when it was applied; the file is saved as they are.
    public func savedData(_ document: BomDocText) async throws -> Data { document.originalData }
    public func recoveryArchive(_ data: Data, assets: [String: Data], url: URL) async throws -> (BomDocArchive, BomDocText) { (self, BomDocText(originalData: data)) }
}

public typealias BomDocEditingSession = EditingSession<BomDocArchive>

/// One solution (part choice) of a stored BOM line, as the BOM tab lists it.
public struct BomSolution: Sendable, Equatable, Identifiable {
    /// Position in the line's part choices: the `choice` of `BomDocEdit.setDefaultSolution` / `.removeManualSolution`.
    public var index: Int
    public var manufacturer, partNumber, supplier, supplierPartNumber, unitPrice, currency: String
    /// Hand-typed (`PARTCHOICETYPE=MANUAL`): Swiftium can remove it. Others come from the component's supplier links.
    public var manual: Bool
    /// The pinned default solution of the line.
    public var isDefault: Bool
    public var id: Int { index }
}

extension BomTable {
    /// A BomDoc header value ("" when absent), so the editor targets and the app edit a table without importing the format types.
    public func headerValue(_ key: String) -> String { bom.header.first { $0.key == key }?.value ?? "" }

    /// The solutions of catalog item `item` (`Line.id`), in file order; empty for a derived line.
    public func solutions(item: Int) -> [BomSolution] {
        guard bom.items.indices.contains(item) else { return [] }
        let line = bom.items[item]
        return line.partChoices.enumerated().map { n, choice in
            func value(_ key: String) -> String { choice.first { $0.key == key }?.value ?? "" }
            return BomSolution(index: n, manufacturer: value("MANUFACTURER"), partNumber: value("MANUFACTURERPARTNO"), supplier: value("SUPPLIER"),
                               supplierPartNumber: value("SUPPLIERPARTNO"), unitPrice: value("BESTUNITPRICE"), currency: value("CURRENCY"),
                               manual: line.isManual(n), isDefault: line.defaultChoice == n)
        }
    }

    /// The CUSTOMPARAMETERS of catalog item `item` (read-only: no native sample holds one).
    public func customParameters(item: Int) -> [PcbLayerStack.Property] {
        bom.items.indices.contains(item) ? bom.items[item].customParameters : []
    }
}

extension EditingSession where Archive == BomDocArchive {
    /// Opened directly by the CLI (one edit and a save); the BOM tab uses `DocumentStore.bomDocEditor` (pooled, with recovery).
    public static func open(at url: URL) async throws -> BomDocEditingSession {
        let backing = URL(filePath: DocumentStore.locator(url.path)), backups = SafeWrite.backupDirectory
        let data = try await Task.detached { try InterruptedSave.read(url, backups: backups) }.value
        let session = DocumentSession(BomDocText(originalData: data), historyLimit: 100, historyCost: { $0.originalData.count + $1.originalData.count },
            changes: { _, _ in .init(categories: ["bom"]) }, equal: { $0.originalData == $1.originalData })
        return .init(archive: BomDocArchive(), session: session, url: url, backingURL: backing, diskBytes: data)
    }
}
