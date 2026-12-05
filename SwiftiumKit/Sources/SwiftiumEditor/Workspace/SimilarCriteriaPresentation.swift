import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

public struct SimilarCriteriaPresentation {
    public struct Row: Identifiable {
        public let id: Int
        public let name: String
        public let link: ObjectInfo.Link?
        public let description: Int?
    }
    public let rows: [Row]
    public init(_ rules: [FindSimilar.Rule]) {
        let fields = rules.map { rule in
            ObjectInfo.Field(rule.key.hasPrefix("Parameter: ") ? String(rule.key.dropFirst("Parameter: ".count)) : rule.key, rule.value)
        }
        let pairs = ParameterPresentation.componentLinks(fields)
        let byURL = Dictionary(uniqueKeysWithValues: pairs.map { ($0.url, $0) })
        let descriptions = Set(pairs.map(\.description)), suppliers = ParameterPresentation.supplierParts(fields)
        rows = rules.indices.compactMap { index in
            if descriptions.contains(index), rules[index].mode == .any { return nil }
            let pair = byURL[index]
            // A supplier's part number reads as that supplier's ("Mouser part number"), the pair's one parameter in two fields.
            let supplier = suppliers[index].map { fields[$0].value.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty || $0 == "*" ? nil : $0 + " part number" }
            return .init(id: index, name: pair?.link.name ?? (descriptions.contains(index) ? "Link label" : supplier ?? fields[index].name),
                         link: pair?.link, description: pair?.description)
        }
    }
}
