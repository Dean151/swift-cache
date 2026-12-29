//
//  MIT License
//
//  Copyright (c) 2026 Thomas Durand
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

/// Keeps values in the memory of the process.
///
/// Alone, it is for tests and servers with a single instance: invalidating a tag
/// does not reach other instances. See ``TieredCacheStore`` for several.
public actor InMemoryCacheStore: CacheStore {
    private struct Slot {
        var entry: CacheEntry
        var tags: [String]
        var versions: [String]
        /// When the value expires.
        var expiration: Duration
        /// When this store forgets it, which can be sooner.
        var eviction: Duration
        var lastUse: Int
    }

    private static let minimumSweepThreshold = 1024

    private let maxEntries: Int
    private let now: @Sendable () -> Duration
    private var slots: [String: Slot] = [:]
    private var versions: [String: String] = [:]
    private var useCount = 0
    private var sweepThreshold = minimumSweepThreshold

    /// - Parameters:
    ///   - maxEntries: How many values to keep. The least recently used ones are
    ///     removed first.
    ///   - clock: Measures the time. Tests can use one they control.
    public init(maxEntries: Int = 10_000, clock: some Clock<Duration> = ContinuousClock()) {
        precondition(maxEntries > 0, "A store must keep at least one entry")
        self.maxEntries = maxEntries
        let origin = clock.now
        now = { origin.duration(to: clock.now) }
    }

    public func entry(for key: String, tags: [String]) -> CacheEntry? {
        guard let slot = slots[key] else { return nil }
        let now = now()
        guard slot.eviction > now, isCurrent(slot) else {
            slots[key] = nil
            return nil
        }
        guard slot.tags == tags else { return nil }
        useCount += 1
        slots[key]?.lastUse = useCount
        var entry = slot.entry
        entry.timeToLive = slot.expiration - now
        return entry
    }

    public func versions(of tags: [String], ttl: Duration) -> [String] {
        let result = tags.map { tag in
            if let version = versions[tag] { return version }
            let version = makeVersion()
            versions[tag] = version
            return version
        }
        sweepVersionsIfNeeded(keeping: tags)
        return result
    }

    public func set(_ entry: CacheEntry, for key: String, tags: [String], versions: [String]) {
        set(entry, for: key, tags: tags, versions: versions, keepingFor: entry.timeToLive)
    }

    /// - Parameter duration: When to forget the entry, if it has not expired.
    func set(
        _ entry: CacheEntry, for key: String, tags: [String], versions: [String], keepingFor duration: Duration
    ) {
        let now = now()
        useCount += 1
        let slot = Slot(
            entry: entry, tags: tags, versions: versions, expiration: now + entry.timeToLive,
            eviction: now + min(duration, entry.timeToLive), lastUse: useCount
        )
        guard isCurrent(slot) else { return }
        if slots[key] == nil, slots.count >= maxEntries { makeRoom(at: now) }
        slots[key] = slot
    }

    public func remove(_ key: String) {
        slots[key] = nil
    }

    public func invalidate(tags: [String]) {
        for tag in tags { versions[tag] = nil }
    }

    private func isCurrent(_ slot: Slot) -> Bool {
        zip(slot.tags, slot.versions).allSatisfy { versions[$0] == $1 }
    }

    /// Removes the entries nobody can get anymore or, if there are none, a tenth
    /// of the others, so that this does not happen for each new entry.
    private func makeRoom(at now: Duration) {
        slots = slots.filter { $0.value.eviction > now && isCurrent($0.value) }
        guard slots.count >= maxEntries else { return }
        let oldest = slots.map { (key: $0.key, lastUse: $0.value.lastUse) }.sorted { $0.lastUse < $1.lastUse }
        for (key, _) in oldest.prefix(max(1, maxEntries / 10)) { slots[key] = nil }
    }

    /// Removes the versions of unused tags each time their number has doubled.
    ///
    /// A value being computed can lose its version. It is then not stored.
    private func sweepVersionsIfNeeded(keeping tags: [String]) {
        guard versions.count > sweepThreshold else { return }
        let used = slots.values.reduce(into: Set(tags)) { $0.formUnion($1.tags) }
        versions = versions.filter { used.contains($0.key) }
        sweepThreshold = max(Self.minimumSweepThreshold, versions.count * 2)
    }

    /// The number of entries in memory.
    var count: Int { slots.count }
    /// The number of tags in memory.
    var tagCount: Int { versions.count }
}

extension CacheStore where Self == InMemoryCacheStore {
    /// Keeps values in the memory of the process.
    ///
    /// - Parameter maxEntries: How many values to keep. The least recently used
    ///   ones are removed first.
    public static func memory(maxEntries: Int = 10_000) -> InMemoryCacheStore {
        InMemoryCacheStore(maxEntries: maxEntries)
    }
}
