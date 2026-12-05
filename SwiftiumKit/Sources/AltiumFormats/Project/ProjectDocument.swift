import Foundation
import SwiftiumModel

public struct ProjectVariant: Sendable {
    /// A Kind=2 variation's part: what replaces the placed one (`AlternatePart` is its comment, `AltLibLink_*` its library
    /// link and footprint). Blank fields (Altium writes one space) are empty.
    public struct AlternatePart: Sendable, Equatable {
        public var comment = "", libraryReference = "", designItemID = "", sourceLibrary = "", databaseTable = ""
        public var itemGUID = "", revisionGUID = "", footprint = ""
        /// `AltLibLink_IsSameFootprint`: the base part's footprint stays (the PCB has no other).
        public var sameFootprint = true
        public init(comment: String = "", libraryReference: String = "", designItemID: String = "", sourceLibrary: String = "", databaseTable: String = "",
                    itemGUID: String = "", revisionGUID: String = "", footprint: String = "", sameFootprint: Bool = true) {
            self.comment = comment; self.libraryReference = libraryReference; self.designItemID = designItemID; self.sourceLibrary = sourceLibrary
            self.databaseTable = databaseTable; self.itemGUID = itemGUID; self.revisionGUID = revisionGUID; self.footprint = footprint; self.sameFootprint = sameFootprint
        }
    }
    public let name: String
    public let notFittedUniqueIDs: Set<String>
    public let issues: [String]
    /// Raw VariationCount and ParamVariationCount.
    public var variationCount = 0, parameterVariationCount = 0
    /// Every Not Fitted unique-ID path, upper-cased with its leading backslash (`\PART`, `\CHANNEL\PART`), hierarchical ones included.
    public var notFittedPaths: Set<String> = []
    /// Kind=2 (alternate part) unique-ID paths, in the same form.
    public var alternatePaths: Set<String> { Set(alternates.keys) }
    /// Kind=2 variations: each path to the part fitted instead.
    public var alternates: [String: AlternatePart] = [:]
    /// `ParamVariationN=ParameterName=X|VariantValue=Y` with `ParamDesignatorN`: upper-cased designator to parameter name
    /// to its value in this variant.
    public var parameterVariations: [String: [String: String]] = [:]
    /// Variant-level parameter definitions (Project Options > Variants), upper-cased name to value: the
    /// `[Parameter<A>_<B>]` sections (`Name=`/`Value=`) right after the variant section. For the selected variant they
    /// override project parameters of the same name.
    public var parameters: [String: String] = [:]
}
/// Preserving INI project document, membership edits and filesystem-name resolution. Does not open referenced documents or execute scripts.
public struct ProjectDocument: Sendable {
    public let originalData: Data
    public let sections: [ProjectSection]
    public let problems: [String]
    public init(contentsOf url:URL) throws { try self.init(data:Data(contentsOf:url)) }
    public init(data:Data) throws {
        originalData = data
        let (result, issues) = try Self.sections(of:data)
        guard result.contains(where:{$0.name.caseInsensitiveCompare("Design") == .orderedSame}) else { throw LibraryError.malformed("Missing Design project section") }
        sections = result; problems = issues
    }
    /// Altium INI text (PrjPcb, OutJob): `[Section]` headers and `Key=Value` lines in file order; unparsed lines are reported, not dropped silently.
    public static func sections(of data:Data, utf8First: Bool = false) throws -> (sections:[ProjectSection], problems:[String]) {
        let hasBOM = data.starts(with: [0xEF, 0xBB, 0xBF])
        let bytes = hasBOM ? Data(data.dropFirst(3)) : data
        let decoded = hasBOM ? String(data: bytes, encoding: .utf8)
            : (utf8First ? String(data: bytes, encoding: .utf8) : nil) ?? String(data: bytes, encoding: .windowsCP1252)
        guard let text = decoded, !text.contains("\0") else { throw LibraryError.malformed("Invalid project text encoding") }
        var result:[ProjectSection] = [], issues:[String] = []
        for (index,line) in text.components(separatedBy:.newlines).enumerated() {
            let trimmed = line.trimmingCharacters(in:.whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix(";") || trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
                result.append(.init(name:String(trimmed.dropFirst().dropLast()),entries:[])); continue
            }
            guard let equals = line.firstIndex(of:"="), !result.isEmpty else { issues.append("Unparsed line \(index+1) retained"); continue }
            let key = line[..<equals].trimmingCharacters(in:.whitespaces)
            guard !key.isEmpty else { issues.append("Empty key on line \(index+1)"); continue }
            result[result.count-1].entries.append(.init(key:key,value:String(line[line.index(after:equals)...])))
        }
        return (result, issues)
    }
    public func preservingData() -> Data { originalData }
    public var parameters: [String:String] {
        var result: [String:String] = [:]
        for section in sections {
            let prefix = "parameter", name = section.name.lowercased()
            guard name.hasPrefix(prefix), let index = Int(name.dropFirst(prefix.count)), index > 0,
                  let key = section.value("Name"), !key.isEmpty,
                  let value = section.value("Value") else { continue }
            result[key.uppercased()] = value
        }
        return result
    }
    /// A variant-level parameter section name, `Parameter<A>_<B>`.
    static func isVariantParameter(_ section: String) -> Bool {
        let parts = section.lowercased().split(separator: "_", omittingEmptySubsequences: false)
        return parts.count == 2 && parts[0].hasPrefix("parameter") && Int(parts[0].dropFirst(9)) != nil && Int(parts[1]) != nil
    }
    /// Variant descriptions in file order.
    public var variantNames: [String] { sections.filter { $0.name.lowercased().hasPrefix("projectvariant") }.compactMap { $0.value("Description") } }
    public func variant(named name:String) throws -> ProjectVariant {
        let matches = sections.indices.filter {
            let prefix = "projectvariant", section = sections[$0].name.lowercased()
            return section.hasPrefix(prefix) && Int(section.dropFirst(prefix.count)).map { $0 > 0 } == true
                && sections[$0].value("Description")?.caseInsensitiveCompare(name) == .orderedSame
        }
        guard matches.count == 1 else { throw LibraryError.malformed("Variant missing or ambiguous: \(name)") }
        let section = sections[matches[0]]
        guard let count = Int(section.value("VariationCount") ?? "0"), (0...100000).contains(count) else {
            throw LibraryError.malformed("Invalid variation count")
        }
        var ids = Set<String>(), seen = Set<String>(), issues:[String] = [], paths = Set<String>(), alternates:[String:ProjectVariant.AlternatePart] = [:]
        // Keys indexed once (the last of a repeated key wins, as `value` reads it): one lookup per variation, not a scan.
        let variations = Dictionary(section.entries.map { ($0.key.uppercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        for i in 0..<count {
            guard let raw = variations["VARIATION\(i+1)"] else { throw LibraryError.malformed("Missing variation \(i+1)") }
            var fields:[String:String] = [:]
            for entry in raw.split(separator:"|",omittingEmptySubsequences:true) {
                guard let equals = entry.firstIndex(of:"=") else { throw LibraryError.malformed("Invalid variation field") }
                fields[entry[..<equals].uppercased()] = String(entry[entry.index(after:equals)...])
            }
            guard let kind = Int(fields["KIND"] ?? "0") else { throw LibraryError.malformed("Invalid variation kind") }
            if kind == 0 { continue }
            guard kind == 1 || kind == 2 else { issues.append("Variant \(name): variation kind \(kind) unsupported"); continue }
            let path = (fields["UNIQUEID"] ?? "").split(separator:"\\",omittingEmptySubsequences:true).map(String.init)
            // Unique IDs are 8 letters or digits; a sheet symbol's may carry its Repeat copy index before it (`\2TYYDXUQX\PART`).
            func uid(_ s: Substring) -> Bool { s.utf8.count == 8 && s.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) } }
            func symbol(_ s: String) -> Bool {
                let n = s.count - 8
                return uid(Substring(s)) || (1...4).contains(n) && s.first != "0" && s.prefix(n).allSatisfy { $0.isASCII && $0.isNumber } && uid(s.dropFirst(n))
            }
            guard let leaf = path.last, uid(Substring(leaf)), path.dropLast().allSatisfy(symbol) else {
                throw LibraryError.malformed("Invalid Not Fitted component identity")
            }
            if kind == 2 {
                func field(_ key: String) -> String { (fields[key.uppercased()] ?? "").trimmingCharacters(in: .whitespaces) }
                alternates[path.map { "\\" + $0.uppercased() }.joined()] = .init(
                    comment: field("AlternatePart"), libraryReference: field("AltLibLink_SymbolReference"), designItemID: field("AltLibLink_DesignItemID"),
                    sourceLibrary: field("AltLibLink_SourceLibraryName").isEmpty ? field("AltLibLink_LibraryIdentifier") : field("AltLibLink_SourceLibraryName"),
                    databaseTable: field("AltLibLink_DatabaseTableName"), itemGUID: field("AltLibLink_ItemGUID"), revisionGUID: field("AltLibLink_RevisionGUID"),
                    footprint: field("AltLibLink_Footprint"), sameFootprint: field("AltLibLink_IsSameFootprint").caseInsensitiveCompare("False") != .orderedSame)
                continue
            }
            paths.insert(path.map { "\\" + $0.uppercased() }.joined())
            guard path.count == 1 else {
                let issue = "Variant \(name): hierarchical component identity unsupported"
                if !issues.contains(issue) { issues.append(issue) }
                continue
            }
            let id = path[0].uppercased()
            guard seen.insert(id).inserted else { throw LibraryError.malformed("Duplicate Not Fitted component identity") }
            ids.insert(id)
        }
        // Parameter variations by designator; the count names the last index (missing ones are skipped).
        let parameterCount = Int(section.value("ParamVariationCount")?.trimmingCharacters(in: .whitespaces) ?? "0") ?? 0
        var parameters:[String:[String:String]] = [:]
        for i in 0..<min(max(parameterCount, 0), 1_000_000) {
            guard let raw = variations["PARAMVARIATION\(i+1)"], let designator = variations["PARAMDESIGNATOR\(i+1)"]?.trimmingCharacters(in: .whitespaces),
                  !designator.isEmpty else { continue }
            var fields:[String:String] = [:]
            for entry in raw.split(separator:"|",omittingEmptySubsequences:true) {
                guard let equals = entry.firstIndex(of:"=") else { continue }
                fields[entry[..<equals].uppercased()] = String(entry[entry.index(after:equals)...])
            }
            guard let parameter = fields["PARAMETERNAME"]?.trimmingCharacters(in: .whitespaces), !parameter.isEmpty else { continue }
            parameters[designator.uppercased(), default: [:]][parameter] = (fields["VARIANTVALUE"] ?? "").trimmingCharacters(in: .whitespaces)
        }
        // Variant-level parameters: `[Parameter<A>_<B>]` sections right after the variant (TI corpus: `[Parameter2_1]`
        // after `[ProjectVariant1]`); A's meaning is unknown, so they are matched by position.
        var variantParameters: [String: String] = [:], decoded = 0
        for sub in sections[(matches[0] + 1)...].prefix(while: { Self.isVariantParameter($0.name) }) {
            guard let key = sub.value("Name"), !key.isEmpty, let value = sub.value("Value") else { continue }
            variantParameters[key.uppercased()] = value; decoded += 1
        }
        let declared = Int(section.value("ParameterCount")?.trimmingCharacters(in: .whitespaces) ?? "0") ?? 0
        if declared != decoded { issues.append("Variant \(name): ParameterCount \(declared), \(decoded) variant parameters decoded") }
        var variant = ProjectVariant(name:section.value("Description") ?? name,notFittedUniqueIDs:ids,issues:issues)
        variant.parameters = variantParameters
        variant.variationCount = count
        variant.notFittedPaths = paths
        variant.alternates = alternates
        variant.parameterVariations = parameters
        variant.parameterVariationCount = parameterCount
        return variant
    }
    public func resolveDocuments(relativeTo directory:URL) -> [ProjectReference] {
        sections.enumerated().compactMap { order,section -> (Int,Int,ProjectSection)? in
            let name = section.name.lowercased()
            guard name.hasPrefix("document"), let index = Int(name.dropFirst(8)), index > 0 else { return nil }
            return (index,order,section)
        }.sorted { ($0.0,$0.1) < ($1.0,$1.1) }.map { _,_,section in
            guard let path = section.value("DocumentPath"), !path.isEmpty else {
                return .init(section:section.name,path:"",kind:"unknown",status:.missing,candidates:[],issue:"DocumentPath absent or empty")
            }
            let normalized = path.replacingOccurrences(of:"\\",with:"/")
            let kind = URL(filePath:normalized).pathExtension.lowercased()
            guard !normalized.hasPrefix("/"), !normalized.contains(":"), !normalized.contains("\0") else {
                return .init(section:section.name,path:path,kind:kind,status:.unsupported,candidates:[],issue:"Absolute, drive or network paths are not resolved")
            }
            var candidates = [directory.standardizedFileURL], issue:String?
            for part in normalized.split(separator:"/",omittingEmptySubsequences:true).map(String.init) {
                if part == "." { continue }
                if part == ".." { candidates = candidates.map{$0.deletingLastPathComponent()}; continue }
                var next:[URL] = []
                for parent in candidates {
                    do {
                        // Listed resolved: listing a symlinked folder fails.
                        let children = try FileManager.default.contentsOfDirectory(at:parent.resolvingSymlinksInPath(),includingPropertiesForKeys:nil)
                        next += children.filter{$0.lastPathComponent.caseInsensitiveCompare(part) == .orderedSame}
                    } catch { issue = "Directory cannot be read: \(parent.path) (\(error))" }
                }
                candidates = next.sorted{$0.path < $1.path}
                if candidates.isEmpty { break }
                if candidates.count > 4096 { candidates = []; issue = "Resolution candidate limit exceeded"; break }
            }
            // Report every case-insensitive match even on a case-sensitive filesystem.
            let paths = Array(Set(candidates.filter { url in
                var isDirectory:ObjCBool = false
                return FileManager.default.fileExists(atPath:url.path,isDirectory:&isDirectory) && !isDirectory.boolValue
            }.map(\.path))).sorted()
            let status:ProjectReference.Status = paths.isEmpty ? .missing : (paths.count == 1 ? .found : .ambiguous)
            let supported = ["schdoc","pcbdoc","schlib","pcblib","intlib","prjpcb","bomdoc","outjob"].contains(kind)
            return .init(section:section.name,path:path,kind:kind,status:status,candidates:paths,issue:issue ?? (supported ? nil : "Document type is retained but unsupported for preview"))
        }
    }
}
