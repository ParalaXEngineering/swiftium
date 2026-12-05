import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
@testable import SwiftiumDerived

private func frameDocument(_ settings: String = "", records: String = "") throws -> SchematicDocument {
    try SchematicDocument(data:Data("""
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31\(settings)|SHEETSTYLE=0|BORDERON=T|TITLEBLOCKON=T|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial|SYSTEMFONT=1
    |RECORD=41|NAME=Title|TEXT=Fixture board|ISHIDDEN=T
    |RECORD=41|NAME=Revision|TEXT=B|ISHIDDEN=T
    \(records)
    """.utf8))
}

private func strings(_ scene: SemanticScene) -> [String] {
    scene.objects.compactMap { if case .text(let t) = $0.geometry { t.text } else { nil } }
}

@Test func builtInTitleBlocksIncludeValuesAndFrameWithoutSourceMutation() throws {
    for style in 0...1 {
        let document = try frameDocument("|DOCUMENTBORDERSTYLE=\(style)")
        let original = document.originalData
        let scene = SchematicSceneBuilder.build(document.schematic, sourceName:"fixture.SchDoc")
        let text = strings(scene)
        #expect(text.contains("Fixture board")); #expect(text.contains("B")); #expect(text.contains("A4"))
        #expect(!scene.issues.contains { $0.message.contains("title block and reference zones unsupported") })
        #expect(scene.objects.contains { object in
            if case let .track(a,b,_) = object.geometry {
                // Observed independent standard/ANSI upper border landmarks in ticks.
                return min(a.x,b.x) == (style == 0 ? 78000000 : 50500000) &&
                    max(a.x,b.x) == 113000000 && a.y == (style == 0 ? 10000000 : 19500000) && b.y == a.y
            }
            return false
        })
        #expect(try document.preservingData() == original)
    }
}

@Test func titleBlockAndZonesRespectFlagsAndBoundCounts() throws {
    let hidden = try frameDocument("|TITLEBLOCKON=F|REFERENCEZONESON=T")
    let scene = SchematicSceneBuilder.build(hidden.schematic)
    #expect(strings(scene).isEmpty)
    #expect(scene.objects.count == 5) // background plus four outer edges
    let excessive = try frameDocument("|USECUSTOMSHEET=T|CUSTOMX=1150|CUSTOMY=760|CUSTOMXZONES=999999999999|CUSTOMYZONES=4")
    let result = SchematicSceneBuilder.build(excessive.schematic)
    #expect(result.issues.contains { $0.message.contains("reference-zone count") })
    #expect(result.objects.count < 100)
}

@Test func templateParametersRespectOwnerScopeAndProjectFallback() throws {
    let document = try frameDocument(records:"""
    |RECORD=39
    |RECORD=4|OWNERINDEX=3|TEXT==Title
    |RECORD=41|NAME=Engineer|TEXT=*|ISHIDDEN=T
    |RECORD=4|OWNERINDEX=3|TEXT==Engineer
    |RECORD=4|OWNERINDEX=3|TEXT==Unresolved
    |RECORD=41|NAME=CurrentDate|TEXT=*|ISHIDDEN=T
    |RECORD=4|OWNERINDEX=3|TEXT==CurrentDate
    |RECORD=4|OWNERINDEX=3|TEXT==VariantName
    """)
    let scene = SchematicSceneBuilder.build(document.schematic,
        text:TextResolver(projectParameters:["title":"Project title", "ENGINEER":"Ada"]))
    let values = strings(scene)
    #expect(values.contains("Fixture board")); #expect(!values.contains("Project title"))
    #expect(values.contains("Ada")); #expect(!values.contains("=Unresolved"))
    #expect(scene.issues.filter { $0.message.contains("Unresolved parameter") }.count == 0)
    #expect(values.contains(Date.now.formatted(date:.numeric,time:.omitted)) && !values.contains("*"))
    #expect(values.contains("[No Variations]"))
    let variant = SchematicSceneBuilder.build(document.schematic,variant:.init(name:"Production",notFittedUniqueIDs:[]))
    #expect(strings(variant).contains("Production") && !strings(variant).contains("[No Variations]"))
}

@Test func projectParametersUseOnlyNumberedSections() throws {
    let project = try ProjectDocument(data:Data("""
    [Design]
    [Parameter1]
    Name=Title
    Value=Project title
    [ParameterSet]
    Name=Ignored
    Value=Wrong
    """.utf8))
    #expect(project.parameters == ["TITLE":"Project title"])
}
