import Foundation
import SwiftiumModel

extension BomDocText {
    /// Splices the edit in place; no other byte changes (FILENAME/DATE/TIME included: Altium rewrites them).
    /// Header values: refuses a missing or duplicated key in the target record (no key is added unknown to the format; the reader
    /// keeps the first of duplicates). Part choices: records and keys in Altium Designer 26's own layout.
    /// Refuses a value holding `|`, `¦`, CR, LF or NUL or outside Windows-1252, and any result whose reopen through `ActiveBom`
    /// differs from the original anywhere but the edit.
    public func replacing(_ edit: BomDocEdit) throws(BomDocWriteError) -> BomDocText {
        let bytes = [UInt8](originalData)
        // Logical records as ActiveBom joins them: a physical line starting (any case) `|RECORD=` or `RECORD=` opens one, any other
        // line continues it; a record ends before the line end of its last physical line.
        var starts: [Int] = [], line = 0
        while line < bytes.count {
            let head = bytes[line..<min(line + 8, bytes.count)].map { $0 >= 97 && $0 <= 122 ? $0 - 32 : $0 }
            if head.starts(with: "|RECORD=".utf8) || head.starts(with: "RECORD=".utf8) { starts.append(line) }
            guard let lf = bytes[line...].firstIndex(of: 10) else { break }
            line = lf + 1
        }
        func end(_ next: Int) -> Int {
            var end = next
            if end > 0, bytes[end - 1] == 10 { end -= 1; if end > 0, bytes[end - 1] == 13 { end -= 1 } }
            return end
        }
        func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        /// `start` is the key's first byte (the `|` before it, if any, is at `start - 1`).
        struct Field { var key: String; var start: Int; var value: Range<Int> }
        struct Record { var kind: String; var start, next: Int; var fields: [Field] }
        let records: [Record] = starts.indices.map { r in
            let next = r + 1 < starts.count ? starts[r + 1] : bytes.count, last = end(next)
            var fields: [Field] = [], start = starts[r]
            while start <= last {
                let stop = bytes[start..<last].firstIndex(of: 124) ?? last
                if let equals = bytes[start..<stop].firstIndex(of: 61) { fields.append(Field(key: text(start..<equals), start: start, value: equals + 1..<stop)) }
                start = stop + 1
            }
            let kind = fields.first { $0.key.caseInsensitiveCompare("RECORD") == .orderedSame }.map { text($0.value) } ?? ""
            return Record(kind: kind, start: starts[r], next: next, fields: fields)
        }
        func encoded(_ key: String, _ value: String) throws(BomDocWriteError) -> [UInt8] {
            guard !value.unicodeScalars.contains(where: { "|\u{A6}\r\n\0".unicodeScalars.contains($0) }) else {
                throw .refused("\(key) cannot hold |, ¦, a line break or NUL")
            }
            guard let data = value.data(using: .windowsCP1252, allowLossyConversion: false), String(data: data, encoding: .windowsCP1252) == value else {
                throw .refused("\(key) must be Windows-1252 text")
            }
            return [UInt8](data)
        }
        func header() throws(BomDocWriteError) -> Record {
            let candidates = records.filter { $0.kind == "BOM" }
            guard candidates.count == 1 else { throw .refused("the file needs exactly one RECORD=BOM header; it has \(candidates.count)") }
            return candidates[0]
        }
        func matching(_ record: Record, _ key: String) -> [Field] { record.fields.filter { $0.key.caseInsensitiveCompare(key) == .orderedSame } }
        /// The record positions of catalog item `item` and of its part choices (the reader gives a part choice to the item before it).
        func block(_ item: Int) throws(BomDocWriteError) -> (item: Int, choices: [Int]) {
            let items = records.indices.filter { records[$0].kind == "CatalogItem" }
            guard items.indices.contains(item) else { throw .refused("catalog item \(item) does not exist; the BomDoc has \(items.count)") }
            let stop = item + 1 < items.count ? items[item + 1] : records.count
            return (items[item], (items[item] + 1..<stop).filter { records[$0].kind == "PartChoice" })
        }
        func choice(_ item: Int, _ choice: Int) throws(BomDocWriteError) -> Int {
            let choices = try block(item).choices
            guard choices.indices.contains(choice) else { throw .refused("catalog item \(item) has no part choice \(choice); it has \(choices.count)") }
            return choices[choice]
        }

        let before = ActiveBom(data: originalData)
        var expected = before
        // Byte splices on the original, applied from the end so earlier offsets hold.
        var splices: [(range: Range<Int>, bytes: [UInt8])] = []
        func setHeader(_ key: String, _ value: String) throws(BomDocWriteError) {
            let matches = matching(try header(), key)
            guard matches.count < 2 else { throw .refused("\(key) appears \(matches.count) times in the target record (the reader keeps the first): ambiguous") }
            guard let field = matches.first else { throw .refused("the target record has no \(key) key, and Swiftium adds none") }
            splices.append((field.value, try encoded(key, value)))
            if let index = expected.header.firstIndex(where: { $0.key == key }) { expected.header[index].value = value }
        }
        switch edit {
        case let .setCurrency(code):
            guard code.count == 3, code.allSatisfy({ $0.isASCII && $0.isUppercase }) else { throw .refused("CURRENCY must be three upper-case letters (ISO 4217)") }
            try setHeader("CURRENCY", code)
        case let .setProductionQuantity(quantity):
            guard quantity > 0 else { throw .refused("PRODUCTIONQUANTITY must be a positive integer") }
            try setHeader("PRODUCTIONQUANTITY", String(quantity))
        case let .addManualSolution(item, solution):
            guard !solution.manufacturer.isEmpty, !solution.partNumber.isEmpty else { throw .refused("a manual solution needs a manufacturer and a part number") }
            guard !solution.priceBreaks.isEmpty, solution.priceBreaks.allSatisfy({ $0.quantity > 0 && $0.price >= 0 }),
                  zip(solution.priceBreaks, solution.priceBreaks.dropFirst()).allSatisfy({ $0.quantity < $1.quantity }) else {
                throw .refused("a manual solution needs price breaks with positive, increasing quantities and prices of zero or more")
            }
            guard solution.availableQuantity >= 0 else { throw .refused("the available quantity cannot be negative") }
            let currencies = matching(try header(), "CURRENCY")
            guard currencies.count == 1 else { throw .refused("the BOM header needs one CURRENCY for the solution's prices; it has \(currencies.count)") }
            let currency = text(currencies[0].value), (catalog, _) = try block(item)
            // Altium Designer 26's manual PartChoice, key for key.
            var fields: [(String, String)] = [
                ("PARTCHOICETYPE", "MANUAL"), ("SUPPLIERSOURCE", ""), ("MANUFACTURER", solution.manufacturer), ("MANUFACTURERALIASES", ""),
                ("MANUFACTURERPARTNO", solution.partNumber), ("CIIVAID", ""), ("SUPPLIER", solution.supplier),
                ("SUPPLIERPARTNO", solution.supplierPartNumber), ("PROVIDERNAME", ""), ("PROVIDERGUID", ""), ("DESCRIPTION", solution.description),
                ("RANK", "3"), ("AVAILABLEQUANTITY", String(solution.availableQuantity)),
                ("BESTUNITPRICE", "\(solution.priceBreaks.map(\.price).min()!)"), ("CURRENCY", currency), ("ORIGINALCURRENCY", currency),
                ("SUPPLIERURL", ""), ("PRODUCTPHOTOURL", ""), ("MANUFACTURERPACKAGING", ""), ("SUPPLIERPACKAGING", ""), ("DATASHEETS", ""),
                ("LASTUPDATED", ""), ("PRICECOUNT", String(solution.priceBreaks.count)),
            ]
            for (n, step) in solution.priceBreaks.enumerated() { fields += [("P\(n + 1)", "\(step.price)"), ("Q\(n + 1)", String(step.quantity)), ("L\(n + 1)", "")] }
            var record = Array("|RECORD=PartChoice".utf8)
            for (key, value) in fields { record += Array("|\(key)=".utf8) + (try encoded(key, value)) }
            // After the item's ManufacturerLink and PartChoice records, before its Solution/PartChoiceGroups.
            var last = catalog
            while last + 1 < records.count, ["ManufacturerLink", "PartChoice"].contains(records[last + 1].kind) { last += 1 }
            let newline: [UInt8] = bytes.firstIndex(of: 10).map { $0 > 0 && bytes[$0 - 1] == 13 } == true ? [13, 10] : [10]
            let at = last + 1 < records.count ? records[last + 1].start : bytes.count
            splices.append((at..<at, at == bytes.count && bytes.last != 10 ? newline + record : record + newline))
            expected.items[item].partChoices.append(fields.map { ActiveBom.Property(key: $0.0, value: $0.1) })
        case let .setDefaultSolution(item, target):
            let choices = try block(item).choices
            if let target, !choices.indices.contains(target) { throw .refused("catalog item \(item) has no part choice \(target); it has \(choices.count)") }
            let pinKeys = ["PINNED", "PRIORITY"]
            func isPin(_ key: String) -> Bool { pinKeys.contains { $0.caseInsensitiveCompare(key) == .orderedSame } }
            for (n, r) in choices.enumerated() {
                for field in records[r].fields where isPin(field.key) { splices.append((field.start - 1..<field.value.upperBound, [])) }
                expected.items[item].partChoices[n].removeAll { isPin($0.key) }
            }
            if let target {
                // Altium writes the pin after LIFECYCLESTATUS, before LASTUPDATEDAT; a manual choice has no LASTUPDATEDAT.
                let anchors = ["LASTUPDATEDAT", "LASTUPDATED", "PRICECOUNT"]
                func isAnchor(_ key: String) -> Bool { anchors.contains { $0.caseInsensitiveCompare(key) == .orderedSame } }
                guard let anchor = records[choices[target]].fields.first(where: { isAnchor($0.key) }),
                      let index = expected.items[item].partChoices[target].firstIndex(where: { isAnchor($0.key) }) else {
                    throw .refused("part choice \(target) has no LASTUPDATEDAT, LASTUPDATED or PRICECOUNT key to place PINNED before")
                }
                splices.append((anchor.start - 1..<anchor.start - 1, Array("|PINNED=True|PRIORITY=1".utf8)))
                expected.items[item].partChoices[target].insert(contentsOf: [ActiveBom.Property(key: "PINNED", value: "True"), ActiveBom.Property(key: "PRIORITY", value: "1")], at: index)
            }
        case let .removeManualSolution(item, target):
            let record = records[try choice(item, target)], kinds = matching(record, "PARTCHOICETYPE")
            guard kinds.count == 1 else { throw .refused("part choice \(target) has \(kinds.count) PARTCHOICETYPE keys: ambiguous") }
            let kind = text(kinds[0].value)
            guard kind == "MANUAL" else { throw .refused("only a manual solution can be removed; part choice \(target) is \(kind.isEmpty ? "untyped" : kind)") }
            splices.append((record.start..<record.next, []))
            expected.items[item].partChoices.remove(at: target)
        }
        var edited = bytes
        for splice in splices.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) { edited.replaceSubrange(splice.range, with: splice.bytes) }
        let result = BomDocText(originalData: Data(edited))
        // The reopen must equal the original with only this edit applied.
        guard ActiveBom(data: result.originalData) == expected else {
            throw .refused("the edited file does not read back with only this change (a key spelled in lower case, a part choice outside its item block, or a non-ASCII value in a UTF-8 file)")
        }
        return result
    }
}
