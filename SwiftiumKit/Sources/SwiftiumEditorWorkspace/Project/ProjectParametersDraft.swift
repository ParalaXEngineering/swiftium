import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession

@MainActor @Observable
public final class ProjectParametersDraft: Identifiable {
    public nonisolated var id: URL { project }
    public let project: URL
    public weak var model: BoardViewModel?
    public var rows: [ProjectParameter] = []
    public var saved: [ProjectParameter] = []
    public var options = ProjectERCOptions()
    public var savedOptions = ProjectERCOptions()
    public var base = VersionToken(0)
    public var editor: ProjectParameterEditingSession?
    public var undoCount = 0
    public var redoCount = 0
    public var busy = false
    public var needsSave = false
    public init(project: URL, model: BoardViewModel) { self.project = project; self.model = model }
    /// The summary and the modal share this draft, so a reload keeps edits not yet applied.
    public var dirty: Bool { rows != saved || options != savedOptions }
    public func load() async {
        guard let editor = await model?.projectParameterEditor(for: project) else { return }
        let edits = dirty ? (rows, options) : nil
        self.editor = editor
        await refresh()
        if let edits { (rows, options) = edits }
    }
    private func refresh() async {
        guard let editor else { return }
        let state = await editor.parameterState()
        rows = state.rows; saved = rows; base = state.version
        options = state.options; savedOptions = options
        undoCount = state.undoCount; redoCount = state.redoCount; needsSave = state.dirty
    }
    @discardableResult public func save(history: Bool? = nil) async -> Bool {
        guard !busy, let editor, let model else { return false }
        busy = true; defer { busy = false }
        let previous = await editor.parameterState()
        let success = await model.saveProjectParameters(project, editor: editor, rows: rows, base: base, history: history, options: options)
        if success { await refresh() }
        else {
            let state = await editor.parameterState()
            base = state.version; needsSave = state.dirty
            if state.version != previous.version { rows = state.rows; saved = rows; options = state.options; savedOptions = options }
            undoCount = state.undoCount; redoCount = state.redoCount
        }
        return success
    }
    public func cancel() async {
        rows = saved; options = savedOptions
    }
}
