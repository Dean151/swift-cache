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

import Testing
@testable import Cache

private func entry(_ value: UInt8 = 1, ttl: Duration = .seconds(60)) -> CacheEntry {
    CacheEntry(value: [value], computeTime: .seconds(1), timeToLive: ttl)
}

@Suite struct InMemoryCacheStoreTests {
    private let clock = ManualClock()

    @Test func returnsTheTimeLeft() async {
        let store = InMemoryCacheStore(clock: clock)
        await store.set(entry(), for: "key", tags: [], versions: [])
        clock.advance(by: .seconds(20))
        #expect(await store.entry(for: "key", tags: []) == entry(ttl: .seconds(40)))
        clock.advance(by: .seconds(40))
        #expect(await store.entry(for: "key", tags: []) == nil)
        #expect(await store.count == 0)
    }

    @Test func removesTheLeastRecentlyUsed() async {
        let store = InMemoryCacheStore(maxEntries: 3, clock: clock)
        for key in ["a", "b", "c"] { await store.set(entry(), for: key, tags: [], versions: []) }
        _ = await store.entry(for: "a", tags: [])
        await store.set(entry(), for: "c", tags: [], versions: [])
        #expect(await store.count == 3)
        await store.set(entry(), for: "d", tags: [], versions: [])
        #expect(await store.entry(for: "b", tags: []) == nil)
        for key in ["a", "c", "d"] { #expect(await store.entry(for: key, tags: []) != nil) }
    }

    @Test func removesOutdatedEntriesFirst() async {
        let store = InMemoryCacheStore(maxEntries: 3, clock: clock)
        await store.set(entry(), for: "old", tags: [], versions: [])
        await store.set(entry(ttl: .seconds(1)), for: "expired", tags: [], versions: [])
        let versions = await store.versions(of: ["tag"], ttl: .seconds(60))
        await store.set(entry(), for: "invalidated", tags: ["tag"], versions: versions)
        await store.invalidate(tags: ["tag"])
        clock.advance(by: .seconds(1))
        await store.set(entry(), for: "new", tags: [], versions: [])
        #expect(await store.count == 2)
        #expect(await store.entry(for: "old", tags: []) != nil)
    }

    @Test func staysWithinItsLimit() async {
        let store = InMemoryCacheStore(maxEntries: 50, clock: clock)
        for index in 0..<5000 {
            let tags = ["tag\(index)"]
            let versions = await store.versions(of: tags, ttl: .seconds(60))
            await store.set(entry(), for: "\(index)", tags: tags, versions: versions)
            #expect(await store.entry(for: "\(index)", tags: tags) != nil)
        }
        #expect(await store.count <= 50)
        #expect(await store.tagCount <= 1025)
    }

    @Test func refusesOutdatedVersions() async {
        let store = InMemoryCacheStore(clock: clock)
        let versions = await store.versions(of: ["a", "b"], ttl: .seconds(60))
        #expect(await store.versions(of: ["a", "b"], ttl: .seconds(60)) == versions)
        await store.invalidate(tags: ["b"])
        await store.set(entry(), for: "key", tags: ["a", "b"], versions: versions)
        #expect(await store.entry(for: "key", tags: ["a", "b"]) == nil)
    }
}

@Suite struct TieredCacheStoreTests {
    private let clock = ManualClock()
    private let shared: InMemoryCacheStore
    /// Two servers.
    private let a, b: TieredCacheStore

    init() {
        shared = InMemoryCacheStore(clock: clock)
        a = TieredCacheStore(InMemoryCacheStore(clock: clock), shared)
        b = TieredCacheStore(InMemoryCacheStore(clock: clock), shared)
    }

    private func set(_ value: UInt8, on store: TieredCacheStore) async throws {
        let versions = try await store.versions(of: ["tag"], ttl: .seconds(60))
        try await store.set(entry(value), for: "key", tags: ["tag"], versions: versions)
    }

    @Test func sharesValues() async throws {
        try await set(1, on: a)
        #expect(try await b.entry(for: "key", tags: ["tag"]) == entry())
        // Both answer from their memory, with the real time left.
        await shared.remove("key")
        clock.advance(by: .seconds(9))
        #expect(try await a.entry(for: "key", tags: ["tag"]) == entry(ttl: .seconds(51)))
        #expect(try await b.entry(for: "key", tags: ["tag"]) == entry(ttl: .seconds(51)))
        clock.advance(by: .seconds(1))
        #expect(try await a.entry(for: "key", tags: ["tag"]) == nil)
        #expect(try await b.entry(for: "key", tags: ["tag"]) == nil)
    }

    @Test(arguments: [true, false]) func forgetsAtOnceHereAndSoonElsewhere(byTag: Bool) async throws {
        try await set(1, on: a)
        _ = try await b.entry(for: "key", tags: ["tag"])
        if byTag { try await a.invalidate(tags: ["tag"]) } else { try await a.remove("key") }
        #expect(try await a.entry(for: "key", tags: ["tag"]) == nil)
        #expect(try await b.entry(for: "key", tags: ["tag"]) != nil)
        clock.advance(by: .seconds(10))
        #expect(try await b.entry(for: "key", tags: ["tag"]) == nil)
    }

    @Test func refusesWhatAnotherServerInvalidated() async throws {
        let versions = try await a.versions(of: ["tag"], ttl: .seconds(60))
        try await b.invalidate(tags: ["tag"])
        try await a.set(entry(), for: "key", tags: ["tag"], versions: versions)
        #expect(try await b.entry(for: "key", tags: ["tag"]) == nil)
        clock.advance(by: .seconds(10))
        #expect(try await a.entry(for: "key", tags: ["tag"]) == nil)
    }
}

@Suite struct StoredValueTests {
    @Test(arguments: [[], ["a"], ["a", "b"]]) func roundTrips(versions: [String]) {
        let stored = StoredValue(computeTime: 12, versions: versions, value: Array("{\n \"a\": 1}\n".utf8))
        #expect(StoredValue(stored.bytes) == stored)
    }

    @Test(arguments: ["", "1", "1 2", "\n", "1\n", "2 5\nvalue", "1 a\nvalue"]) func refusesOtherFormats(text: String) {
        #expect(StoredValue(Array(text.utf8)) == nil)
    }
}
