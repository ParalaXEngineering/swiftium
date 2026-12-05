import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace
import SwiftiumSession

/// Update from Library's review sheet (`LibraryUpdateReview`): the plan's library components; for the selected one its symbol (and
/// footprint) before and after, its choosable changes with a checkbox and the info rows; Apply applies the checked changes of every
/// component, Cancel changes nothing. A compact width stacks the list above the review.
struct LibraryUpdateReviewView: View {
    let review: LibraryUpdateReview
    let model: BoardViewModel
    @Environment(\.modalWidth) private var width
    static let layout = ModalLayout(minSize: CGSize(width: 360, height: 420), stackedBelow: 760)

    var body: some View {
        ModalShell(icon: "arrow.triangle.2.circlepath", subtitle: subtitle) {
            Text("Update from Library")
        } trailing: {} content: {
            switch review.state {
            case .scanning:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking libraries…") }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(16)
            case .upToDate:
                let hasSkipped = !(review.plan?.skipped.isEmpty ?? true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(hasSkipped ? "Everything else is up to date" : "Everything is up to date")
                        skippedLines
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
            case let .failed(message):
                Text(message).foregroundStyle(.red).textSelection(.enabled).frame(maxWidth: .infinity, maxHeight: .infinity).padding(16)
            case .review:
                let stacked = (width ?? .infinity) < Self.layout.stackedBelow
                let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                layout {
                    ScrollView { components }.frame(width: stacked ? nil : 220).frame(maxHeight: stacked ? 150 : .infinity)
                    Divider()
                    ScrollView { if let component = review.component { detail(component) } }.frame(maxWidth: .infinity)
                }.padding(16)
            }
        } footer: {
            if review.state == .review {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(review.checked) of \(review.total) changes selected").font(.caption)
                    Text("Undo restores each sheet (one undo step per sheet)").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Cancel", role: .cancel) { model.libraryUpdate = nil }
                    .buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).accessibilityIdentifier("library-update-cancel")
                Button(review.applyTitle) { Task { await review.apply(); if model.libraryUpdate === review { model.libraryUpdate = nil } } }
                    .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).accessibilityIdentifier("library-update-apply")
            } else {
                Spacer(minLength: 8)
                Button(review.state == .scanning ? "Cancel" : "Close", role: .cancel) { model.libraryUpdate = nil }
                    .buttonStyle(ModalButtonStyle(prominent: review.state != .scanning)).keyboardShortcut(.cancelAction).accessibilityIdentifier("library-update-cancel")
            }
        }
        .modalSizing(Self.layout).disabled(review.busy)
        .interactiveDismissDisabled(review.busy)
        .onDisappear { Task { await review.close() } }
    }

    private var subtitle: String {
        guard let component = review.component else { return "" }
        let sheets = Set(component.instances.map(\.sheet)).count
        return ([component.name, component.library] + (sheets > 1 ? ["\(component.instances.count) parts on \(sheets) sheets"] : [])).joined(separator: " · ")
    }

    private var components: some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(Array((review.plan?.components ?? []).enumerated()), id: \.element.id) { index, component in
                Button { review.select(component.id) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(component.name).lineLimit(1).truncationMode(.middle)
                        Text(component.library).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Text("\(component.instances.count) part\(component.instances.count == 1 ? "" : "s")").font(.caption)
                        if component.changes.isEmpty && component.drawing.isEmpty { Text("no listed change").font(.caption2).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(6).contentShape(Rectangle())
                    .background(review.selected == component.id ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain).accessibilityIdentifier("library-update-component-\(index)")
            }
            skippedLines
        }
    }

    @ViewBuilder private var skippedLines: some View {
        if let skipped = review.plan?.skipped, !skipped.isEmpty {
            Text("SKIPPED").font(.caption).fontWeight(.semibold).foregroundStyle(.secondary).padding(.top, 8)
            ForEach(Array(skipped.enumerated()), id: \.offset) { Text($0.element).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
    }

    private func detail(_ component: LibraryUpdatePlan.Component) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            BeforeAfterView(title: "Symbol",
                            before: .init(label: "Before: as placed", scene: review.before, revision: review.revision, controls: review.beforeControls,
                                          progress: review.before == nil ? "Building preview…" : nil),
                            after: .init(label: "After: from the library", scene: review.after, revision: review.revision, controls: review.afterControls,
                                         progress: review.after == nil ? "Building preview…" : nil))
            if component.footprintBefore != nil || component.footprintAfter != nil {
                BeforeAfterView(title: "Footprint", before: side("Before", review.footprintBefore, component.footprintBefore),
                                after: side("After", review.footprintAfter, component.footprintAfter))
            }
            changes(component)
        }
    }

    private func side(_ label: String, _ viewer: CatalogPreviewViewer, _ footprint: LibraryUpdatePlan.Footprint?) -> BeforeAfterView.Side {
        .init(label: label, scene: viewer.scene, revision: viewer.revision, controls: viewer.controls,
              error: viewer.error ?? (footprint?.resolved == nil ? footprint?.issue : nil), progress: viewer.isLoading ? "Loading preview…" : nil,
              placeholder: footprint == nil ? "No footprint" : "No preview", caption: footprint?.name)
    }

    @ViewBuilder private func changes(_ component: LibraryUpdatePlan.Component) -> some View {
        HStack {
            Text("CHANGES").font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
            Spacer()
            Button("Select all") { review.checkAll(true) }
            Button("Select none") { review.checkAll(false) }
        }.buttonStyle(.borderless).controlSize(.small).disabled(component.changes.isEmpty)
        ForEach([("Identity", LibraryUpdateChange.Kind.identity), ("Parameters", .parameter)], id: \.0) { title, kind in
            let rows = component.changes.filter { $0.kind == kind }
            if !rows.isEmpty {
                Text(title).font(.caption).fontWeight(.semibold)
                ForEach(rows) { change in
                    Toggle(isOn: Binding(get: { review.isChecked(change.id, of: component.id) }, set: { _ in review.toggle(change.id, of: component.id) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(change.title).font(.callout)
                            value(change)
                            if change.id == "models" { ForEach(change.lines, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) } }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.accessibilityIdentifier("library-update-change-\(change.id)")
                }
            }
        }
        if !component.kept.isEmpty || !component.drawing.isEmpty {
            Text("Info").font(.caption).fontWeight(.semibold)
            ForEach(component.kept, id: \.self) { info($0, "kept: only the sheet has it") }
            ForEach(component.drawing, id: \.self) { info($0, "always from the library") }
        }
    }

    private func value(_ change: LibraryUpdateChange) -> some View {
        HStack(spacing: 4) {
            Text(change.old.map { $0.isEmpty ? "none" : $0 }.joined(separator: ", ")).strikethrough().foregroundStyle(.secondary); Text("->")
            Text(change.new.isEmpty ? "none" : change.new)
        }.font(.caption).lineLimit(2).textSelection(.enabled)
    }

    private func info(_ text: String, _ note: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(.caption)
            Text(note).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
