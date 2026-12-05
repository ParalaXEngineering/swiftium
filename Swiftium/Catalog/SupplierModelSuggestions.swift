import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Q11 (owner 2026-11-11: on by default where available, opt-out): supplier field mapping suggestions from Apple's on-device model (Foundation Models,
/// macOS 26 / iPadOS 26 with Apple Intelligence), installed into `CatalogViewModel.supplierSuggester`; since D4 (Component AI) also the value check
/// ("same fact written differently" or "different", `supplierValueChecker`) behind the same toggle; since add-component U5 also the table tie-break,
/// the series description template and Describe it (`tableSuggester`, `templateSuggester`, `describer`, the rules in `ComponentAssist` first). The targets stay macOS 15 / iPadOS 18: the framework
/// is weak-linked and the package never imports it (Windows port), so an older system and the Windows shell keep the name rule alone. On device only: the
/// request is the supplier's field names with one sample value each and the table's column names (a value check: the column names and the values to compare); nothing leaves the device, nothing goes to DigiKey or Mouser.
enum SupplierModelSuggestions {
    /// `EditorSettings.store` key of the Settings > Suppliers toggle; absent = on.
    static let key = "supplierModelSuggestions"
    static var enabled: Bool { EditorSettings.store.object(forKey: key) as? Bool ?? true }
    /// Why the model cannot run here, nil when it can (Settings shows the reason and disables the toggle).
    static var unavailable: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return nil
            case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings to get suggestions from the on-device model."
            case .unavailable(.modelNotReady): return "The on-device model is not ready yet (still downloading)."
            case .unavailable: return "This device has no on-device model."
            }
        }
        #endif
        return "Needs macOS 26 or iPadOS 26 with Apple Intelligence."
    }
    /// Installs the closure at launch. Availability and the toggle are read per call, so turning Apple Intelligence or the toggle on or off takes effect at once.
    @MainActor static func install() {
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, *) {
            CatalogViewModel.supplierSuggester = { fields, columns in await Model.suggest(fields, columns) }
            CatalogViewModel.supplierValueChecker = { rows in await Model.check(rows) }
            // Add-component U5 (plan 6): the table tie-break, the series description template and Describe it, same toggle and caps.
            CatalogViewModel.tableSuggester = { category, description, tables in await Model.table(category, description, tables) }
            CatalogViewModel.templateSuggester = { description, parameters in await Model.template(description, parameters) }
            CatalogViewModel.describer = { text, columns in await Model.describe(text, columns) }
        }
        #endif
    }

    #if canImport(FoundationModels)
    @available(macOS 26, iOS 26, *)
    enum Model {
        @Generable(description: "Which supplier field fills which database column.")
        struct Proposals {
            @Guide(description: "Pairs whose names mean the same thing, each database column at most once; nothing doubtful.")
            var mappings: [Mapping]
        }
        @Generable
        struct Mapping {
            @Guide(description: "A supplier field name exactly as listed.")
            var field: String
            @Guide(description: "A database column name exactly as listed.")
            var column: String
        }
        @Generable(description: "For each listed row, whether its values state the same fact.")
        struct Verdicts {
            @Guide(description: "One verdict per row id listed, in any order.")
            var verdicts: [Verdict]
        }
        @Generable
        struct Verdict {
            @Guide(description: "The row id exactly as listed.")
            var id: String
            @Guide(description: "True when all the values state the same fact, false when they are different facts.")
            var same: Bool
            @Guide(description: "At most one short sentence; say when a value is implausible for its column.")
            var reason: String
        }
        /// ponytail: about 4k tokens of context per session; 60 names a side and 40-character samples keep a wide table inside it, the rest is left to the rules.
        static let limit = 60, sampleLength = 40
        /// One guided-generation call; nil (the rules stand, the band says "rules only") when the model is off or unavailable, or on a guardrail,
        /// context or locale refusal; nothing to ask gives no proposal.
        static func suggest(_ fields: [(name: String, sample: String)], _ columns: [String]) async -> [String: String]? {
            guard enabled, unavailable == nil else { return nil }
            guard !fields.isEmpty, !columns.isEmpty else { return [:] }
            let session = LanguageModelSession(instructions: """
                You match the fields of an electronic part from a supplier to the columns of a parts database. Names rarely match exactly: abbreviations, \
                synonyms and word order differ (Vcc and Supply Voltage, Pkg and Package / Case, Mfr and Manufacturer). Propose only pairs that mean the \
                same thing, each database column at most once, and skip doubtful ones. A column named "Name, Unit" holds values in that unit \
                (Value, F holds capacitances in farads).
                """)
            let listed = fields.prefix(limit).map { "- \($0.name): \($0.sample.prefix(sampleLength))" }.joined(separator: "\n")
            let prompt = "Database columns:\n" + columns.prefix(limit).map { "- " + $0 }.joined(separator: "\n") + "\n\nSupplier fields (name: sample value):\n" + listed
            do {
                let answer = try await session.respond(to: prompt, generating: Proposals.self).content
                return Dictionary(answer.mappings.map { ($0.field, $0.column) }, uniquingKeysWith: { first, _ in first })
            } catch {
                return nil
            }
        }
        /// Check values: one guided-generation call over `rows` (at most `limit`, values cut to `sampleLength`); nil (the rules stand, no opinion shown) when the model is off,
        /// unavailable, there is nothing to ask, or the call fails (a guardrail, context or locale refusal included).
        static func check(_ rows: [(id: String, column: String, database: String?, values: [(supplier: String, value: String)])]) async -> [String: (same: Bool, reason: String)]? {
            guard enabled, unavailable == nil, !rows.isEmpty else { return nil }
            let session = LanguageModelSession(instructions: """
                You compare values of an electronic part from a parts database and from suppliers. For each row say whether the values state the same fact written \
                differently ("onsemi" and "ON Semiconductor", "10k" and "10 kΩ", "0603" and "0603 (1608 Metric)") or are different facts. Use the column name for \
                context. When a value is implausible for its column (a voltage in a package column), say so in the reason. Keep each reason to one short sentence.
                """)
            func cut(_ text: String) -> String { String(text.prefix(sampleLength)) }
            let listed = rows.prefix(limit).map { row in
                "- id \(row.id), column \(row.column)" + (row.database.map { ", database: " + cut($0) } ?? "")
                    + row.values.map { ", " + $0.supplier + ": " + cut($0.value) }.joined()
            }.joined(separator: "\n")
            do {
                let answer = try await session.respond(to: "Rows:\n" + listed, generating: Verdicts.self).content
                return Dictionary(answer.verdicts.map { ($0.id, (same: $0.same, reason: $0.reason)) }, uniquingKeysWith: { first, _ in first })
            } catch {
                return nil
            }
        }

        // MARK: Add component (U5)

        @Generable(description: "The database table an electronic part belongs in.")
        struct TableChoice {
            @Guide(description: "One table name exactly as listed.")
            var table: String
        }
        @Generable(description: "A description template for a series of parts.")
        struct Template {
            @Guide(description: "The description with each varying value replaced by {Parameter name}, the name exactly as listed.")
            var template: String
        }
        @Generable(description: "Values for the columns of a parts database, read from a short description.")
        struct Described {
            @Guide(description: "Only values the description states, each column at most once; nothing guessed.")
            var values: [ColumnValue]
        }
        @Generable
        struct ColumnValue {
            @Guide(description: "A database column name exactly as listed.")
            var column: String
            @Guide(description: "The value as written in the description.")
            var value: String
        }
        /// ponytail: a typed description or a seed's supplier description is short; 200 characters keep the prompt inside the context with 60 names.
        static let textLength = 200
        /// One guided call (rules first, U5): nil when the model is off or unavailable, or on a refusal; the caller keeps only a listed name.
        static func respond<Answer: Generable>(_ instructions: String, _ prompt: String, _ type: Answer.Type) async -> Answer? {
            guard enabled, unavailable == nil else { return nil }
            return try? await LanguageModelSession(instructions: instructions).respond(to: prompt, generating: type).content
        }
        /// The table tie-break: which of the tied tables the part belongs in.
        static func table(_ category: String, _ description: String, _ tables: [String]) async -> String? {
            guard !tables.isEmpty else { return nil }
            let prompt = "Supplier category: \(category.prefix(textLength))\nDescription: \(description.prefix(textLength))\n\nTables:\n"
                + tables.prefix(limit).map { "- " + $0 }.joined(separator: "\n")
            return await respond("You pick the table of an electronic parts database that a part belongs in, from its supplier category and description. Answer one listed table.",
                                 prompt, TableChoice.self)?.table
        }
        /// The series template: the seed's description with the varying values as placeholders.
        static func template(_ description: String, _ parameters: [(name: String, value: String)]) async -> String? {
            guard !parameters.isEmpty else { return nil }
            let prompt = "Description: \(description.prefix(textLength))\n\nVarying parameters (name: value of this part):\n"
                + parameters.prefix(limit).map { "- \($0.name): \($0.value.prefix(sampleLength))" }.joined(separator: "\n")
            return await respond("""
                You write a description template for a series of electronic parts. Rewrite the given description so that each value that varies across \
                the series is a placeholder {Parameter name}, using only the listed parameter names. Keep the rest of the description as it is.
                """, prompt, Template.self)?.template
        }
        /// Describe it: the typed text's values for the listed columns.
        static func describe(_ text: String, _ columns: [String]) async -> [String: String]? {
            guard !columns.isEmpty else { return [:] }
            let prompt = "Database columns:\n" + columns.prefix(limit).map { "- " + $0 }.joined(separator: "\n") + "\n\nDescription: \(text.prefix(textLength))"
            guard let answer = await respond("""
                You read a short description of an electronic part ("100nF 0402 X7R 16V 10%") and say which database column each stated value fills. \
                Use only the listed columns, each at most once, and only values the description states.
                """, prompt, Described.self) else { return nil }
            return Dictionary(answer.values.map { ($0.column, $0.value) }, uniquingKeysWith: { first, _ in first })
        }
    }
    #endif
}
