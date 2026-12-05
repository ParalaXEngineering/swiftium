import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace

/// The empty window uses the same commands as both menu bars and the iPad Commands menu.
struct RecentDocumentsList: View {
    let context: CommandContext
    @AppStorage(RecentDocuments.key, store: EditorSettings.store) private var data = Data()
    var body: some View {
        let _ = RecentDocuments.Changes.shared.count
        if !data.isEmpty && !RecentDocuments.entries.isEmpty {
            VStack(alignment: .leading) {
                Text("Recent").font(.headline)
                ForEach(RecentDocuments.entries) { entry in
                    HStack {
                        let command = EditorCommand.recentCommand(entry)
                        Button(command.title) { command.run(context) }
                            .disabled(!command.isEnabled(context)).lineLimit(1).help(entry.path)
                        Spacer()
                        Button("Remove", systemImage: "xmark.circle") { RecentDocuments.remove(entry) }
                            .labelStyle(.iconOnly).help("Remove \(entry.name) from Recent")
                    }
                }
                Button("Clear Menu") { RecentDocuments.clear() }
            }.padding().frame(maxWidth: 480).accessibilityIdentifier("recent-documents")
        }
    }
}
