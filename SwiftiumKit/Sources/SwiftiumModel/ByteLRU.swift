import Foundation

/// A cache bounded by the bytes its values hold (the caller states each value's size): inserting past the limit drops the
/// least recently used values first. Used for decoded scene images, project sheet scenes and Net Probe tile images.
/// ponytail: eviction scans for the oldest entry (O(n)); these caches hold tens to hundreds of entries.
public struct ByteLRU<Key: Hashable, Value> {
    public let limit: Int
    /// Bytes of the values held; at most `limit`.
    public private(set) var bytes = 0
    private var entries: [Key: (value: Value, bytes: Int, used: UInt64)] = [:]
    private var clock: UInt64 = 0

    public init(limit: Int) { self.limit = limit }

    public var count: Int { entries.count }
    public var keys: [Key] { Array(entries.keys) }

    /// The value, now the most recently used.
    public subscript(key: Key) -> Value? {
        mutating get {
            guard entries[key] != nil else { return nil }
            clock += 1
            entries[key]!.used = clock
            return entries[key]!.value
        }
    }

    /// Keeps a value of `size` bytes as the most recently used, dropping the least recently used ones over the limit; returns
    /// the keys dropped, `key` itself when the value alone is larger than the limit (it is not kept).
    @discardableResult
    public mutating func insert(_ value: Value, for key: Key, bytes size: Int) -> [Key] {
        removeValue(forKey: key)
        guard size <= limit else { return [key] }
        clock += 1
        entries[key] = (value, size, clock)
        bytes += size
        var dropped: [Key] = []
        while bytes > limit, let (oldest, _) = popOldest() { dropped.append(oldest) }
        return dropped
    }

    /// Removes and returns the least recently used value.
    public mutating func popOldest() -> (key: Key, value: Value)? {
        guard let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key, let value = removeValue(forKey: oldest) else { return nil }
        return (oldest, value)
    }

    @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        guard let old = entries.removeValue(forKey: key) else { return nil }
        bytes -= old.bytes
        return old.value
    }

    public mutating func removeAll(where drop: (Key) -> Bool = { _ in true }) {
        for key in entries.keys where drop(key) { removeValue(forKey: key) }
    }
}

extension ByteLRU: Sendable where Key: Sendable, Value: Sendable {}

/// The system is short of memory: caches drop what no visible view needs. The app posts it from the platform's warning (iOS
/// memory warning, macOS memory-pressure source); any cache or renderer may observe it.
public enum MemoryPressure {
    public static let notification = Notification.Name("SwiftiumMemoryPressure")
}
