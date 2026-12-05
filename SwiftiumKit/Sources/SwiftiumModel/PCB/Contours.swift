// Outline storage for regions and bodies (Architecture 3.2, 3.3).

/// A coordinate in ticks with an exact fractional remainder: Altium stores region and
/// hole outlines as `float64`. The value is
/// `whole + fraction / 2^64`; moves and comparisons use both parts.
public struct FractionalCoord: Hashable, Comparable, Sendable {
    /// The value times 2^64: the high 64 bits are the whole tick, the low 64 the remainder.
    public var fixed: Int128

    @inlinable public init(_ ticks: Int64) { fixed = Int128(ticks) << 64 }

    /// Nil when `ticks` is not finite, out of `Int64` range, or has bits below 2^-64
    /// (only non-zero values smaller than 2^-12 ticks); the caller keeps the bytes instead.
    @inlinable public init?(exactly ticks: Double) {
        if let whole = Int64(exactly: ticks) {  // fast path: most outline points are whole ticks
            fixed = Int128(whole) << 64
            return
        }
        guard let fixed = Int128(exactly: ticks * 0x1p64), Int64(exactly: fixed >> 64) != nil else { return nil }
        self.fixed = fixed
    }

    /// The whole ticks, rounded down.
    public var whole: Int64 { Int64(fixed >> 64) }
    /// The remainder in units of 2^-64 ticks, in [0, 1).
    public var fraction: UInt64 { UInt64(truncatingIfNeeded: fixed) }
    /// Exact for every value made by `init?(exactly:)`.
    public var doubleValue: Double { Double(fixed) * 0x1p-64 }

    public static func < (a: Self, b: Self) -> Bool { a.fixed < b.fixed }
}

public struct ContourPoint: Hashable, Sendable {
    public var x: FractionalCoord
    public var y: FractionalCoord

    @inlinable public init(x: FractionalCoord, y: FractionalCoord) {
        self.x = x
        self.y = y
    }

    public init(x: Int64, y: Int64) {
        self.init(x: FractionalCoord(x), y: FractionalCoord(y))
    }
}

/// One vertex of an outline that can hold arcs (
///), as stored. Which edge an arc vertex bends depends on the
/// record kind; see the field that points to the outline.
public struct ShapeVertex: Hashable, Sendable {
    public var x, y: Int64
    public var isArc: Bool
    /// Arc centre and radius, meaningful when `isArc`.
    public var centerX, centerY, radius: Int64
    /// Degrees counter-clockwise from +X, as stored.
    public var startAngle, endAngle: Double

    @inlinable public init(
        x: Int64, y: Int64, isArc: Bool = false, centerX: Int64 = 0, centerY: Int64 = 0, radius: Int64 = 0,
        startAngle: Double = 0, endAngle: Double = 0
    ) {
        self.x = x
        self.y = y
        self.isArc = isArc
        self.centerX = centerX
        self.centerY = centerY
        self.radius = radius
        self.startAngle = startAngle
        self.endAngle = endAngle
    }
}

/// Plain outline points of regions, holes and bodies.
public typealias ContourPool = PointPool<ContourPoint>
/// Outlines with arc vertices: shape-based regions and polygons.
public typealias ShapeOutlinePool = PointPool<ShapeVertex>

/// Where one contour lies in a pool. Outside the generic pool so its column is specialized.
struct ContourSpan: Equatable, Sendable {
    var chunk: UInt32
    var start: UInt32
    var count: UInt32
}

/// The document's outline points, in chunks (Architecture 3.3). A contour never crosses a
/// chunk, so reading one is a slice of a shared buffer. Appending copies at most the last
/// chunk; replaced outlines stay as garbage until a compaction.
// ponytail: no compaction yet; add it when edited pours grow the pool noticeably.
public struct PointPool<Point: Hashable & Sendable>: Sendable {
    public static var chunkSize: Int { 4096 }

    /// Point chunks; published versions share these buffers read-only.
    public var chunks: [ContiguousArray<Point>] { storage }
    @usableFromInline var storage: [ContiguousArray<Point>] = []
    private var spans = Column<ContourSpan>()

    public init() {}

    /// Number of contours.
    public var count: Int { spans.count }

    /// Whether both pools hold the same chunk and span buffers (an unedited copy), compared by identity, not point by point.
    /// Compare while both are alive; false does not mean the points differ.
    public func sharesStorage(with other: Self) -> Bool {
        func same<T>(_ a: ContiguousArray<T>, _ b: ContiguousArray<T>) -> Bool {
            a.count == b.count && a.withUnsafeBufferPointer { x in b.withUnsafeBufferPointer { x.baseAddress == $0.baseAddress } }
        }
        return storage.count == other.storage.count && spans.count == other.spans.count && zip(storage, other.storage).allSatisfy(same)
            && spans.pages.indices.allSatisfy { spans.sharesPage($0, with: other.spans) }
    }

    /// Whether every contour both pools hold reads the same points in each (one is the other with contours appended: an edit's
    /// pool and its undo), shared chunks and span pages by identity, the others by value. Rows of either version naming a contour
    /// below the shorter count then read the same points. ponytail: an unshared chunk or page compares by value (a reparse reads
    /// the whole pool); the edited pools share all but their last.
    public func sharesPrefix(with other: Self) -> Bool {
        let n = min(spans.count, other.spans.count), size = Column<ContourSpan>.pageSize
        for p in 0..<(n + size - 1) / size where !spans.sharesPage(p, with: other.spans) {
            for i in p * size..<min(n, (p + 1) * size) where spans[i] != other.spans[i] { return false }
        }
        for c in 0..<min(storage.count, other.storage.count) {
            let a = storage[c], b = other.storage[c], m = min(a.count, b.count)
            let same = a.withUnsafeBufferPointer { x in b.withUnsafeBufferPointer { x.baseAddress == $0.baseAddress } }
            if !same, a[..<m] != b[..<m] { return false }
        }
        return true
    }

    /// Whether both pools hold the same spans and points (a reparse of the same pool), by identity first, else by value.
    /// False does not mean a contour differs: an edited pool appends entries, and rows may still hold equal points.
    public func sameContent(as other: Self) -> Bool {
        sharesStorage(with: other) || (spans == other.spans && storage == other.storage)
    }

    /// Adds one closed contour (first point not repeated) and returns its index. Inlinable so
    /// importers get it specialized for their point type.
    @inlinable
    public mutating func append(_ points: some Collection<Point>) -> UInt32 {
        let n = points.count
        if storage.isEmpty || (storage[storage.count - 1].count + n > Self.chunkSize && !storage[storage.count - 1].isEmpty) {
            storage.append([])
            // The first chunk grows from empty like a column's first page (`Column.store`): a footprint holds a few contours.
            if storage.count > 1 { storage[storage.count - 1].reserveCapacity(max(Self.chunkSize, n)) }
        }
        let chunk = storage.count - 1
        if chunk == 0, storage[0].count + n > storage[0].capacity {
            storage[0].reserveCapacity(max(storage[0].count + n, min(Self.chunkSize, 2 * storage[0].capacity)))
        }
        let start = storage[chunk].count
        storage[chunk].append(contentsOf: points)
        return addSpan(chunk: chunk, start: start, count: n)
    }

    @usableFromInline
    mutating func addSpan(chunk: Int, start: Int, count: Int) -> UInt32 {
        let index = spans.count
        spans.store(ContourSpan(chunk: UInt32(chunk), start: UInt32(start), count: UInt32(count)), at: index)
        return UInt32(index)
    }

    /// Adds an outline and its holes; the range's first contour is the outline.
    public mutating func append(outline: some Collection<Point>, holes: [[Point]] = []) -> Range<UInt32> {
        let first = append(outline)
        for hole in holes { _ = append(hole) }
        return first..<first + 1 + UInt32(holes.count)
    }

    /// Appends every contour of `other`, sharing its chunks, and returns the index here of
    /// its first contour (other's contour `i` becomes `offset + i`).
    public mutating func append(contentsOf other: Self) -> UInt32 {
        let offset = UInt32(spans.count), chunkOffset = UInt32(storage.count)
        storage += other.storage
        for i in 0..<other.spans.count {
            var span = other.spans[i]
            span.chunk += chunkOffset
            spans.store(span, at: spans.count)
        }
        return offset
    }

    /// The points of one contour, without copying.
    public subscript(contour: UInt32) -> ArraySlice<Point> {
        let span = spans[Int(contour)]
        return chunks[Int(span.chunk)][Int(span.start)..<Int(span.start + span.count)]
    }
}
