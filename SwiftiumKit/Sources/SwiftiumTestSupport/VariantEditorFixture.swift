import Foundation

/// Generated native records shared by variant selection and project refresh regressions.
public func writeVariantEditorFixture(in folder: URL, count: Int = 1) throws -> Data {
    let url = folder.appending(path: "P.PrjPcb"), sheet = folder.appending(path: "A.SchDoc")
    var records = ["|RECORD=31"]
    for n in 1...count {
        let owner = records.count, x = 100 * n
        records += ["|RECORD=1|UNIQUEID=PART\(String(format: "%04d", n))|LIBREFERENCE=R|LOCATION.X=\(x)|LOCATION.Y=100",
                    "|RECORD=34|OWNERINDEX=\(owner)|TEXT=R\(n)|LOCATION.X=\(x)|LOCATION.Y=100",
                    "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=10k|LOCATION.X=\(x)|LOCATION.Y=200"]
    }
    records.append("|RECORD=4|TEXT==VariantName|LOCATION.X=100|LOCATION.Y=300")
    try schematicFixture(records).write(to: sheet)
    let bytes = Data("""
        [Design]
        [Document1]
        DocumentPath=A.SchDoc
        [ProjectVariant1]
        Description=Lite
        VariationCount=\(count)
        \((1...count).map { "Variation\($0)=Designator=R\($0)|UniqueId=\\PART\(String(format: "%04d", $0))|Kind=1" }.joined(separator: "\n"))
        [ProjectVariant2]
        Description=Full
        VariationCount=0
        """.utf8)
    try bytes.write(to: url)
    return bytes
}
