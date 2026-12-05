import Foundation
import AltiumContainer
import SwiftiumModel

extension ProjectDocument {
    /// Generated settings, in the order observed in native corpus projects. No vendor template bytes.
    public static func newProject() throws -> ProjectDocument {
        try ProjectDocument(data: Data([239, 187, 191]) + Data(("[Design]\r\nVersion=1.0\r\nHierarchyMode=0\r\nChannelRoomNamingStyle=0\r\nChannelDesignatorFormatString=$Component_$RoomName\r\nChannelRoomLevelSeperator=_\r\nAllowPortNetNames=0\r\nAllowSheetEntryNetNames=1\r\nAppendSheetNumberToLocalNets=0\r\nNetlistSinglePinNets=0\r\nDefaultConfiguration=Sources\r\nReorderDocumentsOnCompile=1\r\nNameNetsHierarchically=0\r\nPowerPortNamesTakePriority=0\r\n\r\n[Preferences]\r\nPrefsVaultGUID=\r\nPrefsRevisionGUID=\r\n\r\n[Configuration1]\r\nName=Sources\r\nParameterCount=0\r\nConstraintFileCount=0\r\nReleaseItemId=\r\nVariant=[No Variations]\r\nOutputJobsCount=0\r\nContentTypeGUID=CB6F2064-E317-11DF-B822-12313F0024A2\r\nConfigurationType=Source\r\n\r\n").utf8))
    }

    public var parameterRows: [ProjectParameter] {
        sections.filter { Self.parameterIndex($0.name) != nil }.compactMap {
            guard let name = $0.value("Name"), let value = $0.value("Value") else { return nil }
            return .init(name: name, value: value, section: $0.name)
        }
    }

    /// Patches only parameter sections. Unknown sections, encoding and untouched lines remain verbatim.
    public func replacingParameters(_ rows: [ProjectParameter]) throws -> ProjectDocument {
        if rows == parameterRows { return self }
        var names = Set<String>(), sources = Set<String>()
        for row in rows {
            guard !row.name.isEmpty, row.name == row.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  !row.name.contains(where: { $0.isNewline || $0 == "\0" }),
                  !row.value.contains(where: { $0.isNewline || $0 == "\0" }), names.insert(row.name.uppercased()).inserted else {
                throw LibraryError.malformed("Project parameter names must be nonempty and unique; names and values must be single lines")
            }
            if let section = row.section {
                guard sources.insert(section.lowercased()).inserted else { throw LibraryError.malformed("Repeated parameter section") }
            }
        }
        let spans = try documentSpans().filter { Self.parameterIndex($0.name) != nil }
        guard spans.count == parameterRows.count, Set(spans.compactMap { Self.parameterIndex($0.name) }).count == spans.count,
              sections.filter({ Self.parameterIndex($0.name) != nil }).allSatisfy({ section in
                  section.entries.filter { $0.key.caseInsensitiveCompare("Name") == .orderedSame }.count == 1 && section.entries.filter { $0.key.caseInsensitiveCompare("Value") == .orderedSame }.count == 1
              }) else {
            throw LibraryError.unsupported("Malformed or ambiguous project parameters; preserve the original file")
        }
        let newline = originalData.firstIndex(of: 10).map { $0 > 0 && originalData[$0 - 1] == 13 ? "\r\n" : "\n" } ?? (originalData.contains(13) ? "\r" : "\r\n")
        var blocks: [Data] = []
        for (index, row) in rows.enumerated() {
            if let section = row.section {
                guard let source = spans.first(where: { $0.name.caseInsensitiveCompare(section) == .orderedSame }) else { throw LibraryError.malformed("Stale parameter section") }
                let encoding: String.Encoding = originalData.starts(with: [239,187,191]) ? .utf8 : .windowsCP1252
                guard let text = String(data: originalData[source.start..<source.end], encoding: encoding) else { throw LibraryError.malformed("Invalid parameter encoding") }
                // Match complete lines without rebuilding their terminators or unknown content.
                let pattern = try NSRegularExpression(pattern: "(?im)^([ \t]*(name|value)[ \t]*=)([^\r\n]*)")
                let range = NSRange(text.startIndex..., in: text), matches = pattern.matches(in: text, range: range)
                guard matches.count == 2, Set(matches.map { (text as NSString).substring(with: $0.range(at: 2)).lowercased() }) == ["name", "value"] else {
                    throw LibraryError.unsupported("Missing or duplicate parameter key")
                }
                let output = NSMutableString(string: text)
                for match in matches.reversed() {
                    let key = (text as NSString).substring(with: match.range(at: 2)).lowercased()
                    output.replaceCharacters(in: match.range(at: 3), with: key == "name" ? row.name : row.value)
                }
                let header = try NSRegularExpression(pattern: "(?m)^[ \t]*\\[[^\r\n]*\\][ \t]*")
                guard let match = header.firstMatch(in: output as String, range: NSRange(location: 0, length: output.length)) else { throw LibraryError.malformed("Missing parameter header") }
                output.replaceCharacters(in: match.range, with: "[Parameter\(index + 1)]")
                var patched = output as String
                if !patched.hasSuffix("\n") && !patched.hasSuffix("\r") { patched += newline }
                blocks.append(try encoded(patched))
            } else {
                blocks.append(try encoded("[Parameter\(index + 1)]\(newline)Name=\(row.name)\(newline)Value=\(row.value)\(newline)\(newline)"))
            }
        }
        var bytes = originalData
        if spans.isEmpty {
            if !blocks.isEmpty, let last = bytes.last, last != 10 && last != 13 { bytes.append(try encoded(newline)) }
            for block in blocks { bytes.append(block) }
        } else {
            for (index, span) in spans.enumerated().reversed() {
                var replacement = index < blocks.count ? blocks[index] : Data()
                if index == spans.count - 1 { for block in blocks.dropFirst(spans.count) { replacement.append(block) } }
                bytes.replaceSubrange(span.start..<span.end, with: replacement)
            }
        }
        let result = try ProjectDocument(data: bytes)
        guard result.parameterRows.map({ [$0.name, $0.value] }) == rows.map({ [$0.name, $0.value] }) else { throw LibraryError.malformed("Project parameter verification failed") }
        return result
    }

    static func parameterIndex(_ name: String) -> Int? {
        guard name.lowercased().hasPrefix("parameter"), let n = Int(name.dropFirst(9)), n > 0 else { return nil }
        return n
    }

    /// Adds a relative file reference. The caller supplies the native document identity when available.
    public func addingDocument(path: String, uniqueID: String = "") throws -> ProjectDocument {
        let path = path.replacingOccurrences(of: "/", with: "\\")
        guard !path.isEmpty, !path.hasPrefix("\\"), !path.contains(where: { "<>\"|?*:".contains($0) }), !path.contains(where: { $0.isNewline || $0 == "\0" }),
              !uniqueID.contains(where: { $0.isNewline || $0 == "\0" }) else { throw LibraryError.malformed("Invalid relative document path or unique ID") }
        let normalized = try renumberedDocuments()
        if normalized.originalData != originalData { return try normalized.addingDocument(path: path, uniqueID: uniqueID) }
        let spans = try documentSpans()
        guard !sections.contains(where: { Self.documentIndex($0.name) != nil && $0.value("DocumentPath")?.replacingOccurrences(of: "/", with: "\\").caseInsensitiveCompare(path) == .orderedSame }) else {
            throw LibraryError.malformed("Document is already in project")
        }
        let n = spans.filter { Self.documentIndex($0.name) != nil }.count + 1
        let isSheet = path.lowercased().hasSuffix(".schdoc")
        let lastOrder = sections.filter { Self.documentIndex($0.name) != nil }.compactMap { Int($0.value("AnnotateOrder") ?? "") }.max() ?? 0
        guard !isSheet || lastOrder < Int.max else { throw LibraryError.malformed("Annotation order exhausted") }
        let order = isSheet ? max(1, lastOrder + 1) : -1
        let body = "[Document\(n)]\r\nDocumentPath=\(path)\r\nAnnotationEnabled=1\r\nAnnotateStartValue=1\r\nAnnotationIndexControlEnabled=0\r\nAnnotateSuffix=\r\nAnnotateScope=All\r\nAnnotateOrder=\(order)\r\nDoLibraryUpdate=1\r\nDoDatabaseUpdate=1\r\nClassGenCCAutoEnabled=1\r\nClassGenCCAutoRoomEnabled=\(isSheet ? 0 : 1)\r\nClassGenNCAutoScope=None\r\nDItemRevisionGUID=\r\nGenerateClassCluster=0\r\nDocumentUniqueId=\(uniqueID)\r\n\r\n"
        // Insert after the last document, before following unknown/configuration sections.
        let insertion = spans.last(where: { Self.documentIndex($0.name) != nil })?.end ?? spans.first(where: { $0.name.caseInsensitiveCompare("Preferences") == .orderedSame })?.end ?? spans.first?.end ?? originalData.count
        var bytes = originalData
        var addition = Data()
        if insertion > 0, ![10,13].contains(bytes[insertion - 1]) { addition.append(contentsOf: [13,10]) }
        addition.append(try encoded(body))
        bytes.insert(contentsOf: addition, at: insertion)
        return try ProjectDocument(data: bytes).renumberedDocuments()
    }

    /// Removes only the named document section; surviving document metadata and unknown sections remain verbatim.
    public func removingDocument(section: String) throws -> ProjectDocument {
        let spans = try documentSpans()
        guard let target = spans.first(where: { $0.name.caseInsensitiveCompare(section) == .orderedSame }), Self.documentIndex(target.name) != nil else {
            throw LibraryError.malformed("Project document section missing")
        }
        var bytes = originalData
        bytes.removeSubrange(target.start..<target.end)
        return try ProjectDocument(data: bytes).renumberedDocuments()
    }

    /// The named document section's `DocumentPath` set to `path` (a sheet renamed on disk, B1819); every other byte stays.
    public func renamingDocument(section: String, to path: String) throws -> ProjectDocument {
        let path = path.replacingOccurrences(of: "/", with: "\\")
        guard !path.isEmpty, !path.hasPrefix("\\"), !path.contains(where: { "<>\"|?*:".contains($0) || $0.isNewline || $0 == "\0" }) else { throw LibraryError.malformed("Invalid relative document path") }
        let spans = try documentSpans()
        guard let target = spans.first(where: { $0.name.caseInsensitiveCompare(section) == .orderedSame }), Self.documentIndex(target.name) != nil else {
            throw LibraryError.malformed("Project document section missing")
        }
        guard !sections.contains(where: { Self.documentIndex($0.name) != nil && $0.name.caseInsensitiveCompare(section) != .orderedSame
                && $0.value("DocumentPath")?.replacingOccurrences(of: "/", with: "\\").caseInsensitiveCompare(path) == .orderedSame }) else {
            throw LibraryError.malformed("Document is already in project")
        }
        // The section's DocumentPath line: its value, up to the line end.
        var bytes = originalData, start = target.start
        while start < target.end {
            var end = start
            while end < target.end, bytes[end] != 10, bytes[end] != 13 { end += 1 }
            let line = String(decoding: bytes[start..<end], as: UTF8.self)
            if let equals = line.firstIndex(of: "="), line[..<equals].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("DocumentPath") == .orderedSame {
                let key = try encoded(String(line[...equals]))
                bytes.replaceSubrange(start + key.count..<end, with: try encoded(path))
                return try ProjectDocument(data: bytes)
            }
            while end < target.end, bytes[end] == 10 || bytes[end] == 13 { end += 1 }
            start = end
        }
        throw LibraryError.malformed("Project document section has no DocumentPath")
    }

    private func renumberedDocuments() throws -> ProjectDocument {
        let spans = try documentSpans()
        var bytes = originalData, number = spans.filter { Self.documentIndex($0.name) != nil }.count
        for span in spans.reversed() where Self.documentIndex(span.name) != nil {
            let old = try encoded("[" + span.name + "]")
            let header = originalData.range(of: old, options: [], in: span.start..<span.end)
            guard let header else { throw LibraryError.malformed("Document header cannot be patched") }
            bytes.replaceSubrange(header, with: try encoded("[Document\(number)]"))
            number -= 1
        }
        return try ProjectDocument(data: bytes)
    }

    private static func documentIndex(_ name: String) -> Int? {
        guard name.lowercased().hasPrefix("document"), let n = Int(name.dropFirst(8)), n > 0 else { return nil }
        return n
    }
    func encoded(_ text: String) throws -> Data {
        let encoding: String.Encoding = originalData.starts(with: [239, 187, 191]) ? .utf8 : .windowsCP1252
        guard let data = text.data(using: encoding, allowLossyConversion: false) else { throw LibraryError.unsupported("Project text cannot be represented in project encoding") }
        return data
    }
    struct Span { var name: String; var start: Int; var end: Int }
    func documentSpans() throws -> [Span] {
        let bytes = [UInt8](originalData)
        var spans: [Span] = [], start = bytes.starts(with: [239,187,191]) ? 3 : 0
        while start < bytes.count {
            var end = start
            while end < bytes.count, bytes[end] != 10, bytes[end] != 13 { end += 1 }
            let line = String(decoding: bytes[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("["), line.hasSuffix("]") {
                if !spans.isEmpty { spans[spans.count - 1].end = start }
                spans.append(Span(name: String(line.dropFirst().dropLast()), start: start, end: bytes.count))
            }
            if end < bytes.count, bytes[end] == 13 { end += 1 }
            if end < bytes.count, bytes[end] == 10 { end += 1 }
            start = end
        }
        var seen = Set<Int>(), last = 0
        for span in spans {
            if let n = Self.documentIndex(span.name) {
                guard seen.insert(n).inserted, n > last else { throw LibraryError.malformed("Ambiguous or unordered DocumentN sections") }
                last = n
            }
        }
        return spans
    }
}

extension SchematicDocument {
    public var projectDocumentUniqueID: String {
        guard let stream = streams.first(where: { $0.path.caseInsensitiveCompare("FileHeader") == .orderedSame }),
              let record = stream.records.first, record.count >= 4 else { return "" }
        return Self.properties(Data(stream.data[(record.lowerBound + 4)..<record.upperBound]))["UNIQUEID"] ?? ""
    }
}


extension ProjectDocument {
    /// Native membership identity without importing geometry or rewriting the referenced file.
    public static func documentUniqueID(contentsOf url: URL) throws -> String {
        switch url.pathExtension.lowercased() {
        case "schdoc": return try SchematicDocument(contentsOf: url).projectDocumentUniqueID
        case "pcbdwf": return try draftsmanDocumentIdentity(Data(contentsOf: url))
        case "schlib":
            let file = try CompoundFile(contentsOf: url)
            return try libraryProperties(libraryStream(file, "FileHeader"))["UNIQUEID"] ?? ""
        case "pcbdoc":
            let data = try Data(contentsOf: url)
            if AsciiPcbDocument.recognizes(data) {
                _ = try AsciiPcbDocument(data: data)
                return SchematicDocument.properties(Data(data.prefix { $0 != 10 }))["UNIQUEID"] ?? ""
            }
            let file = try CompoundFile(data: data)
            var cursor = LibraryCursor(try libraryStream(file, "Board6/Data"))
            let block = try cursor.propblock()
            guard block.flag == 0 else { throw LibraryError.malformed("Binary board identity") }
            return SchematicDocument.properties(block.payload)["UNIQUEID"] ?? ""
        case "pcblib":
            let file = try CompoundFile(contentsOf: url)
            var cursor = LibraryCursor(try libraryStream(file, "FileHeader"))
            let length = Int(try cursor.u32()), version = try cursor.pstring()
            guard length == version.utf8.count, ["PCB 5.0 Binary Library File", "PCB 6.0 Binary Library File"].contains(version) else { throw LibraryError.malformed("Invalid PCB library header") }
            if cursor.offset == cursor.data.count { return "" }
            _ = try cursor.take(8) // Native float64 format version precedes the identity.
            let count = Int(try cursor.u32()), uid = try cursor.pstring()
            guard count == uid.utf8.count else { throw LibraryError.malformed("Invalid PCB library identity") }
            try cursor.end()
            return uid
        default: return ""
        }
    }
}
