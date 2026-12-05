import Foundation
import SwiftiumModel
import SwiftiumZlib

/// Bounded in-memory ZIP for workbook parts; no archive path is extracted to disk.
struct WorkbookArchive {
    var parts: [String: Data]
    static let limit = 64 * 1024 * 1024
    init(parts: [String: Data]) { self.parts = parts }
    init(_ data: Data) throws {
        func invalid() -> CommandError { .invalidArgument("Invalid or unsupported Excel ZIP archive") }
        guard data.count >= 22, data.count <= Self.limit else { throw invalid() }
        func u16(_ n: Int) throws -> Int { guard n >= 0, n + 2 <= data.count else { throw invalid() }; return Int(data[n]) | Int(data[n+1]) << 8 }
        func u32(_ n: Int) throws -> Int { try u16(n) | u16(n+2) << 16 }
        guard let end = (max(0, data.count - 65_557)...data.count-22).reversed().first(where: { (try? u32($0)) == 0x06054b50 && (try? u16($0+20)) == data.count - $0 - 22 }) else { throw invalid() }
        guard try end + 22 + u16(end+20) == data.count, try u16(end+4) == 0, try u16(end+6) == 0,
              try u16(end+8) == u16(end+10) else { throw invalid() }
        let count = try u16(end+10), size = try u32(end+12), start = try u32(end+16)
        guard count > 0, count <= 2048, start + size == end else { throw invalid() }
        var parts: [String: Data] = [:], cursor = start, total = 0
        var spans: [Range<Int>] = []
        for _ in 0..<count {
            guard try u32(cursor) == 0x02014b50 else { throw invalid() }
            let flags = try u16(cursor+8), method = try u16(cursor+10), crc = try u32(cursor+16)
            let compressed = try u32(cursor+20), length = try u32(cursor+24), nameLength = try u16(cursor+28)
            let extra = try u16(cursor+30), comment = try u16(cursor+32), local = try u32(cursor+42)
            guard flags & ~0x0808 == 0, method == 0 || method == 8, try u16(cursor+34) == 0,
                  length < Self.limit, total + length <= Self.limit, compressed <= Self.limit,
                  cursor+46+nameLength+extra+comment <= end, nameLength > 0 else { throw invalid() }
            let nameBytes = data[(cursor+46)..<(cursor+46+nameLength)]
            guard let name = String(data: nameBytes, encoding: .utf8), !name.hasPrefix("/"), !name.contains("\\"), !name.contains(":"),
                  !name.split(separator: "/").contains(".."), parts[name] == nil, !name.contains("\0") else { throw invalid() }
            guard try u32(local) == 0x04034b50, try u16(local+6) == flags, try u16(local+8) == method, try u16(local+26) == nameLength else { throw invalid() }
            let offset = try local + 30 + nameLength + u16(local+28)
            guard local >= 0, offset + compressed <= start,
                  data[(local+30)..<(local+30+nameLength)] == nameBytes,
                  !spans.contains(where: { $0.overlaps(local..<(offset+compressed)) }) else { throw invalid() }
            if flags & 8 == 0 {
                guard try u32(local+14) == crc, try u32(local+18) == compressed, try u32(local+22) == length else { throw invalid() }
            }
            var entryEnd = offset + compressed
            if flags & 8 != 0 {
                if try u32(entryEnd) == 0x08074b50 { entryEnd += 4 }
                guard entryEnd + 12 <= start, try u32(entryEnd) == crc, try u32(entryEnd+4) == compressed, try u32(entryEnd+8) == length else { throw invalid() }
                entryEnd += 12
            }
            guard !spans.contains(where: { $0.overlaps(local..<entryEnd) }) else { throw invalid() }
            spans.append(local..<entryEnd)
            let input = Data(data[offset..<(offset+compressed)])
            let bytes: Data
            if method == 0 { guard length == compressed else { throw invalid() }; bytes = input }
            else {
                var output = Data(count: max(1, length))
                let result = output.withUnsafeMutableBytes { out in input.withUnsafeBytes { source in
                    swiftium_inflate_raw(source.bindMemory(to: UInt8.self).baseAddress, input.count, out.bindMemory(to: UInt8.self).baseAddress, length)
                } }
                guard result == 0 else { throw invalid() }; bytes = output.prefix(length)
            }
            guard Self.crc(bytes) == UInt32(crc) else { throw invalid() }
            parts[name] = bytes; total += length; cursor += 46+nameLength+extra+comment
        }
        guard cursor == end, parts["[Content_Types].xml"] != nil, parts["xl/workbook.xml"] != nil else { throw invalid() }
        self.parts = parts
    }
    static func crc(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { UInt32(swiftium_crc32($0.bindMemory(to: UInt8.self).baseAddress, data.count)) }
    }
    func data() throws -> Data {
        guard parts.count <= 2048, parts.values.reduce(0, { $0 + $1.count }) <= Self.limit else { throw CommandError.invalidArgument("Excel workbook exceeds 64 MB limit") }
        var result = Data(), central = Data()
        func append(_ value: Int, _ bytes: Int, to data: inout Data) { for i in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (i*8))) } }
        for name in parts.keys.sorted() {
            let bytes = parts[name]!, filename = Data(name.utf8), crc = Int(Self.crc(bytes)), offset = result.count
            guard filename.count < 65_536 else { throw CommandError.invalidArgument("Excel member name too long") }
            for (value, width) in [(0x04034b50,4),(20,2),(0x800,2),(0,2),(0,2),(33,2),(crc,4),(bytes.count,4),(bytes.count,4),(filename.count,2),(0,2)] { append(value,width,to:&result) }
            result += filename; result += bytes
            for (value, width) in [(0x02014b50,4),(20,2),(20,2),(0x800,2),(0,2),(0,2),(33,2),(crc,4),(bytes.count,4),(bytes.count,4),(filename.count,2),(0,2),(0,2),(0,2),(0,2),(0,4),(offset,4)] { append(value,width,to:&central) }
            central += filename
        }
        let offset = result.count; result += central
        for (value, width) in [(0x06054b50,4),(0,2),(0,2),(parts.count,2),(parts.count,2),(central.count,4),(offset,4),(0,2)] { append(value,width,to:&result) }
        return result
    }
}
