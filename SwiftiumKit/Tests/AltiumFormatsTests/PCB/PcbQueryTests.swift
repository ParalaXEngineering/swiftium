import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Suite struct PcbQueryTests {
    private func tree(_ text: String) -> String? { PcbQuery.parse(text).root?.description }

    /// Pascal precedence: Not > And > Or > comparisons > `&&`/`||`, left-associative.
    @Test func precedenceAndAssociativity() {
        #expect(tree("A or B and not C") == "(or A (and B (not C)))")
        #expect(tree("IsTrack And Width <= 0.3") == "(<= (and IsTrack Width) 0.3)")
        #expect(tree("IsTrack and(Width<=0.3)") == "(and IsTrack (<= Width 0.3))")
        #expect(tree("A || B && C") == "(&& (|| A B) C)")
        #expect(tree("A = 1 && B like 'x*'") == "(&& (= A 1) (like B 'x*'))")
        // Like binds tighter than Or/And/Not.
        #expect(tree("InNet('gnd') Or Name Like 'G*'") == "(or InNet('gnd') (like Name 'G*'))")
        #expect(tree("Not Name Like 'G*' And IsPad") == "(and (not (like Name 'G*')) IsPad)")
        #expect(tree("1 - 2 - 3 * 4 ^ 2") == "(- (- 1 2) (^ (* 3 4) 2))")
        #expect(tree("-2e-9 + .5") == "(+ (- 2e-09) 0.5)")
        #expect(tree("Width Between 1 And 2 && IsPad") == "(&& (between Width 1 2) IsPad)")
        #expect(tree("not(InNet('A')) xor True") == "(xor (not InNet('A')) true)")
        let group = PcbQuery.parse("(A)").root
        guard case .group(let inner) = group?.kind else { Issue.record("not a group"); return }
        #expect(group?.range == 0..<3 && inner.range == 1..<2 && inner.kind == .identifier(name: "A"))
    }

    /// Words match without regard to case while the original spelling is kept; aliases and MidLayer families resolve.
    @Test func caseAndAliasResolution() throws {
        let query = PcbQuery.parse("isvia AND NOT incomponent('U1')")
        #expect(query.diagnostics.isEmpty)
        #expect(query.tokens.map(\.text) == ["isvia", "AND", "NOT", "incomponent", "(", "'U1'", ")"])
        #expect(query.root?.description == "(and isvia (not incomponent('U1')))")
        #expect(PcbQuery.keyword(named: "ISVIA")?.name == "IsVia")
        #expect(PcbQuery.keyword(named: "w")?.name == "Width")
        #expect(PcbQuery.keyword(named: "hole")?.name == "HoleDiameter")
        #expect(PcbQuery.keyword(named: "InRegion")?.name == "InRegionAbsolute")
        #expect(PcbQuery.keyword(named: "padxsize_midlayer30")?.name == "PadXSize_MidLayerN")
        #expect(PcbQuery.keyword(named: "PadXSize_MidLayer31") == nil)
        #expect(try #require(PcbQuery.keyword(named: "InNet")).wildcards)
    }

    @Test func sourceRangesAndAdjacency() {
        let text = "InComponent('A')or not(IsPad)", query = PcbQuery.parse(text)
        #expect(query.diagnostics.isEmpty)
        #expect(query.tokens.map(\.text) == ["InComponent", "(", "'A'", ")", "or", "not", "(", "IsPad", ")"])
        #expect(query.tokens[4].range == 16..<18)
        guard case .binary(.or, let lhs, let rhs) = query.root?.kind else { Issue.record("not an Or"); return }
        #expect(query.text(in: lhs.range) == "InComponent('A')" && query.text(in: rhs.range) == "not(IsPad)")
        // UTF-16 offsets past a non-BMP character inside a string.
        let wide = PcbQuery.parse("InNet('a𝄞b')and IsPad")
        #expect(wide.diagnostics.isEmpty && wide.tokens[4].range == 13..<16 && wide.text(in: wide.tokens[2].range) == "'a𝄞b'")
    }

    @Test func diagnostics() {
        let unknown = PcbQuery.parse("(InPolygon)and(InNet(GND)or Frob)")
        #expect(unknown.root != nil)
        #expect(unknown.diagnostics.map(\.kind) == [.unknownKeyword, .unknownKeyword])
        #expect(unknown.diagnostics.map { unknown.text(in: $0.range) } == ["GND", "Frob"])
        for bad in ["", "InNet('A'", "InNet('A') and", "A B", "10mil", "Width & 3", "InNet('x", "Width Between 1 Or 2", "1e999", "1.", "1.e2"] {
            let query = PcbQuery.parse(bad)
            #expect(query.root == nil && query.diagnostics.count == 1 && query.diagnostics[0].kind == .syntax, "\(bad)")
        }
    }

    @Test func literalsAndTerms() {
        #expect(PcbQuery.literal("USB D+") == "'USB D+'")
        #expect(PcbQuery.literal("Driver's Net") == nil)
        let query = PcbQuery.parse("InDiffPair('USB') and OnLayer('L1')"), terms = query.terms()
        #expect(terms.map { query.text(in: $0.range) } == ["InDiffPair('USB')", "OnLayer('L1')"])
        #expect(terms.map(\.joiner) == [.and, nil])
        #expect(query.replacing(terms[1].range, with: "(OnLayer('L1') or OnLayer('L4'))")
                == "InDiffPair('USB') and (OnLayer('L1') or OnLayer('L4'))")
        let mixed = PcbQuery.parse("A and B or C or (D or E)")
        #expect(mixed.terms().map { mixed.text(in: $0.range) } == ["A and B", "C", "(D or E)"])
        #expect(PcbQuery.parse("All").terms().map(\.joiner) == [nil])
        #expect(PcbQuery.parse("A or").terms().isEmpty)
    }

    /// Keep equal to the count the catalog generator prints: 571 PCB names plus 38 system functions.
    @Test func catalogueCount() {
        #expect(PcbQuery.keywords.count == 609)
        #expect(Set(PcbQuery.keywords.map { $0.name.lowercased() }).count == 609)
        #expect(PcbQuery.keywords.filter { $0.category == "System Functions" }.count == 38)
    }

    /// Unit suffixes are editor input: a suffixed number compared with a length keyword becomes AsMM/AsMils of
    /// that keyword; any other suffix stays an error with its own diagnostic.
    @Test func lengthSuffixesNormalizeToDocumentedConversions() {
        func n(_ t: String) -> String { PcbQuery.normalizingLengthSuffixes(t).text }
        #expect(n("HoleDiameter = 25mm") == "AsMM(HoleDiameter) = 25")
        #expect(n("IsVia and (Hole <= 0.3 MM)") == "IsVia and (AsMM(Hole) <= 0.3)")
        #expect(n("10mil < Width") == "10 < AsMils(Width)")
        #expect(n("Width > -1mil") == "AsMils(Width) > -1")
        #expect(n("Width Between 5mil And 8mil") == "AsMils(Width) Between 5 And 8")
        #expect(n("InNet('GND') and Width > 10") == "InNet('GND') and Width > 10")
        // A quoted length (Altium's `AsMils('5mil')`) is a string argument: it parses as is, never rewritten.
        for quoted in ["IsTrack And InNet('AMQ_A') And Width > AsMils('5mil')", "(Width < AsMM('0.5 mm')) and (Width Between AsMils('4') And AsMM('1mm'))"] {
            #expect(n(quoted) == quoted)
            #expect(PcbQuery.parse(quoted).diagnostics.map(\.message) == [])
        }
        #expect(PcbQuery.parse(n("(Width > 10mil) and (HoleDiameter = 0.3mm)")).diagnostics.isEmpty)
        for bad in ["Name = 25mm", "Width > 1mm + 1", "Width Between 5mil And 1mm", "Width Between 5mil And 1", "Width Between 5 And 1mil", "1mm = 2mm", "IsVia and 5mil"] {
            let r = PcbQuery.normalizingLengthSuffixes(bad)
            #expect(r.text == bad && r.diagnostic?.message.hasPrefix("Unit ") == true, "\(bad)")
        }
        #expect(PcbQuery.normalizingLengthSuffixes("Width > 10mil and (").diagnostic == nil)
        // The parser says what ending the term makes of a suffix, or why it cannot.
        #expect(PcbQuery.parse("HoleDiameter = 25mm").diagnostics.first?.message.hasSuffix("saves AsMM(HoleDiameter) = 25") == true)
        #expect(PcbQuery.parse("Name = 25mm").diagnostics.first?.message.hasPrefix("Unit mm needs a length keyword") == true)
        #expect(PcbQuery.parse("Width = 25mmm").diagnostics.first?.message == "Unexpected mmm")
    }

    /// The parser resumes after the next And/Or joiner: every failing term is reported, the first error stays first.
    @Test func parserRecoversAtJoiners() {
        #expect(PcbQuery.parse("Width > and Hole >").diagnostics.count == 2)
        #expect(PcbQuery.parse("A = = B and C = = D or E").diagnostics.filter { $0.kind == .syntax }.count == 2)
        #expect(PcbQuery.parse("(Width > 1) or Hole >").diagnostics.count == 1)
        #expect(PcbQuery.parse("Width > 1 and IsVia").diagnostics.isEmpty)
        #expect(PcbQuery.parse("Width > and Hole >").diagnostics.first?.range == 8..<11)
        // A grouped term recovers in context: the closing ) is not an extra error.
        let grouped = PcbQuery.parse("(Width > and IsVia) or Hole >")
        #expect(grouped.diagnostics.map(\.range) == [9..<12, 29..<29] && grouped.root == nil)
        // A lexical error keeps its place as the first diagnostic and a later syntax error is still listed.
        let mixed = PcbQuery.parse("Width @ 1 and Hole >")
        #expect(mixed.diagnostics.map(\.range) == [6..<7, 20..<20] && mixed.root == nil)
    }

    /// Every scope of every corpus PcbDoc parses with no syntax diagnostic; unknown keywords are counted and printed.
    @Test func corpusScopesParse() async throws {
        let files = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" }
        var boards = 0, scopes = 0, distinct: Set<String> = [], unknown: [String: Int] = [:]
        for url in files {
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            // A binary (CFB) board that no longer decodes must fail, not drop out of coverage; ASCII saves are skipped.
            guard data.starts(with: [0xD0, 0xCF, 0x11, 0xE0]) else { continue }
            let d = try await PcbDocument(data: data)
            guard !d.board.rules.rules.isEmpty else { continue }
            boards += 1
            for rule in d.board.rules.rules {
                for text in [rule.scope1, rule.scope2] {
                    scopes += 1
                    guard distinct.insert(text).inserted else { continue }
                    let query = PcbQuery.parse(text)
                    #expect(query.root != nil && !query.diagnostics.contains { $0.kind == .syntax }, "\(url.lastPathComponent): \(text)")
                    for d in query.diagnostics where d.kind == .unknownKeyword { unknown[query.text(in: d.range), default: 0] += 1 }
                }
            }
        }
        guard boards > 0 else { try Test.cancel("no PcbDoc with rules under \(Corpus.root.path)") }
        print("corpus scopes: \(boards) PcbDocs, \(scopes) scopes, \(distinct.count) distinct; unknown keywords: \(unknown.sorted { $0.key < $1.key })")
    }
}
