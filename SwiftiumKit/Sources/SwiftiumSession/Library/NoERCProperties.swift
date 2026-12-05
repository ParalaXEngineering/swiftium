import Foundation
import SwiftiumDerived
import SwiftiumModel

/// No ERC choices shared by Properties and sheet scripts. Values remain native names/codes; captions are presentation only.
enum NoERCProperties {
    static let symbols = ["Thin Cross", "Small Cross", "Checkbox", "Thick Cross", "Triangle"]
    static let swiftiumOnlyGroup = "Swiftium check"
    static let swiftiumOnly = ["Bus range exceeds supported width", "Conflicting sheet references", "Duplicate parameter names", "Net label scope mismatch"]
    static let violations: [LibraryProperty.ChoiceMetadata] = {
        // The 74 names of Altium 26.1.1's Error Reporting list, spelled as shown.
        let groups: [(String, [String])] = [
            ("Buses", ["Bus indices out of range", "Bus range syntax errors", "Illegal bus range values", "Mismatched bus label ordering", "Mismatched bus widths", "Mismatched Bus/Wire object on Wire/Bus", "Mixed generic and numeric bus labeling"]),
            ("Components", ["Component has been deleted", "Component Implementations with invalid pin mappings", "Component revision has inapplicable state", "Component revision is Out of Date", "Components containing duplicate sub-parts", "Components with duplicate pins", "Duplicate Part Designators", "Extra pin found in component display mode", "Generic Component", "Mismatched hidden pin connections", "Mismatched pin visibility", "Missing Component Models", "Missing pin found in component display mode", "Sheet Symbol with duplicate entries", "Sheet Symbols with duplicated indexes", "Un-Designated parts requiring annotation", "Unused sub-part in component"]),
            ("Documents", ["Ambiguous Device Sheet Path Resolution", "Circular Document Dependency", "Missing child sheet for sheet symbol", "Multiple Top-Level Documents", "Port not linked to parent sheet symbol", "Sheet Entry not linked to child sheet", "Sheet Names Clash"]),
            ("Harnesses", ["Conflicting Harness Definition", "Harness Connector Type Syntax Error", "Invalid Connection to a Harness Connector", "Missing Harness Type on Harness", "Multiple Harness Types on Harness", "Unconnected Harness Entry", "Unknown Harness Type"]),
            ("Nets", ["Adding hidden net to sheet", "Adding Items from hidden net to net", "Bus Object on a Harness", "Differential Pair Net Connection Polarity Inversed", "Differential Pair Net Unconnected To Differerential Pair Pin", "Differential Pair Unproperly Connected to Device", "Duplicate Nets", "External and Schematic Net Names are Unsynchronized", "Floating net labels", "Floating power objects", "Global Power-Object scope changes", "Harness Object on a Bus", "Harness Object on a Wire", "Missing Negative Net in Differential Pair", "Missing Positive Net in Differential Pair", "Net Parameters with no name", "Net Parameters with no value", "Nets containing floating input pins", "Nets containing multiple similar objects", "Nets with multiple names", "Nets with no driving source", "Nets with only one pin", "Nets with possible connection problems", "Port with no matching ports", "Same Net used in Multiple Differential Pairs", "Sheets containing duplicate ports", "Unconnected objects in net", "Unconnected wires"]),
            ("Others", ["Duplicated project files", "Fail to add alternate item", "Floating Directive Object", "Incorrect link in project variant", "Object not completely within sheet boundaries", "Off-grid object"]),
            ("Parameters", ["Same parameter containing different types", "Same parameter containing different values"]),
            // Swiftium reports these at Warning but Altium has no row for them; they are never written to Error Reporting.
            (swiftiumOnlyGroup, swiftiumOnly)
        ]
        let checked = ProjectERCOptions.violations.map(\.name) + swiftiumOnly + ["Unconnected Harness Entry", "Floating Directive Object", "Nets containing multiple similar objects", "Unconnected objects in net"]
        var seen = Set<String>()
        return groups.flatMap { group, names in names.compactMap { name in
            guard seen.insert(name.lowercased()).inserted else { return nil }
            let native = checked.first { $0.caseInsensitiveCompare(name) == .orderedSame }
            let spelling = native ?? name
            return LibraryProperty.ChoiceMetadata(value: spelling, caption: spelling, group: group, checkedBySwiftium: native != nil)
        } }
    }()
    static let pairs: [LibraryProperty.ChoiceMetadata] = ProjectERCOptions.connectionPairCodes.map { code, a, b in
        .init(value: code, caption: ProjectERCOptions.connectionNames[a] + " – " + ProjectERCOptions.connectionNames[b], group: "Connections", checkedBySwiftium: true)
    }
    static func tokens(_ stored: String) -> [String] {
        var result: [String] = [], start = stored.startIndex, quoted = false
        for index in stored.indices {
            if stored[index] == "\"" { quoted.toggle() }
            if stored[index] == ",", !quoted { result.append(String(stored[start..<index])); start = stored.index(after: index) }
        }
        if start != stored.endIndex { result.append(String(stored[start...])) }
        return result
    }
    static func name(_ token: String) -> String { token.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\""))) }
    /// Current spelling of a stored name: names saved before the 2026-11-06 rename map to the renamed check.
    static func current(_ token: String) -> String { SchematicNoERC.legacyNames[name(token).lowercased()] ?? name(token) }
    static func selected(_ stored: String, _ options: [LibraryProperty.ChoiceMetadata]) -> String {
        tokens(stored).compactMap { token in options.first { $0.value.caseInsensitiveCompare(current(token)) == .orderedSame }?.value }.joined(separator: ",")
    }
    static func replacing(_ stored: String, with text: String, options: [LibraryProperty.ChoiceMetadata], quoted: Bool) throws -> String {
        let requested = tokens(text).map(name)
        guard requested.allSatisfy({ name in options.contains { $0.value.caseInsensitiveCompare(name) == .orderedSame } }) else {
            throw CommandError.invalidArgument("Choose a listed suppression")
        }
        let wanted = Set(requested.map { $0.lowercased() })
        if wanted == Set(tokens(selected(stored, options)).map { name($0).lowercased() }) { return stored }
        // ponytail: Altium's case sensitivity on read is unverified; preserve stored spelling pending the owner's Altium check.
        var remaining = wanted
        var result = tokens(stored).filter { token in
            let key = current(token).lowercased()
            guard options.contains(where: { $0.value.lowercased() == key }) else { return true }
            remaining.remove(key)
            return wanted.contains(key)
        }
        for option in options where remaining.contains(option.value.lowercased()) {
            result.append(quoted ? "\"\(option.value)\"" : option.value)
        }
        return result.joined(separator: ",")
    }
}
