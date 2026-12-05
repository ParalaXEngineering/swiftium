import SwiftiumEditor
import SwiftiumSession
import SwiftiumModel
import SwiftiumDerived
import Foundation
import Testing

@MainActor @Suite struct ParameterPresentationTests {
    @Test func criteriaLinksKeepMachineKeysWhileUsingHumanLabels() {
        var rules: [FindSimilar.Rule] = [.init("Parameter: ComponentLink1Description", value: "Datasheet"),
            .init("Parameter: ComponentLink1URL", mode: .same, value: "https://example.test/data.pdf")]
        let shown = SimilarCriteriaPresentation(rules)
        #expect(shown.rows.count == 1 && shown.rows.first?.id == 1)
        #expect(shown.rows.first?.name == "Datasheet" && shown.rows.first?.link?.target == "https://example.test/data.pdf")
        #expect(rules[1].key == "Parameter: ComponentLink1URL")
        #expect(SimilarCriteriaPresentation([.init("Parameter: Manufacturer Part Number", value: "ABC")]).rows.first?.name == "Manufacturer Part Number")
        rules[0].mode = .different
        #expect(SimilarCriteriaPresentation(rules).rows.map(\.name) == ["Link label", "Datasheet"])
        let supplier: [FindSimilar.Rule] = [.init("Parameter: Supplier 1", value: "Mouser"), .init("Parameter: Supplier Part Number 1", value: "595-X")]
        #expect(SimilarCriteriaPresentation(supplier).rows.map(\.name) == ["Supplier 1", "Mouser part number"])
    }

    @Test func numberedPairsUseDescriptionsAndCombineSupplierValuesInSourceOrder() {
        let source: [ObjectInfo.Field] = [.init("ComponentLink2URL", "https://example.test/brief.pdf"),
            .init("Supplier1 Part Number", "123-ABC"), .init("Value", "10k"), .init("Supplier1", "DigiKey"),
            .init("componentLINK2Description", "Product brief"), .init("Supplier Part Number 2", "XYZ"), .init("Supplier 2", "Mouser")]
        let shown = ParameterPresentation(source)
        #expect(shown.links.map(\.name) == ["Product brief"] && shown.links.first?.isPDF == true)
        #expect(shown.links.first?.target == "https://example.test/brief.pdf")
        #expect(shown.fields.map(\.name) == ["Supplier 1", "Value", "Supplier 2"])
        #expect(shown.fields.map(\.value) == ["DigiKey · 123-ABC", "10k", "Mouser · XYZ"])
        #expect(source.count == 7 && source[0].name == "ComponentLink2URL" && source[1].value == "123-ABC")
    }

    @Test func incompleteEmptyNullAndDuplicatePairsStayVisible() {
        let source: [ObjectInfo.Field] = [.init("Supplier1", "Only supplier"), .init("Supplier2 Part Number", "Only number"),
            .init("Supplier3", ""), .init("Supplier3 Part Number", "Number"), .init("ComponentLink1Description", "Only description"),
            .init("ComponentLink2URL", "https://example.test/only-url"), .init("ComponentLink3URL", "NULL"),
            .init("Supplier4", "First"), .init("Supplier4", "Second"), .init("Supplier4 Part Number", "Ambiguous")]
        let shown = ParameterPresentation(source)
        #expect(shown.fields == source.filter { $0.name != "ComponentLink2URL" })
        #expect(shown.links.map(\.name) == ["example.test"])
        #expect(shown.links.first?.target == "https://example.test/only-url")
        #expect(shown.fields.contains { $0.name == "Supplier3" && $0.value.isEmpty })
        #expect(shown.fields.contains { $0.name == "ComponentLink3URL" && $0.value == "NULL" })
    }

    @Test func pathsArePresentationOnlyAndSimilarNamedUserFieldsRemain() {
        let source: [ObjectInfo.Field] = [.init("[Library Path]", "/private/parts.SchLib"), .init("Footprint Path 2", "parts.PcbLib"),
            .init("SymbolPath", "relative.SchLib"), .init("Footprint Ref 2", "QFN"), .init("Thermal Path", "custom"), .init("Library Path Note", "keep")]
        let shown = ParameterPresentation(source)
        #expect(shown.fields.map(\.name) == ["Footprint Ref 2", "Thermal Path", "Library Path Note"])
        var info = ObjectInfo(kind: "Part", title: "U1", properties: [.init("Library path", "relative.SchLib"), .init("Comment", "Keep")], parameters: source)
        let before = info
        info = ParameterPresentation.applying(to: info)
        #expect(info.properties.map(\.name) == ["Comment"])
        #expect(before.parameters == source && before.properties.count == 2)
    }
    /// The catalog's `ValueDisplay` in every parameter list: min/max merged at the earlier place, units on values, `_` dropped, links short.
    @Test func valueDisplayMergesRangesAddsUnitsAndShortensLinks() {
        let source: [ObjectInfo.Field] = [.init("Voltage, V (max)", "16", hidden: true), .init("_Package_", "0402"), .init("Resistance, R", "4K7"),
            .init("Voltage, V (min)", "1", hidden: true), .init("Current, A (min)", "NULL"), .init("Current, A (max)", "2"), .init("Temperature, °C (min)", "-40"),
            .init("Datasheet", "https://www.example.test/docs/ar8035.pdf"), .init("Thumbnail", "file:///Library/parts/ar8035.png")]
        let shown = ParameterPresentation(source)
        #expect(shown.fields.map(\.name) == ["Voltage", "Package", "Resistance", "Current", "Temperature (min)"])
        #expect(shown.fields.map(\.value) == ["1 V ~ 16 V", "0402", "4.7 KΩ", "≤ 2 A", "-40 °C"])
        #expect(shown.fields[0].hidden)
        #expect(shown.links.map(ParameterPresentation.linkLabel) == ["example.test", "ar8035.png"])
        #expect(shown.links.first?.target == "https://www.example.test/docs/ar8035.pdf")
    }
    /// The records table pairs its columns by title (names only, empty values).
    @Test func componentLinkPairsAndSupplierPartsWorkOnTitles() {
        let titles = ["Value", "ComponentLink1Description", "ComponentLink1URL", "Supplier 1", "Supplier Part Number 1"].map { ObjectInfo.Field($0, "") }
        #expect(ParameterPresentation.componentLinkPairs(titles) == [2: 1])
        #expect(ParameterPresentation.supplierParts(titles) == [4: 3])
        let duplicated = titles + [ObjectInfo.Field("ComponentLink1URL", "")]
        #expect(ParameterPresentation.componentLinkPairs(duplicated).isEmpty)
        #expect(ParameterPresentation.componentLinkPairs(titles.dropLast(3).map { $0 }).isEmpty)
    }
}
