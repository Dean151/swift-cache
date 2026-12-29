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

/// Keeps copies in memory of the values of a shared store.
///
/// The server that invalidates or removes a value sees it at once. The others
/// can return their copy until its `memoryTTL` has passed.
public struct TieredCacheStore: CacheStore {
    private let memory: InMemoryCacheStore
    private let shared: any CacheStore
    private let memoryTTL: Duration

    /// - Parameters:
    ///   - memory: Where the copies are kept. Do not use it elsewhere.
    ///   - shared: The store that all the servers share.
    ///   - memoryTTL: How long to keep a copy, and so how long other servers can
    ///     return a value after it was invalidated.
    public init(_ memory: InMemoryCacheStore, _ shared: some CacheStore, memoryTTL: Duration = .seconds(10)) {
        self.memory = memory
        self.shared = shared
        self.memoryTTL = memoryTTL
    }

    public func entry(for key: String, tags: [String]) async throws -> CacheEntry? {
        if let entry = await memory.entry(for: key, tags: tags) { return entry }
        return try await sharedEntry(for: key, tags: tags)
    }

    /// Ignores the copy in memory, and replaces it.
    func sharedEntry(for key: String, tags: [String]) async throws -> CacheEntry? {
        // Before reading the shared store: if a tag is invalidated in the
        // meantime, the copy will be outdated.
        let versions = await memory.versions(of: tags, ttl: memoryTTL)
        guard let entry = try await shared.entry(for: key, tags: tags) else { return nil }
        await memory.set(entry, for: key, tags: tags, versions: versions, keepingFor: memoryTTL)
        return entry
    }

    /// The versions in memory, followed by those of the shared store.
    public func versions(of tags: [String], ttl: Duration) async throws -> [String] {
        try await memory.versions(of: tags, ttl: memoryTTL) + shared.versions(of: tags, ttl: ttl)
    }

    public func set(_ entry: CacheEntry, for key: String, tags: [String], versions: [String]) async throws {
        // In memory first, which still helps if the shared store fails.
        await memory.set(
            entry, for: key, tags: tags, versions: Array(versions.prefix(tags.count)), keepingFor: memoryTTL
        )
        try await shared.set(entry, for: key, tags: tags, versions: Array(versions.dropFirst(tags.count)))
    }

    // Both start with the shared store: a copy made just before would otherwise
    // stay in memory.

    public func remove(_ key: String) async throws {
        do {
            try await shared.remove(key)
        } catch {
            await memory.remove(key)
            throw error
        }
        await memory.remove(key)
    }

    public func invalidate(tags: [String]) async throws {
        do {
            try await shared.invalidate(tags: tags)
        } catch {
            await memory.invalidate(tags: tags)
            throw error
        }
        await memory.invalidate(tags: tags)
    }
}

extension CacheStore where Self == TieredCacheStore {
    /// Keeps copies in memory of the values of a shared store.
    ///
    /// - Parameters:
    ///   - memory: Where the copies are kept.
    ///   - shared: The store that all the servers share.
    ///   - memoryTTL: How long to keep a copy, and so how long other servers can
    ///     return a value after it was invalidated.
    public static func tiered(
        _ memory: InMemoryCacheStore, _ shared: some CacheStore, memoryTTL: Duration = .seconds(10)
    ) -> TieredCacheStore {
        TieredCacheStore(memory, shared, memoryTTL: memoryTTL)
    }
}
