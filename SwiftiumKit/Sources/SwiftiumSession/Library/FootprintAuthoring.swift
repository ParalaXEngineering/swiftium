import Foundation
import SwiftiumModel

public enum FootprintAuthoring {
    public static func linkSTEP(contentsOf url: URL,placement: FootprintBodyPlacement = .init()) throws -> FootprintEdit {
        try placement.validate()
        let file = try FileHandle(forReadingFrom:url); defer { try? file.close() }
        let bytes = try file.read(upToCount:16*1024*1024+1) ?? Data()
        guard bytes.count <= 16*1024*1024 else { throw CommandError.invalidArgument("STEP file exceeds 16 MiB") }
        let value = FootprintSTEPBody(modelID:"{"+UUID().uuidString+"}",name:url.lastPathComponent,placement:placement,step:bytes)
        return .linkSTEP(value)
    }
}
