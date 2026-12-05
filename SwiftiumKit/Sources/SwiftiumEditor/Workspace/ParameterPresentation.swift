import Foundation
import SwiftiumModel
import SwiftiumSession

/// Normal parameter presentation only; saved names, individual values and edit rows stay in their document/draft. Every read-only parameter
/// list (Part Properties, the selection bar, PCB properties, Place Part) shows its fields through it: links and supplier pairs folded, then
/// `ValueDisplay` (a `(min)`/`(max)` pair as one `min ~ max` row, the header's unit on the value, `_` around a name dropped).
public struct ParameterPresentation {
    public let fields: [ObjectInfo.Field]
    public let links: [ObjectInfo.Link]
    public struct ComponentLink {
        public let description: Int
        public let url: Int
        public let link: ObjectInfo.Link
    }
    private enum Role: Hashable {
        case description(String), url(String), supplier(String), partNumber(String)
    }
    public init(_ source: [ObjectInfo.Field], links existing: [ObjectInfo.Link]? = nil) {
        let existing = (existing ?? source.compactMap { ObjectInfo.link(name: $0.name, value: $0.value) }).filter {
            $0.target.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() != "NULL" && !Self.isPlumbing(.init($0.name, $0.target))
        }
        let roles = Self.indexedRoles(source)
        var componentLinks: [Int: ComponentLink] = [:]
        for pair in Self.componentLinks(source, roles: roles) { componentLinks[pair.description] = pair; componentLinks[pair.url] = pair }
        func one(_ role: Role) -> Int? { roles[role]?.count == 1 ? roles[role]?.first : nil }
        func usable(_ index: Int) -> Bool {
            Self.usable(source[index])
        }
        var consumed: Set<Int> = [], fields: [ObjectInfo.Field] = [], pairedLinks: [ObjectInfo.Link] = []
        for (index, field) in source.enumerated() where !consumed.contains(index) && !Self.isPlumbing(field) {
            switch Self.role(field.name) {
            case .description(_)?, .url(_)?:
                if let pair = componentLinks[index] {
                    pairedLinks.append(pair.link); consumed.formUnion([pair.description, pair.url]); continue
                }
            case .supplier(let number)?, .partNumber(let number)?:
                if let supplier = one(.supplier(number)), let part = one(.partNumber(number)), usable(supplier), usable(part),
                   source[supplier].group == source[part].group {
                    var combined = source[supplier]
                    combined.name = number.isEmpty ? "Supplier" : "Supplier " + number
                    combined.value += " · " + source[part].value
                    combined.hidden = source[supplier].hidden && source[part].hidden
                    fields.append(combined); consumed.formUnion([supplier, part]); continue
                }
            case nil: break
            }
            fields.append(field)
        }
        let pairedTargets = Set(pairedLinks.map(\.target))
        // An unpaired `ComponentLink n URL` (no usable description) is labelled by its target, never by the raw key.
        self.links = pairedLinks + existing.filter { !pairedTargets.contains($0.target) }.map { link in
            guard Self.role(link.name) != nil else { return link }
            var labelled = link; labelled.name = Self.linkLabel(link); return labelled
        }
        let linkTargets = Set(self.links.map(\.target))
        self.fields = Self.valueDisplay(fields.filter { field in
            ObjectInfo.link(name: field.name, value: field.value).map { !linkTargets.contains($0.target) } ?? true
        })
    }
    /// `ValueDisplay` over the shown fields: a pair at the earlier one's place (an unusable side empty), each name cleaned, each value with its unit.
    private static func valueDisplay(_ fields: [ObjectInfo.Field]) -> [ObjectInfo.Field] {
        let names = fields.map(\.name), pairs = ValueDisplay.pairs(names)
        let partner = pairs.reduce(into: [Int: Int]()) { $0[$1.key] = $1.value; $0[$1.value] = $1.key }
        return fields.indices.compactMap { index in
            var field = fields[index]
            guard let other = partner[index] else {
                field.name = ValueDisplay.label(field.name); field.value = ValueDisplay.text([field.value], headers: [names[index]]); return field
            }
            guard index < other else { return nil }
            let (low, high) = pairs[index] != nil ? (index, other) : (other, index)
            field.name = ValueDisplay.label(names[low], folded: true)
            field.value = ValueDisplay.text([low, high].map { usable(fields[$0]) ? fields[$0].value : "" }, headers: [names[low], names[high]])
            field.hidden = fields[low].hidden && fields[high].hidden
            return field
        }
    }
    /// A link's short text for a value column: a web link's host (`ti.com`), a file's name; the caller shows the full target as help.
    public static func linkLabel(_ link: ObjectInfo.Link) -> String {
        guard let url = link.url else { return link.target }
        if url.isFileURL { return url.lastPathComponent.isEmpty ? link.target : url.lastPathComponent }
        guard let host = url.host(), !host.isEmpty else { return link.target }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
    public static func componentLinks(_ source: [ObjectInfo.Field]) -> [ComponentLink] { componentLinks(source, roles: indexedRoles(source)) }
    /// `Supplier N` / `Supplier Part Number N` pairs (one each): the part number's index to its supplier's index.
    public static func supplierParts(_ source: [ObjectInfo.Field]) -> [Int: Int] {
        let roles = indexedRoles(source)
        return roles.reduce(into: [:]) { pairs, entry in
            guard case let .partNumber(n) = entry.key, entry.value.count == 1, let suppliers = roles[.supplier(n)], suppliers.count == 1 else { return }
            pairs[entry.value[0]] = suppliers[0]
        }
    }
    /// `ComponentLink N Description` / `URL` pairs (one each): the URL's index to its description's index. Names only.
    public static func componentLinkPairs(_ source: [ObjectInfo.Field]) -> [Int: Int] {
        let roles = indexedRoles(source)
        return roles.reduce(into: [:]) { pairs, entry in
            guard case let .url(n) = entry.key, entry.value.count == 1, let descriptions = roles[.description(n)], descriptions.count == 1 else { return }
            pairs[entry.value[0]] = descriptions[0]
        }
    }
    /// The n of a `ComponentLink n Description` / `ComponentLink n URL` name (this file's one role parser: spacing and case free, leading zeros
    /// dropped, "" for none) and whether it is the URL; nil for any other name.
    public static func componentLink(_ name: String) -> (n: String, isURL: Bool)? {
        switch role(name) {
        case let .description(n)?: (n, false)
        case let .url(n)?: (n, true)
        default: nil
        }
    }
    private static func indexedRoles(_ source: [ObjectInfo.Field]) -> [Role: [Int]] {
        var roles: [Role: [Int]] = [:]
        for (index, field) in source.enumerated() { if let role = role(field.name) { roles[role, default: []].append(index) } }
        return roles
    }
    private static func usable(_ field: ObjectInfo.Field) -> Bool { field.isUsable }
    private static func componentLinks(_ source: [ObjectInfo.Field], roles: [Role: [Int]]) -> [ComponentLink] {
        source.indices.compactMap { index in
            guard case let .url(number)? = role(source[index].name), roles[.url(number)]?.count == 1,
                  let descriptions = roles[.description(number)], descriptions.count == 1, let description = descriptions.first,
                  usable(source[index]), usable(source[description]),
                  var link = ObjectInfo.link(name: source[index].name, value: source[index].value), link.url != nil else { return nil }
            link.name = source[description].value
            return .init(description: description, url: index, link: link)
        }
    }
    public static func applying(to source: ObjectInfo) -> ObjectInfo {
        var info = source
        let shown = Self(source.parameters, links: source.links)
        info.parameters = shown.fields; info.links = shown.links
        info.properties.removeAll(where: isPlumbing)
        return info
    }
    private static func key(_ name: String) -> String { name.lowercased().filter { $0.isLetter || $0.isNumber } }
    private static func number(_ suffix: Substring, allowEmpty: Bool = false) -> String? {
        guard !suffix.isEmpty || allowEmpty, suffix.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
        guard !suffix.isEmpty else { return "" }
        let trimmed = suffix.drop(while: { $0 == "0" })
        return trimmed.isEmpty ? "0" : String(trimmed)
    }
    private static func role(_ name: String) -> Role? {
        let key = key(name)
        if key.hasPrefix("componentlink") {
            let suffix = key.dropFirst("componentlink".count)
            if suffix.hasSuffix("description"), let n = number(suffix.dropLast("description".count)) { return .description(n) }
            if suffix.hasSuffix("url"), let n = number(suffix.dropLast(3)) { return .url(n) }
        }
        if key.hasPrefix("supplier") {
            let suffix = key.dropFirst("supplier".count)
            if let n = number(suffix, allowEmpty: true) { return .supplier(n) }
            if suffix.hasSuffix("partnumber"), let n = number(suffix.dropLast("partnumber".count), allowEmpty: true) { return .partNumber(n) }
            if suffix.hasPrefix("partnumber"), let n = number(suffix.dropFirst("partnumber".count), allowEmpty: true) { return .partNumber(n) }
        }
        return nil
    }
    private static func isPlumbing(_ field: ObjectInfo.Field) -> Bool {
        let name = key(field.name)
        let paths = ["librarypath", "symbollibrarypath", "symbolpath", "footprintpath", "footprintlibrarypath", "pcblibpath", "schlibpath", "partlibrarypath"]
        return paths.contains { name.hasPrefix($0) && number(name.dropFirst($0.count), allowEmpty: true) != nil }
            || name == "sourcelibrary" && (field.value.contains("/") || field.value.contains("\\"))
    }
}
