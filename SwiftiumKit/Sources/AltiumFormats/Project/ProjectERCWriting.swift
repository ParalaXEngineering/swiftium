import Foundation
import SwiftiumModel

extension ProjectDocument {
    public var ercOptions: ProjectERCOptions {
        let levels = sections.first { $0.name.caseInsensitiveCompare("Electrical Rules Check") == .orderedSame }
        let matrix = sections.first { $0.name.caseInsensitiveCompare("ERC Connection Matrix") == .orderedSame }
        var values: [String: Int] = [:]
        for entry in levels?.entries ?? [] where Self.isERCLevelKey(entry.key) { if let value = Int(entry.value.trimmingCharacters(in: .whitespaces)) { values[entry.key] = value } }
        return .init(levels: values, matrix: matrix.map { section in (1...17).map { section.value("L\($0)") ?? "" } } ?? ProjectERCOptions.defaultMatrix)
    }

    /// Patches existing values in place. Unrecognized fields and all other project bytes survive.
    public func replacingERCOptions(_ options: ProjectERCOptions) throws -> ProjectDocument {
        let old = ercOptions
        guard options.matrix.count == 17, options.matrix.allSatisfy({ $0.count == 17 && $0.allSatisfy { "NWEF".contains($0) } }),
              options.levels.values.allSatisfy({ (0...3).contains($0) }),
              Set(options.levels.keys.map { $0.uppercased() }).count == options.levels.count,
              Set(old.levels.keys).isSubset(of: Set(options.levels.keys)) else { throw LibraryError.malformed("ERC requires levels 0...3 and a 17 by 17 N/W/E/F matrix; existing levels cannot be removed") }
        let changed = options.levels.filter { old.levels[$0.key] != $0.value }
        for key in changed.keys {
            guard Self.isERCLevelKey(key) else { throw LibraryError.unsupported("No native ERC key mapping for \(key)") }
        }
        var result = self
        if !changed.isEmpty { result = try result.patchERCSection("Electrical Rules Check", values: changed.mapValues(String.init)) }
        if options.matrix != old.matrix {
            result = try result.patchERCSection("ERC Connection Matrix", values: Dictionary(uniqueKeysWithValues: options.matrix.enumerated().compactMap { i, row in
                sections.contains(where: { $0.name.caseInsensitiveCompare("ERC Connection Matrix") == .orderedSame }) && old.matrix.indices.contains(i) && old.matrix[i] == row ? nil : ("L\(i + 1)", row)
            }))
        }
        let written = result.ercOptions
        guard written.matrix == options.matrix, options.levels.allSatisfy({ written.levels[$0.key] == $0.value }) else { throw LibraryError.malformed("ERC options failed verification") }
        return result
    }

    /// The `[Electrical Rules Check]` block Altium 26.1.1 writes when it saves a project that had none: 165 keys in this order, positions
    /// 120 and 121 being `MultiChannelAlternate` and `AlternateItemFail` (the `Type120/121` gap). Source: an Altium
    /// re-save of a project. A section created from nothing copies it: no native
    /// file holds a sparse section, and Altium 26.1.1 refused a one-key `Type59=1` ("Failed to load project: Index was outside the bounds of the array").
    /// Keys the reader has a default for (`ProjectERCOptions.violations`) take that default, so creating the section keeps the levels
    /// Swiftium checked with before the save: Type59 1 (AD 2, Altium lists Error in a section-less project) differs from the AD block (owner decisions 2026-11-18, 2026-11-19); Type33 keeps the AD value 0, and Type100 (Sheet Names Clash) and Type152 (Unconnected Harness Entry) take the reader defaults 2 and 1.
    static let nativeERCLevelBlock: [(key: String, value: String)] = {
        let digits = ["1121220111", "2221111110", "0001202111", "1202121222", "0210000002", "0011121120", "0000232202", "2221211112",
                      "3333322211", "3322222012", "0221222211", "1112223330", "3211111222", "2222222111", "1111112222", "2110000000", "01112"].joined()
        let defaults = Dictionary(uniqueKeysWithValues: ProjectERCOptions.violations.map { ($0.key, String($0.defaultLevel)) })
        return digits.enumerated().map { i, d in
            let key = i == 119 ? "MultiChannelAlternate" : i == 120 ? "AlternateItemFail" : "Type\(i + 1)"
            return (key, defaults[key] ?? String(d))
        }
    }()

    private static func isERCLevelKey(_ key: String) -> Bool {
        let native = key.uppercased()
        return ["MULTICHANNELALTERNATE", "ALTERNATEITEMFAIL"].contains(native) ||
            native.hasPrefix("TYPE") && Int(native.dropFirst(4)).map { (1...165).contains($0) && native == "TYPE\($0)" } == true
    }

    private func patchERCSection(_ name: String, values: [String: String]) throws -> ProjectDocument {
        let replacements = Dictionary(uniqueKeysWithValues: values.map { ($0.key.uppercased(), $0.value) })
        let spans = try documentSpans().filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard spans.count <= 1 else { throw LibraryError.unsupported("Duplicate ERC sections") }
        let newline = originalData.contains(13) ? "\r\n" : "\n"
        let encoding: String.Encoding = originalData.starts(with: [239,187,191]) ? .utf8 : .windowsCP1252
        var bytes = originalData
        if let span = spans.first {
            let section = sections.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }!
            guard Set(section.entries.map { $0.key.uppercased() }).count == section.entries.count else { throw LibraryError.unsupported("Duplicate ERC keys") }
            guard let text = String(data: bytes[span.start..<span.end], encoding: encoding) else { throw LibraryError.malformed("Invalid ERC section encoding") }
            let regex = try NSRegularExpression(pattern: "(?m)^([^=\\r\\n]+)=([^\\r\\n]*)(\\r\\n|\\r|\\n|$)")
            let output = NSMutableString(string: text)
            var seen = Set<String>()
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                let key = (text as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces).uppercased()
                if let value = replacements[key] { output.replaceCharacters(in: match.range(at: 2), with: value); seen.insert(key) }
            }
            var patched = output as String
            for key in values.keys.filter({ !seen.contains($0.uppercased()) }).sorted(by: { $0.compare($1, options: .numeric) == .orderedAscending }) {
                if !patched.hasSuffix("\n") && !patched.hasSuffix("\r") { patched += newline }
                let insertion = patched.range(of: "(?:\\r?\\n){2}$", options: .regularExpression)?.lowerBound ?? patched.endIndex
                let line = "\(key)=\(values[key]!)\(newline)"
                if insertion == patched.endIndex { patched += line }
                else { patched.insert(contentsOf: newline + String(line.dropLast(newline.count)), at: insertion) }
            }
            bytes.replaceSubrange(span.start..<span.end, with: try encoded(patched))
        } else {
            if let last = bytes.last, last != 10 && last != 13 { bytes.append(try encoded(newline)) }
            var pairs = name.caseInsensitiveCompare("Electrical Rules Check") == .orderedSame ? Self.nativeERCLevelBlock.map { ($0.key, replacements[$0.key.uppercased()] ?? $0.value) } : []
            let known = Set(pairs.map { $0.0.uppercased() })
            pairs += values.keys.filter { !known.contains($0.uppercased()) }.sorted { $0.compare($1, options: .numeric) == .orderedAscending }.map { ($0, values[$0]!) }
            bytes.append(try encoded("[\(name)]\(newline)" + pairs.map { "\($0.0)=\($0.1)\(newline)" }.joined() + newline))
        }
        return try ProjectDocument(data: bytes)
    }
}
