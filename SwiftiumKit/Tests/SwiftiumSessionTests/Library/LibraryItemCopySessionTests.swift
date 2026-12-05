import Foundation
import AltiumFormats
import SwiftiumModel
import Testing
@testable import SwiftiumSession

@Suite struct LibraryItemCopySessionTests {
    @Test(arguments:["SchLib","PcbLib"])
    func repeatedPasteIsIndependentAndUndoRestoresClean(_ ext: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        let url = folder.appendingPathComponent("Copy."+ext)
        try await LibraryFile.create(at:url)
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        let session = try await store.library(at:url,for:owner)
        let original = await session.current
        let copy = try await session.copyItem(original.document.order[0])
        #expect(copy.libraryKind == original.document.kind)
        let first = try await session.copiedItemDraft(copy)
        _ = try await session.apply([.add(first)],base:original.token)
        let second = try await session.copiedItemDraft(copy)
        #expect(first.name != second.name)
        #expect((first.schematic?.document ?? first.board?.document) != (second.schematic?.document ?? second.board?.document))
        _ = try await session.apply([.add(second)],base:await session.current.token)
        #expect(await session.current.document.order.count == 3)
        _ = try await session.undo(); _ = try await session.undo()
        #expect(await session.current.document.hasSameContent(as:original.document))
        _ = try await session.redo(); _ = try await session.redo()
        try await session.save()
        let reopened = try await EditableLibraryArchive(data:Data(contentsOf:url),kind:ext == "SchLib" ? .schematic : .pcb)
        #expect(reopened.original.order.count == 3)
        #expect(reopened.original.order.allSatisfy { reopened.original.items[$0]?.issue == nil })
        await store.releaseLibraryOwner(owner)
    }

    /// Duplicate (POC 2026-11-22, picker PF2): a catalog entry read from its file lands in an existing or a new library of a subfolder with its
    /// new name and description, and the copy is listed, resolved (a new file by name through the dropped index) and previewed afterwards.
    @Test(arguments:["SchLib","PcbLib"],[true,false])
    func catalogEntryDuplicatesIntoLibrary(_ ext: String, _ new: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder.appendingPathComponent("Sub"),withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        let source = folder.appendingPathComponent("Source."+ext), target = folder.appendingPathComponent("Sub/Target."+ext)
        let kind: EditableLibrary.Kind = ext == "SchLib" ? .schematic : .pcb, entryKind: CatalogLibraryReference.Kind = kind == .schematic ? .symbol : .footprint
        try await LibraryFile.create(at:source)
        if !new { try await LibraryFile.create(at:target) }
        let resolver = try CatalogReferenceResolver(root:folder)
        let byName = CatalogLibraryReference(kind:entryKind,path:"Target."+ext,item:"Dup")
        #expect(try await resolver.resolve(byName).isResolved == false)
        let model = try await EditableLibraryArchive(data:Data(contentsOf:source),kind:kind).original, name = model.items[model.order[0]]!.name
        let entry = CatalogLibraryEntry(source:source,sourceFingerprint:"",index:0,name:name,description:"",kind:entryKind,embeddedPath:nil,issue:nil)
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        let copy = try await LibraryFile.copy(of:entry,store:store)
        if new { try await LibraryFile.create(at:target) }
        let session = try await store.library(at:target,for:owner)
        let item = try await session.copiedItemDraft(copy,named:"Dup",description:"Almost right")
        _ = try await session.apply([.add(item)],base:await session.current.token)
        try await session.save()
        await store.releaseLibraryOwner(owner)
        let reopened = try await EditableLibraryArchive(data:Data(contentsOf:target),kind:kind).original
        let dup = reopened.order.compactMap { reopened.items[$0] }.first { $0.name == "Dup" }
        #expect(dup?.description == "Almost right")
        #expect(dup?.issue == nil)
        #expect(reopened.order.count == 2)
        // What the picker's reveal does: drop the index, list the library, resolve and preview the copy.
        await resolver.invalidateCache()
        let listed = try #require(try await resolver.list(target).entries.first { $0.name == "Dup" && $0.kind == entryKind })
        #expect(listed.issue == nil && listed.description == "Almost right")
        #expect(try await resolver.resolve(byName).candidates.first?.name == "Dup")
        #expect(try await resolver.resolve(CatalogLibraryReference(kind:entryKind,path:"Sub/Target."+ext,item:"Dup")).isResolved)
        _ = try await resolver.preview(listed)
    }

    /// Picker Duplicate into a library no tab of this window shows (review 2026-11-22): a name clash returns the final " Copy" name; a shared
    /// session left dirty by another window is refused and its file not saved; bad new library names and targets outside the folder are refused.
    @Test func duplicateRefusesDirtyTargetsAndBadNamesAndReturnsFinalName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        let source = folder.appendingPathComponent("Source.SchLib"), target = folder.appendingPathComponent("Target.SchLib")
        try await LibraryFile.create(at:source); try await LibraryFile.create(at:target)
        let model = try await EditableLibraryArchive(data:Data(contentsOf:source),kind:.schematic).original, name = model.items[model.order[0]]!.name
        let entry = CatalogLibraryEntry(source:source,sourceFingerprint:"",index:0,name:name,description:"",kind:.symbol,embeddedPath:nil,issue:nil)
        let store = DocumentStore()
        let copy = try await LibraryFile.copy(of:entry,store:store)
        // The new library's own first item has the source's name too: the copy is renamed.
        #expect(try await LibraryFile.duplicate(copy,named:name,description:"",into:target,store:store,owner:.make()) == name+" Copy")
        // Another window's unsaved edit on the shared session.
        let other = DocumentStore.Owner.make(), session = try await store.library(at:target,for:other)
        _ = try await session.apply([.add(try await session.copiedItemDraft(copy,named:"Unsaved"))],base:await session.current.token)
        let saved = try Data(contentsOf:target)
        await #expect(throws:CommandError.self) { try await LibraryFile.duplicate(copy,named:"Dup",description:"",into:target,store:store,owner:.make()) }
        #expect(try Data(contentsOf:target) == saved)
        let document = await session.current.document
        #expect(!document.order.contains { document.items[$0]?.name == "Dup" })
        await store.releaseLibraryOwner(other)
        for bad in ["../X","a/b","a\\b",".","..","  "] { #expect(LibraryFile.newLibraryLeaf(bad,ext:"SchLib") == nil) }
        #expect(LibraryFile.newLibraryLeaf(" Mine ",ext:"SchLib") == "Mine.SchLib")
        #expect(throws:CommandError.self) { try LibraryFile.checkInside(folder.appending(path:"../X.SchLib"),folder) }
        try LibraryFile.checkInside(folder.appending(path:"Sub/X.SchLib"),folder)
    }
}
