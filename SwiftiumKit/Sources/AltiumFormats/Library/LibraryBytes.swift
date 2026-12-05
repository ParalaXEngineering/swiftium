import Foundation
import AltiumContainer
import SwiftiumZlib

public enum LibraryError: Error, Sendable { case malformed(String), missingItem(String), ambiguousItem(String), unsupported(String), inflatedSizeLimit }

struct LibraryCursor {
    let data: Data
    var offset = 0
    init(_ data: Data) { self.data = Data(data) }
    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= data.count - offset else { throw LibraryError.malformed("Length exceeds stream at \(offset)") }
        defer { offset += count }; return Data(data[offset..<offset+count])
    }
    mutating func u8() throws -> UInt8 { try take(1)[0] }
    mutating func u32() throws -> UInt32 { try take(4).withUnsafeBytes { $0.loadUnaligned(as:UInt32.self).littleEndian } }
    mutating func i16() throws -> Int16 { try take(2).withUnsafeBytes { $0.loadUnaligned(as:Int16.self).littleEndian } }
    mutating func pstring() throws -> String { try Self.ansi(take(Int(u8()))) }
    /// `utf8`: valid UTF-8 first, then the code page (IntLib text).
    mutating func nameBlock(utf8: Bool = false) throws -> String {
        let length = Int(try u32()), byteCount = Int(try u8())
        guard length == byteCount + 1 else { throw LibraryError.malformed("Invalid Pascal string block") }
        let bytes = try take(byteCount)
        return (utf8 ? String(data: bytes, encoding: .utf8) : nil) ?? Self.ansi(bytes)
    }
    mutating func propblock() throws -> (flag:UInt8, payload:Data, range:Range<Int>) {
        let start = offset, word = try u32(), count = Int(word & 0xFFFFFF)
        return (UInt8(word >> 24), try take(count), start..<offset)
    }
    mutating func end() throws { guard offset == data.count else { throw LibraryError.malformed("Trailing stream bytes at \(offset)") } }
    static func ansi(_ data:Data) -> String { data.withUnsafeBytes { $0.string(0..<$0.count) } }
}

func libraryStream(_ file:CompoundFile,_ path:String) throws -> Data {
    guard let stream = file.stream(path) else { throw LibraryError.malformed("Missing stream \(path)") }
    guard stream.problem == nil else { throw LibraryError.malformed("Damaged stream \(path)") }
    return Data(file.bytes(of:stream))
}
func libraryProperties(_ data:Data) throws -> [String:String] {
    var cursor = LibraryCursor(data); let block = try cursor.propblock()
    guard block.flag == 0 else { throw LibraryError.malformed("Expected text property block") }
    try cursor.end(); return SchematicDocument.properties(block.payload)
}
func libraryStorageName(_ name:String) -> String {
    let cleaned = name.map { "<>:\"/\\|?!*".contains($0) || $0.asciiValue.map({$0 < 32}) == true ? "_" : String($0) }.joined()
    return String(decoding:Array(cleaned.utf16.prefix(31)),as:UTF16.self)
}
/// Storages grouped by case-folded name, same equivalence as `caseInsensitiveCompare`; keeps storage order per group.
func libraryStorageIndex(_ storages:[String]) -> [String:[String]] {
    Dictionary(grouping:storages){ $0.folding(options:.caseInsensitive,locale:nil) }
}
func libraryStorageMatches(_ index:[String:[String]], _ key:String) -> [String] { index[key.folding(options:.caseInsensitive,locale:nil)] ?? [] }
/// Bounded system-zlib inflation, no disk extraction or source-path interpretation.
public enum LibraryCompression {
    public static func inflate(_ data:Data, maximumBytes:Int = 256*1024*1024) throws -> Data {
        guard maximumBytes > 0, maximumBytes <= 256*1024*1024, data.count <= Int(UInt32.max) else { throw LibraryError.inflatedSizeLimit }
        var capacity = min(maximumBytes, max(1024,data.count))
        while true {
            var output = Data(count:capacity), count = capacity
            let result = data.withUnsafeBytes { input in output.withUnsafeMutableBytes { dest in
                swiftium_inflate(input.bindMemory(to:UInt8.self).baseAddress,input.count,dest.bindMemory(to:UInt8.self).baseAddress,&count)
            } }
            if result == 1 { output.count = count; return output }
            guard result == -5, capacity < maximumBytes else {
                if result == -5 { throw LibraryError.inflatedSizeLimit }
                throw LibraryError.malformed("Invalid zlib stream (\(result))")
            }
            capacity = min(maximumBytes,capacity*2)
        }
    }
    public static func envelope(_ data:Data, maximumBytes:Int = 256*1024*1024) throws -> Data {
        guard maximumBytes > 0, maximumBytes <= 256*1024*1024 else { throw LibraryError.inflatedSizeLimit }
        guard let flag = data.first else { throw LibraryError.malformed("Empty compressed envelope") }
        switch flag {
        case 0: guard data.count-1 <= maximumBytes else { throw LibraryError.inflatedSizeLimit }; return Data(data.dropFirst())
        case 2: return try inflate(Data(data.dropFirst()),maximumBytes:maximumBytes)
        default: throw LibraryError.unsupported("Envelope flag \(flag)")
        }
    }
}
