import SwiftUI
import SwiftiumEditor
import SwiftiumSession

struct ParameterFields: View {
    let presentation: ParameterPresentation
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
            ForEach(Array(presentation.fields.enumerated()), id: \.offset) { _, field in
                GridRow {
                    Text(field.name).foregroundStyle(Inspector.label)
                    Text(field.value.isEmpty ? "(empty)" : field.value).textSelection(.enabled)
                }
            }
            ForEach(Array(presentation.links.enumerated()), id: \.offset) { _, link in
                GridRow {
                    Text(link.name).foregroundStyle(Inspector.label)
                    ParameterLinkValue(link: link)
                }
            }
        }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The right-hand value of a named link, short (`ParameterPresentation.linkLabel`) with the full target as help; its description belongs in
/// the caller's left-hand label column.
struct ParameterLinkValue: View {
    let link: ObjectInfo.Link
    var body: some View {
        if let url = link.url { Link(ParameterPresentation.linkLabel(link), destination: url).lineLimit(1).truncationMode(.middle).help(link.target) }
        else { Text(link.target).textSelection(.enabled) }
    }
}
