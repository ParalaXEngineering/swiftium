import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession

private let bomSetUsage = """
    Use bom set FILE [--currency ISO] [--production-quantity N] [--project PRJPCB] [--line N|DESIGNATOR \
    [--add-manual-solution manufacturer=..,mpn=..[,supplier=..][,sku=..][,description=..][,stock=N][,price=P]] \
    [--default-solution INDEX|none] [--remove-solution INDEX]] [--json]
    """

/// `bom set`: RA7/DF-41 BomDoc authoring through the canonical editing session (control lease, one transaction, safe save).
func bomSet(_ arguments: ArraySlice<String>) async throws {
    var rest = Array(arguments)
    guard !rest.isEmpty, !rest[0].hasPrefix("--") else { throw CommandError.invalidArgument(bomSetUsage) }
    let url = URL(filePath: rest.removeFirst())
    var edits: [BomDocEdit] = [], json = false, project: String?, line: String?
    // Item edits name a line; it resolves after parsing (a designator needs the project).
    var pending: [(line: String, edit: (Int) -> BomDocEdit)] = []
    while !rest.isEmpty {
        let option = rest.removeFirst()
        if option == "--json" { json = true; continue }
        guard ["--currency", "--production-quantity", "--project", "--line", "--add-manual-solution", "--default-solution", "--remove-solution"].contains(option) else {
            if option == "--custom" { throw CommandError.invalidArgument("--custom is refused: no native BomDoc holds a CUSTOMPARAMETERS value to copy the layout from") }
            throw CommandError.invalidArgument("bom set: \(option) is refused (not supported). \(bomSetUsage)")
        }
        guard !rest.isEmpty else { throw CommandError.invalidArgument("Missing value for \(option)") }
        let value = rest.removeFirst()
        func onLine(_ edit: @escaping (Int) -> BomDocEdit) throws {
            guard let line else { throw CommandError.invalidArgument("\(option) needs a --line before it") }
            pending.append((line, edit))
        }
        switch option {
        case "--currency": edits.append(.setCurrency(value))
        case "--production-quantity":
            guard let quantity = Int(value) else { throw CommandError.invalidArgument("--production-quantity needs an integer") }
            edits.append(.setProductionQuantity(quantity))
        case "--project": project = value
        case "--line": line = value
        case "--add-manual-solution":
            var fields: [String: String] = [:]
            for pair in value.split(separator: ",", omittingEmptySubsequences: false) {
                guard let equals = pair.firstIndex(of: "="), ["manufacturer", "mpn", "supplier", "sku", "description", "stock", "price"].contains(String(pair[..<equals])) else {
                    throw CommandError.invalidArgument("--add-manual-solution takes manufacturer=,mpn=,supplier=,sku=,description=,stock=,price= (no commas in values); got \(pair)")
                }
                fields[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
            }
            let priceText = fields["price"] ?? "0"
            // Decimal(string:) accepts a numeric prefix ("1.5x"), so the whole text is checked first.
            guard priceText.range(of: #"^(\d+\.?\d*|\.\d+)$"#, options: .regularExpression) != nil,
                  let price = Decimal(string: priceText, locale: Locale(identifier: "en_US_POSIX")), let stock = Int(fields["stock"] ?? "0") else {
                throw CommandError.invalidArgument("--add-manual-solution: price is a decimal number, stock an integer")
            }
            let solution = ManualSolution(manufacturer: fields["manufacturer"] ?? "", partNumber: fields["mpn"] ?? "", supplier: fields["supplier"] ?? "",
                                          supplierPartNumber: fields["sku"] ?? "", description: fields["description"] ?? "", availableQuantity: stock,
                                          priceBreaks: [.init(quantity: 1, price: price)])
            try onLine { .addManualSolution(item: $0, solution) }
        case "--default-solution":
            guard value == "none" || Int(value) != nil else { throw CommandError.invalidArgument("--default-solution needs a solution index or none") }
            try onLine { .setDefaultSolution(item: $0, choice: Int(value)) }
        default:
            guard let index = Int(value) else { throw CommandError.invalidArgument("--remove-solution needs a solution index") }
            try onLine { .removeManualSolution(item: $0, choice: index) }
        }
    }
    guard !edits.isEmpty || !pending.isEmpty else { throw CommandError.invalidArgument("No BomDoc edits supplied") }
    let editor = try await BomDocEditingSession.open(at: url)
    if !pending.isEmpty {
        var parts: VariantMatrix?
        if let project {
            let session = try await ProjectSession.open(URL(filePath: project))
            do {
                let compiled = try await session.compiled()
                parts = VariantMatrix(variants: session.projectVariants, compiled: compiled)
                await session.close()
            } catch { await session.close(); throw error }
        }
        let table = BomTable(bom: ActiveBom(data: await editor.current.document.originalData), parts: parts)
        for (name, edit) in pending {
            let matches = table.lines.filter { line in Int(name).map { line.number == $0 } ?? line.designators.contains(name) }
            guard matches.count == 1, let found = matches.first else {
                throw CommandError.invalidArgument(matches.isEmpty
                    ? "Unknown BOM line \(name)\(Int(name) == nil && project == nil ? " (a designator needs --project)" : "")"
                    : "BOM line \(name) is ambiguous")
            }
            guard !found.derived else { throw CommandError.invalidArgument("BOM line \(name) is derived from the design, not stored in the BomDoc") }
            edits.append(edit(found.id))
        }
    }
    let lease = try await editor.acquireControl(client: "bom set")
    do {
        _ = try await editor.apply(edits.map(BomDocCommand.init), base: await editor.current.token, label: "BomDoc", as: lease)
        try await editor.save(as: lease)
        try await editor.releaseControl(lease)
    } catch { try? await editor.releaseControl(lease); throw error }
    if json { print(try jsonLine(ActiveBom(data: await editor.current.document.originalData))) }
    else { print("Saved \(edits.count) BomDoc edit\(edits.count == 1 ? "" : "s") to \(url.path)") }
}
