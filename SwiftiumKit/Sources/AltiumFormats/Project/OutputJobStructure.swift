import Foundation
import SwiftiumModel

extension OutputJobLines {
    struct Entry {
        let section: String
        let line: Int
        let key, value: String
    }
    var entries: [Entry] {
        var section = "", result: [Entry] = []
        for (index, line) in lines.enumerated() {
            let text = string(line.body).trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("["), text.hasSuffix("]") { section = String(text.dropFirst().dropLast()).lowercased() }
            else if let key = key(line), let equals = text.firstIndex(of: "=") {
                result.append(.init(section: section, line: index, key: key, value: String(text[text.index(after: equals)...]).trimmingCharacters(in: .whitespaces)))
            }
        }
        return result
    }
    var sectionNames: [String] {
        lines.compactMap { line in
            let text = string(line.body).trimmingCharacters(in: .whitespaces)
            return text.hasPrefix("[") && text.hasSuffix("]") ? String(text.dropFirst().dropLast()).lowercased() : nil
        }
    }
    func encoded(_ value: String) throws -> Data {
        guard let data = value.data(using: encoding), String(data: data, encoding: encoding) == value else { throw OutputJobWriteError.invalidText }
        return data
    }
    func replacingValue(_ line: Line, with value: String) throws -> Line {
        var line = line
        let bytes = try encoded(value), body = line.body, equals = body.firstIndex(of: 61)!
        var first = equals + 1, last = body.endIndex
        while first < last && (body[first] == 32 || body[first] == 9) { first += 1 }
        while last > first && (body[last - 1] == 32 || body[last - 1] == 9) { last -= 1 }
        line.body = body[..<first] + bytes + body[last...]
        return line
    }
    mutating func append(_ values: [(String, String)], section: String) throws {
        let bodies = try values.map { key, value in try encoded(key + "=" + value) }
        let target = "[\(section)]", headers = lines.indices.filter { string(lines[$0].body).trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(target) == .orderedSame }
        guard headers.count <= 1 else { throw OutputJobWriteError.ambiguousKey(section) }
        let newline = lines.first { !$0.ending.isEmpty }?.ending ?? Data([10]), trailing = lines.last?.ending.isEmpty == false
        let header: Int
        if let existing = headers.first { header = existing }
        else {
            if !lines.isEmpty, lines[lines.count - 1].ending.isEmpty { lines[lines.count - 1].ending = newline }
            lines.append(.init(body: try encoded(target), ending: newline)); header = lines.count - 1
        }
        let end = lines.indices.dropFirst(header + 1).first {
            let text = string(lines[$0].body).trimmingCharacters(in: .whitespaces)
            return text.hasPrefix("[") && text.hasSuffix("]")
        } ?? lines.count
        if end > 0, lines[end - 1].ending.isEmpty { lines[end - 1].ending = newline }
        let added = bodies.enumerated().map { index, body in Line(body: body, ending: end == lines.count && index == bodies.count - 1 && !trailing ? Data() : newline) }
        lines.insert(contentsOf: added, at: end)
    }
}

private struct OutputMediumPair: Hashable { let output, medium: Int }
private enum OutputJobAddress {
    case output(Int), medium(Int), link(OutputMediumPair), setting(Int)
    case opaqueOutput(Int), opaqueMedium(Int), opaque
    private static let linkPattern = try! NSRegularExpression(pattern: "^outputenabled([0-9]+)_outputmedium([0-9]+)$")
    private static let outputPattern = try! NSRegularExpression(pattern: "^(?:outputtype|outputname|outputcategory|outputdocumentpath|outputvariantname|outputenabled|outputdefault|pageoptions|pcbprintpreferences|swiftiumsettings)([0-9]+)$")
    private static let configurationPattern = try! NSRegularExpression(pattern: "^configuration([0-9]+)_(?:name|item)([0-9]+)$")
    private static let mediumPattern = try! NSRegularExpression(pattern: "^outputmedium([0-9]+)(?:_(?:type|printer|printeroptions))?$")
    private static let opaqueOutputPattern = try! NSRegularExpression(pattern: "^(?:configuration|outputtype|outputname|outputcategory|outputdocumentpath|outputvariantname|outputenabled|outputdefault|pageoptions|pcbprintpreferences|swiftiumsettings)([0-9]+)")
    private static let opaqueMediumPattern = try! NSRegularExpression(pattern: "^outputmedium([0-9]+)")
    static let digits = try! NSRegularExpression(pattern: "[0-9]+")
    private static let settings = ["OutputFilePath", "ReleaseManaged", "OutputBasePath", "OutputPathMedia", "OutputPathMediaValue", "OutputPathOutputer", "OutputPathOutputerPrefix", "OutputPathOutputerValue", "OutputFileName", "OutputFileNameMulti", "UseOutputNameForMulti", "OutputFileNameSpecial", "OpenOutput", "PromptOverwrite", "PublishMethod", "ZoomLevel", "FitSCHPrintSizeToDoc", "FitPCBPrintSizeToDoc", "GenerateNetsInfo", "MarkPins", "MarkNetLabels", "MarkPortsId", "GenerateTOC", "ShowComponentParameters", "GlobalBookmarks", "PDFACompliance", "PDFVersion", "MediaFormat", "FixedDimensions", "Width", "Height", "MultiFile", "FramesPerSecond", "FramesPerSecondDenom", "AviPixelFormat", "AviCompression", "AviQuality", "FFmpegVideoCodecId", "FFmpegPixelFormat", "FFmpegQuality", "WmvVideoCodecName", "WmvQuality", "RelativeOutputPath", "OpenOutputs", "AddToProject", "TimestampFolder", "UseOutputName", "OpenODBOutput", "OpenGerberOutput", "OpenNCDrillOutput", "OpenIPCOutput", "EnableReload"].map { $0.lowercased() }
    private static func positive(_ text: String) throws -> Int {
        guard let value = Int(text) else { throw OutputJobWriteError.positionOverflow }
        guard value > 0, String(value) == text else { throw OutputJobWriteError.unsupportedStructure("Noncanonical index: \(text)") }
        return value
    }
    private static func indices(_ regex: NSRegularExpression, _ key: String) throws -> [Int]? {
        let text = key as NSString
        guard let match = regex.firstMatch(in: key, range: NSRange(location: 0, length: text.length)) else { return nil }
        return try (1..<match.numberOfRanges).map { try positive(text.substring(with: match.range(at: $0))) }
    }
    static func parse(_ entry: OutputJobLines.Entry) throws -> Self? {
        let key = entry.key
        if entry.section == "outputgroup1" {
            if let n = try indices(linkPattern, key) { return .link(.init(output: n[0], medium: n[1])) }
            if let n = try indices(outputPattern, key) { return .output(n[0]) }
            if let n = try indices(configurationPattern, key) { return .output(n[0]) }
            if let n = try indices(mediumPattern, key) { return .medium(n[0]) }
            if let n = try indices(opaqueOutputPattern, key) { return .opaqueOutput(n[0]) }
            if let n = try indices(opaqueMediumPattern, key) { return .opaqueMedium(n[0]) }
            let reserved = ["configuration", "outputtype", "outputname", "outputcategory", "outputdocumentpath", "outputvariantname", "outputenabled", "outputdefault", "pageoptions", "pcbprintpreferences", "swiftiumsettings", "outputmedium"]
            if reserved.contains(where: { key.hasPrefix($0) }) { throw OutputJobWriteError.unsupportedStructure("Malformed indexed key: \(key)") }
        } else if ["publishsettings", "generatedfilessettings"].contains(entry.section) {
            for prefix in settings where key.hasPrefix(prefix) {
                let tail = String(key.dropFirst(prefix.count))
                if !tail.isEmpty, tail.utf8.allSatisfy({ (48...57).contains($0) }) { return .setting(try positive(tail)) }
            }
            let matches = digits.matches(in: key, range: NSRange(location: 0, length: (key as NSString).length))
            if let last = matches.last, NSMaxRange(last.range) == (key as NSString).length { return .opaqueMedium(try positive((key as NSString).substring(with: last.range))) }
        }
        return key.utf8.contains(where: { (48...57).contains($0) }) ? .opaque : nil
    }
}

private struct OutputJobStructure {
    let job: OutputJob
    let group: OutputJob.Group
    let entries: [OutputJobLines.Entry]
    let addresses: [Int: OutputJobAddress]
    let positions: [OutputMediumPair: Int]
    init(_ lines: OutputJobLines) throws {
        let job = try OutputJob(data: lines.data)
        guard job.usesEvidencedSingleGroup, job.problems.isEmpty else { throw OutputJobWriteError.unsupportedStructure("Structural authoring requires one unambiguous OutputGroup1") }
        let group = job.groups[0], entries = lines.entries
        let sections = lines.sectionNames
        guard Set(sections).count == sections.count, !sections.contains(where: { $0.hasPrefix("outputgroup") && $0 != "outputgroup1" }) else { throw OutputJobWriteError.unsupportedStructure("Duplicate or unsupported output groups") }
        guard job.fileVersion == OutputJob.supportedVersion else { throw OutputJobWriteError.unsupportedStructure("Only OutJob Version 1.0 is supported") }
        let outputIDs = Set(group.outputs.map(\.index)), mediumIDs = Set(group.media.map(\.index))
        let keys = Dictionary(grouping: entries, by: \.section).mapValues { Set($0.map(\.key)) }
        var seen: [String: Set<String>] = [:], mapped: [Int: OutputJobAddress] = [:], links: [OutputMediumPair: Int] = [:]
        for entry in entries {
            guard seen[entry.section, default: []].insert(entry.key).inserted else { throw OutputJobWriteError.ambiguousKey(entry.key) }
            guard let address = try OutputJobAddress.parse(entry) else { continue }
            mapped[entry.line] = address
            switch address {
            case let .output(n), let .opaqueOutput(n):
                guard outputIDs.contains(n) else { throw OutputJobWriteError.unsupportedStructure("Dangling output dependency: \(entry.key)") }
                if case .output = address, entry.key.hasPrefix("configuration") {
                    let other = entry.key.contains("_name") ? entry.key.replacingOccurrences(of: "_name", with: "_item") : entry.key.replacingOccurrences(of: "_item", with: "_name")
                    guard keys[entry.section]?.contains(other) == true else { throw OutputJobWriteError.unsupportedStructure("Unpaired configuration: \(entry.key)") }
                }
            case let .medium(m), let .setting(m), let .opaqueMedium(m):
                guard mediumIDs.contains(m) else { throw OutputJobWriteError.unsupportedStructure("Dangling medium dependency: \(entry.key)") }
            case let .link(pair):
                guard let value = Int(entry.value), value >= 0, value < Int.max else { throw OutputJobWriteError.positionOverflow }
                links[pair] = value
            case .opaque: break
            }
        }
        guard group.outputs.enumerated().allSatisfy({ $0.element.index == $0.offset + 1 }), group.media.enumerated().allSatisfy({ $0.element.index == $0.offset + 1 }) else { throw OutputJobWriteError.unsupportedStructure("Output and medium indices must be contiguous from1") }
        let (pairs, overflow) = group.outputs.count.multipliedReportingOverflow(by: group.media.count)
        guard !overflow, pairs == links.count else { throw OutputJobWriteError.unsupportedStructure("Complete output/medium matrix required") }
        for output in group.outputs {
            guard let raw = entries.first(where: { $0.section == "outputgroup1" && $0.key == "outputenabled\(output.index)" })?.value,
                  let enabled = Int(raw), enabled == 0 || enabled == 1 else { throw OutputJobWriteError.unsupportedStructure("OutputEnabled\(output.index) must be0 or1") }
        }
        for medium in group.media {
            var positive: [Int] = []
            for output in group.outputs {
                guard let position = links[.init(output: output.index, medium: medium.index)] else { throw OutputJobWriteError.unsupportedStructure("Missing output/medium pair") }
                if position > 0 { positive.append(position) }
            }
            // Distinct positive positions; Altium leaves gaps after disabling an output, so gaps are kept, not renumbered.
            guard Set(positive).count == positive.count else { throw OutputJobWriteError.unsupportedStructure("Medium link positions must be distinct") }
        }
        let names = group.media.map { OutputJob.normalizedMediumName($0.name) }
        guard !names.contains(""), Set(names).count == names.count else { throw OutputJobWriteError.unsupportedStructure("Medium names must be unambiguous") }
        guard OutputJob.normalizedMediumName(group.targetMedium).isEmpty || group.targetMediumIndex != nil else { throw OutputJobWriteError.unsupportedStructure("Unknown target medium") }
        self.job = job; self.group = group; self.entries = entries; addresses = mapped; positions = links
    }
    func output(_ n: Int) throws -> OutputJob.Output {
        guard let output = group.outputs.first(where: { $0.index == n }) else { throw OutputJobWriteError.missingOutput(n) }
        guard OutputJobGenerator(rawValue: output.type) != nil else { throw OutputJobWriteError.unsupportedGenerator(output.type) }
        return output
    }
    func medium(_ n: Int) throws -> OutputJob.Medium {
        guard let medium = group.media.first(where: { $0.index == n }), medium.type == "GeneratedFiles" else { throw OutputJobWriteError.unsupportedMedium(n) }
        return medium
    }
    func remap(_ lines: inout OutputJobLines, outputs: [Int: Int], media: [Int: Int], deletedOutput: Int? = nil) throws {
        let outputChanged = group.outputs.contains { outputs[$0.index] != $0.index }, mediumChanged = group.media.contains { media[$0.index] != $0.index }
        for entry in entries {
            switch addresses[entry.line] {
            case let .opaqueOutput(n)?: if outputs[n] != n { throw OutputJobWriteError.unsupportedStructure("Unknown indexed dependency: \(entry.key)") }
            case let .opaqueMedium(m)?: if media[m] != m { throw OutputJobWriteError.unsupportedStructure("Unknown indexed dependency: \(entry.key)") }
            case .opaque?: if outputChanged || mediumChanged { throw OutputJobWriteError.unsupportedStructure("Unknown indexed dependency: \(entry.key)") }
            default: break
            }
        }
        let knownMediumTypes = ["GeneratedFiles", "Publish", "Printer", "Multimedia"]
        for medium in group.media where media[medium.index] != medium.index && !knownMediumTypes.contains(medium.type) { throw OutputJobWriteError.unsupportedMedium(medium.index) }
        let entryByLine = Dictionary(uniqueKeysWithValues: entries.map { ($0.line, $0) }), trailing = lines.lines.last?.ending.isEmpty == false
        var result: [OutputJobLines.Line] = []
        for (index, original) in lines.lines.enumerated() {
            var line = original, replacements: [Int: Int] = [:]
            switch addresses[index] {
            case let .output(n)?: guard let target = outputs[n] else { continue }; replacements[0] = target
            case let .medium(m)?, let .setting(m)?: guard let target = media[m] else { continue }; replacements[0] = target
            case let .link(pair)?:
                guard let n = outputs[pair.output], let m = media[pair.medium] else { continue }
                replacements[0] = n; replacements[1] = m
                if let deletedOutput, let old = positions[pair], let removed = positions[.init(output: deletedOutput, medium: pair.medium)], removed > 0, old > removed {
                    line = try lines.replacingValue(line, with: String(old - 1))
                }
            default: break
            }
            if !replacements.isEmpty, entryByLine[index] != nil {
                let equals = line.body.firstIndex(of: 61)!, old = lines.string(Data(line.body[..<equals]))
                let changed = NSMutableString(string: old), matches = OutputJobAddress.digits.matches(in: old, range: NSRange(location: 0, length: (old as NSString).length))
                for (position, match) in matches.enumerated().reversed() { if let value = replacements[position] { changed.replaceCharacters(in: match.range, with: String(value)) } }
                line.body = try lines.encoded(changed as String) + line.body[equals...]
            }
            result.append(line)
        }
        if !trailing, !result.isEmpty { result[result.count - 1].ending = Data() }
        lines.lines = result
    }
}

extension OutputJobText {
    public static func newJob(_ settings: OutputJobGroupSettings, variantNames: [String]? = nil) throws -> Self {
        let name = try checkedText(settings.name, empty: false), description = try checkedText(settings.description)
        let variant = try checkedVariant(settings.variant, names: variantNames)
        guard settings.targetMedium == nil || settings.targetMedium == 1 else { throw OutputJobWriteError.missingMedium }
        let text = "[OutputJobFile]\nVersion=1.0\nDescription=\(description)\n[OutputGroup1]\nName=\(name)\nDescription=\(description)\nTargetOutputMedium=Files\nVariantName=\(variant.isEmpty ? "[No Variations]" : variant)\n\(variant.isEmpty || variant == "[No Variations]" ? "" : "VariantScope=1\n")OutputMedium1=Files\nOutputMedium1_Type=GeneratedFiles\n[PublishSettings]\nOutputPathMedia1=[Media Name]\nOutputPathOutputer1=[Output Type]\n[GeneratedFilesSettings]\nRelativeOutputPath1=Project Outputs\n"
        let result = try Self(data: Data(text.utf8), variantNames: variantNames)
        _ = try OutputJobStructure(OutputJobLines(result.originalData))
        return result
    }
    /// Structural readiness is separate from scalar preserving patches and the executable Swiftium profile.
    public func authoringIssue() -> String? {
        do { _ = try OutputJobStructure(OutputJobLines(originalData, usesWindows1252: usesWindows1252)); return nil }
        catch { return String(describing: error) }
    }
    static func checkedText(_ value: String, empty: Bool = true, component: Bool = false) throws -> String {
        guard !value.contains(where: { $0.isNewline || $0 == "\0" }), empty || !value.trimmingCharacters(in: .whitespaces).isEmpty else { throw OutputJobWriteError.invalidValue }
        if component {
            guard Self.isValidWindowsComponent(value) else { throw OutputJobWriteError.invalidValue }
        }
        return value
    }
    static func checkedVariant(_ name: String?, names: [String]?) throws -> String {
        let value = try checkedText(name ?? "")
        guard value == value.trimmingCharacters(in: .whitespaces) else { throw OutputJobWriteError.invalidValue }
        if let names, !value.isEmpty, value != "[No Variations]", !names.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) { throw OutputJobWriteError.unknownVariant(value) }
        return value
    }
    static func checkedSource(_ source: String?, generator: OutputJobGenerator) throws -> String {
        let value = try checkedText(source ?? generator.defaultSource)
        guard !value.contains("|"), value == value.trimmingCharacters(in: .whitespaces) else { throw OutputJobWriteError.invalidValue }
        if generator.usesWholeProject {
            guard value.isEmpty || value == "[Project Physical Documents]" || generator == .bom && value == "[Project]" else { throw OutputJobWriteError.unsupportedStructure("\(generator.rawValue) requires the complete project schematics") }
        } else if value.hasPrefix("[") {
            guard value == "[Project Physical Documents]" || generator.usesPCB && value == "[PCB Document 1]" else { throw OutputJobWriteError.invalidValue }
        } else {
            guard !value.hasPrefix("/"), !value.hasPrefix("\\"), !value.contains(":") else { throw OutputJobWriteError.invalidValue }
        }
        return value
    }
    /// Altium's PageOptions of every corpus PcbPrintView output (limesdr ExportAssemblyDrawings / ExportDrills OutJob).
    static let pageOptions = "Record=PageOptions|CenterHorizontal=True|CenterVertical=True|PrintScale=1.00|XCorrection=1.00|YCorrection=1.00|PrintKind=1|BorderSize=5000000|LeftOffset=0|BottomOffset=0|Orientation=2|PaperLength=1000|PaperWidth=1000|Scale=100|PaperSource=7|PrintQuality=-3|MediaType=1|DitherType=10|PrintScaleMode=1|PaperKind=A4|PaperIndex=9"
    func replacingStructure(_ edit: OutputJobEdit, group index: Int, variantNames names: [String]?) throws -> Self {
        guard index == 1 else { throw OutputJobWriteError.unsupportedStructure("Only OutputGroup1 structural authoring is supported") }
        var lines = try OutputJobLines(originalData, usesWindows1252: usesWindows1252)
        let layout = try OutputJobStructure(lines), group = layout.group
        let outputs = group.outputs.map(\.index), media = group.media.map(\.index)
        let outputMap = Dictionary(uniqueKeysWithValues: outputs.map { ($0, $0) }), mediumMap = Dictionary(uniqueKeysWithValues: media.map { ($0, $0) })
        func checkedName(_ name: String) throws -> String { try Self.checkedText(name, empty: false, component: true) }
        func checkedMediumName(_ name: String, excluding: Int? = nil) throws -> String {
            let value = try checkedName(name)
            guard !group.media.contains(where: { $0.index != excluding && OutputJob.normalizedMediumName($0.name) == OutputJob.normalizedMediumName(value) }) else { throw OutputJobWriteError.ambiguousKey("Medium name \(value)") }
            return value
        }
        switch edit {
        case let .setGroup(settings):
            let name = try Self.checkedText(settings.name, empty: false), description = try Self.checkedText(settings.description), variant = try Self.checkedVariant(settings.variant, names: names)
            let target: String
            if let n = settings.targetMedium {
                guard let medium = group.media.first(where: { $0.index == n }) else { throw OutputJobWriteError.missingMedium }
                target = medium.name
            } else { target = "" }
            for (key, value) in [("Name", name), ("Description", description), ("VariantName", variant.isEmpty ? "[No Variations]" : variant)] { try lines.set(key, value: value, group: 1, output: nil) }
            try lines.scopeJobVariant(variant, of: group)
            if settings.targetMedium != group.targetMediumIndex { try lines.set("TargetOutputMedium", value: target, group: 1, output: nil) }
        case let .addOutput(generator, name, source, requested, recordsFrom):
            let name = try checkedName(name), source = try Self.checkedSource(source, generator: generator)
            guard outputs.count < Int.max else { throw OutputJobWriteError.positionOverflow }
            // Print-type outputs go to a Publish medium (a new "PDF" one when the job has none), the rest to GeneratedFiles (B63).
            let n = outputs.count + 1, type = OutputJobGenerator.mediumType(for: generator.rawValue)
            var destination: Int?, linked = media
            if let requested {
                guard let medium = group.media.first(where: { $0.index == requested }) else { throw OutputJobWriteError.unsupportedMedium(requested) }
                guard medium.type == type else { throw OutputJobWriteError.unsupportedStructure("\(generator.rawValue) outputs need a \(type) medium; medium \(requested) is \(medium.type)") }
                destination = requested
            } else { destination = (group.media.first { $0.type == type && $0.index == group.targetMediumIndex } ?? group.media.first { $0.type == type })?.index }
            if destination == nil, type == "Publish" {
                var mediumName = "PDF", suffix = 1
                while group.media.contains(where: { OutputJob.normalizedMediumName($0.name) == OutputJob.normalizedMediumName(mediumName) }) { suffix += 1; mediumName = "PDF \(suffix)" }
                let m = media.count + 1
                mediumName = try checkedMediumName(mediumName)
                try lines.append([("OutputMedium\(m)", mediumName), ("OutputMedium\(m)_Type", "Publish")] + outputs.map { ("OutputEnabled\($0)_OutputMedium\(m)", "0") }, section: "OutputGroup1")
                try lines.append([("OutputBasePath\(m)", "Project Outputs"), ("OutputPathMedia\(m)", "[Media Name]"), ("OutputPathOutputer\(m)", "[Output Type]"), ("PublishMethod\(m)", "0")], section: "PublishSettings")
                destination = m; linked.append(m)
            }
            var fields = [("OutputType\(n)", generator.rawValue), ("OutputName\(n)", name), ("OutputCategory\(n)", generator.category), ("OutputDocumentPath\(n)", source), ("OutputVariantName\(n)", ""), ("OutputEnabled\(n)", destination == nil ? "0" : "1")]
            for medium in linked {
                let maximum = layout.positions.filter { $0.key.medium == medium }.map(\.value).max() ?? 0
                guard maximum < Int.max else { throw OutputJobWriteError.positionOverflow }
                fields.append(("OutputEnabled\(n)_OutputMedium\(medium)", destination == medium ? String(maximum + 1) : "0"))
            }
            fields.append(("OutputDefault\(n)", "0"))
            if let recordsFrom {
                // Duplicate (B1867): the original output's page, configuration and print records, renumbered (byte-preserving values).
                guard outputs.contains(recordsFrom) else { throw OutputJobWriteError.missingOutput(recordsFrom) }
                let m = String(recordsFrom), group1 = lines.entries.filter { $0.section == "outputgroup1" }
                for entry in group1 {
                    let key = entry.key.lowercased()
                    if key == "pageoptions" + m || key == "pcbprintpreferences" + m || key.hasPrefix("configuration\(m)_") {
                        let head = entry.key.prefix { $0.isLetter }
                        fields.append((head + String(n) + entry.key.dropFirst(head.count + m.count), entry.value))
                    }
                }
            } else if let template = generator.printTemplate {
                fields += [("PageOptions\(n)", Self.pageOptions)]
                for (k, item) in template.enumerated() { fields += [("Configuration\(n)_Name\(k + 1)", "OutputConfigurationParameter\(k + 1)"), ("Configuration\(n)_Item\(k + 1)", item)] }
                fields.append(("PcbPrintPreferences\(n)", ""))
            }
            if recordsFrom == nil, let record = generator.recordName {
                var values = ["Record=" + record, "DocumentPath=" + source]
                switch generator.kind {
                case .gerber: values += ["GerberUnit=Metric", "NumberOfDecimals=5"]
                case .drill: values += ["Units=Metric", "NumberOfDecimals=4"]
                case .pickPlace: values += ["Units=Metric", "GenerateCSVFormat=True", "GenerateTextFormat=False", "Separator=."]
                // The TI corpus record (ti-tmds62levm Common Documentation.OutJob output 4), Altium's defaults.
                case .step: values += ["ExportComponentOptions=0", "ExportModelsOption=2", "ExportHolesOption=0", "CanSelectPrimitives=False",
                                       "IncludeMechanicalPadHoles=True", "IncludeElectricalPadHoles=True", "IncludeFreePadHoles=True", "ExportFoldedBoard=True",
                                       "ExportFoldedBoardRate=100", "ComponentSuffixType=0", "ComponentSuffix= ", "ExportCopperOption=0", "ExportCopperLayer=0"]
                default: break
                }
                fields += [("Configuration\(n)_Name1", "OutputConfigurationParameter1"), ("Configuration\(n)_Item1", values.joined(separator: "|"))]
            } else if recordsFrom == nil, generator == .bom {
                // A `General`-only BOM generated nothing in Altium 26.1.1. Items as goomba-sb0041b reference_gen.OutJob
                // output 7 (CSV, BatchMode 0, which Altium ran); grouping, sort and columns as einsy-rambo Einsy_Rambo.OutJob output 8,
                // Swiftium's BOM grouping (library reference, comment, footprint) and fixed columns.
                let general = "OpenExported=False|AddToProject=False|ReportBOMViolationsInMessages=False|ForceFit=False|NotFitted=False|Database=False|DatabasePriority=False|IncludePcbData=False|IncludeVaultData=False|IncludeCloudData=False|IncludeDocumentData=True|IncludeAlternatives=False|ShowExportOptions=True|TemplateFilename=|TemplateVaultGuid=|TemplateItemGuid=|TemplateRevisionGuid=|BatchMode=0|FormWidth=1200|FormHeight=710|SupplierProdQty=1|SupplierAutoQty=False|SupplierUseCachedPricing=False|SupplierCurrency=USD|SolutionsPerItem=1|SuppliersPerSolution=1|BomSetName=|ViewType=1"
                let columns = "Quantity=120|Designator=100|LibRef=120|Comment=120|Footprint=120"
                let items = [("ColumnNameFormat", "CaptionAsName"), ("General", general), ("GroupOrder", "LibRef=True|Comment=True|Footprint=True"),
                             ("SortOrder", "Designator=Up|Comment=Up|Footprint=Up"), ("VisibleOrder", columns), ("VisibleOrder_Flat", columns)]
                for (k, item) in items.enumerated() { fields += [("Configuration\(n)_Name\(k + 1)", item.0), ("Configuration\(n)_Item\(k + 1)", item.1)] }
            }
            try lines.append(fields, section: "OutputGroup1")
        case let .renameOutput(n, name):
            _ = try layout.output(n)
            try lines.set("OutputName\(n)", value: checkedName(name), group: 1, output: n)
        case let .deleteOutput(n):
            _ = try layout.output(n)
            let order = outputs.filter { $0 != n }, mapping = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset + 1) })
            try layout.remap(&lines, outputs: mapping, media: mediumMap, deletedOutput: n)
        case let .moveOutput(n, target):
            _ = try layout.output(n)
            guard target > 0, target <= outputs.count else { throw OutputJobWriteError.invalidValue }
            var order = outputs; order.remove(at: n - 1); order.insert(n, at: target - 1)
            try layout.remap(&lines, outputs: Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset + 1) }), media: mediumMap)
        case let .addGeneratedFilesMedium(name, folder):
            let name = try checkedMediumName(name), folder = try Self.checkedText(folder)
            guard media.count < Int.max else { throw OutputJobWriteError.positionOverflow }
            let n = media.count + 1
            try lines.append([("OutputMedium\(n)", name), ("OutputMedium\(n)_Type", "GeneratedFiles")] + outputs.map { ("OutputEnabled\($0)_OutputMedium\(n)", "0") }, section: "OutputGroup1")
            try lines.append([("OutputPathMedia\(n)", "[Media Name]"), ("OutputPathOutputer\(n)", "[Output Type]")], section: "PublishSettings")
            try lines.append([("RelativeOutputPath\(n)", folder)], section: "GeneratedFilesSettings")
            if OutputJob.normalizedMediumName(group.targetMedium).isEmpty { try lines.set("TargetOutputMedium", value: name, group: 1, output: nil) }
        case let .renameMedium(n, name):
            let medium = try layout.medium(n), name = try checkedMediumName(name, excluding: n)
            try lines.set("OutputMedium\(n)", value: name, section: "OutputGroup1")
            if group.targetMediumIndex == medium.index { try lines.set("TargetOutputMedium", value: name, group: 1, output: nil) }
        case let .setGeneratedFilesFolder(n, folder):
            _ = try layout.medium(n)
            let value = try Self.checkedText(folder)
            let bases = layout.entries.filter { ["publishsettings", "generatedfilessettings"].contains($0.section) && ["outputbasepath\(n)", "relativeoutputpath\(n)"].contains($0.key) }
            if bases.isEmpty { try lines.append([("RelativeOutputPath\(n)", value)], section: "GeneratedFilesSettings") }
            else { for entry in bases { try lines.set(entry.key, value: value, section: entry.section) } }
        case let .deleteMedium(n):
            let removed = try layout.medium(n), order = media.filter { $0 != n }
            try layout.remap(&lines, outputs: outputMap, media: Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset + 1) }))
            if group.targetMediumIndex == removed.index { try lines.set("TargetOutputMedium", value: group.media.first(where: { $0.index != n })?.name ?? "", group: 1, output: nil) }
            for output in group.outputs where output.enabled && !order.contains(where: { layout.positions[.init(output: output.index, medium: $0), default: 0] > 0 }) {
                try lines.set("OutputEnabled\(output.index)", value: "0", group: 1, output: output.index)
            }
        case let .moveMedium(n, target):
            _ = try layout.medium(n)
            guard target > 0, target <= media.count else { throw OutputJobWriteError.invalidValue }
            var order = media; order.remove(at: n - 1); order.insert(n, at: target - 1)
            try layout.remap(&lines, outputs: outputMap, media: Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset + 1) }))
        case let .setMediumOutputs(n, order):
            _ = try layout.medium(n)
            guard order.count <= outputs.count, Set(order).count == order.count, order.allSatisfy({ outputs.contains($0) }) else { throw OutputJobWriteError.invalidValue }
            if let print = group.outputs.first(where: { order.contains($0.index) && OutputJobGenerator.mediumType(for: $0.type) != "GeneratedFiles" }) {
                throw OutputJobWriteError.unsupportedStructure("\(print.type) outputs need a Publish medium, not GeneratedFiles medium \(n)")
            }
            let positions = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset + 1) })
            for output in group.outputs {
                let old = layout.positions[.init(output: output.index, medium: n)]!, value = positions[output.index] ?? 0
                if value != old { try lines.set("OutputEnabled\(output.index)_OutputMedium\(n)", value: String(value), group: 1, output: output.index) }
                if old == 0 && value > 0 { try lines.set("OutputEnabled\(output.index)", value: "1", group: 1, output: output.index) }
                else if value == 0 && !media.contains(where: { $0 != n && layout.positions[.init(output: output.index, medium: $0), default: 0] > 0 }) { try lines.set("OutputEnabled\(output.index)", value: "0", group: 1, output: output.index) }
            }
        case let .moveInMedium(output, n, target):
            _ = try layout.output(output)
            guard group.media.contains(where: { $0.index == n }) else { throw OutputJobWriteError.unsupportedMedium(n) }
            // Rank by position; the sorted position values (gaps included) are reassigned in the new order, so only the moved span changes.
            let ranked = group.outputs.compactMap { o in layout.positions[.init(output: o.index, medium: n)].flatMap { $0 > 0 ? (o.index, $0) : nil } }.sorted { $0.1 < $1.1 }
            guard let from = ranked.firstIndex(where: { $0.0 == output }), target > 0, target <= ranked.count else { throw OutputJobWriteError.invalidValue }
            var order = ranked.map(\.0); order.remove(at: from); order.insert(output, at: target - 1)
            for (o, position) in zip(order, ranked.map(\.1)) where layout.positions[.init(output: o, medium: n)] != position {
                try lines.set("OutputEnabled\(o)_OutputMedium\(n)", value: String(position), group: 1, output: o)
            }
        default: throw OutputJobWriteError.invalidValue
        }
        _ = try OutputJobStructure(lines)
        return try Self(data: lines.data, variantNames: self.variantNames, usesWindows1252: usesWindows1252, document: document)
    }
}
