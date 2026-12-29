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

#if Valkey
import Foundation
import Logging
import Testing
import Valkey
@testable import CacheValkey

private let environment = ProcessInfo.processInfo.environment

/// Needs a server: `VALKEY_HOST`, and optionally `VALKEY_PORT`.
@Suite(.enabled(if: environment["VALKEY_HOST"] != nil))
struct ValkeyCacheStoreTests {
    private let key = UUID().uuidString
    private let tags = ["a-\(UUID().uuidString)", "b-\(UUID().uuidString)"]
    private let entry = CacheEntry(
        value: Array("value\n\0".utf8) + [0xFF], computeTime: .milliseconds(1500), timeToLive: .seconds(100)
    )

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
    private func withStore(
        _ body: (ValkeyCacheStore<ValkeyClient>, ValkeyClient) async throws -> Void
    ) async throws {
        let client = ValkeyClient(
            .hostname(environment["VALKEY_HOST"]!, port: Int(environment["VALKEY_PORT"] ?? "") ?? 6379),
            logger: Logger(label: "tests")
        )
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await client.run() }
            try await body(ValkeyCacheStore(client, prefix: "test:"), client)
            group.cancelAll()
        }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
    @Test func keepsEntries() async throws {
        try await withStore { store, _ in
            #expect(try await store.entry(for: key, tags: []) == nil)
            try await store.set(entry, for: key, tags: [], versions: [])
            let stored = try #require(try await store.entry(for: key, tags: []))
            #expect(stored.value == entry.value)
            #expect(stored.computeTime == entry.computeTime)
            #expect(stored.timeToLive > .seconds(90) && stored.timeToLive <= .seconds(100))
            #expect(try await store.entry(for: key, tags: tags) == nil)
            try await store.remove(key)
            #expect(try await store.entry(for: key, tags: []) == nil)
        }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
    @Test func invalidatesTags() async throws {
        try await withStore { store, _ in
            let versions = try await store.versions(of: tags, ttl: .seconds(100))
            #expect(Set(versions).count == 2)
            #expect(try await store.versions(of: tags, ttl: .seconds(100)) == versions)
            try await store.set(entry, for: key, tags: tags, versions: versions)
            #expect(try await store.entry(for: key, tags: tags)?.value == entry.value)
            #expect(try await store.entry(for: key, tags: [tags[0]]) == nil)
            try await store.invalidate(tags: [tags[1]])
            #expect(try await store.entry(for: key, tags: tags) == nil)
            // A value computed before the invalidation stays outdated.
            #expect(try await store.versions(of: tags, ttl: .seconds(100))[1] != versions[1])
            try await store.set(entry, for: key, tags: tags, versions: versions)
            #expect(try await store.entry(for: key, tags: tags) == nil)
        }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
    @Test func versionsLiveAsLongAsValues() async throws {
        try await withStore { store, client in
            func ttl(_ tag: String) async throws -> Int { try await client.pttl(ValkeyKey("test:tag:" + tag)) }
            let versions = try await store.versions(of: tags, ttl: .seconds(10))
            #expect((1...10_000).contains(try await ttl(tags[0])))
            try await store.set(entry, for: key, tags: tags, versions: versions)
            #expect((90_000...100_000).contains(try await ttl(tags[0])))
            // A shorter value does not shorten them.
            var short = entry
            short.timeToLive = .microseconds(1)
            try await store.set(short, for: key, tags: tags, versions: versions)
            #expect((90_000...100_000).contains(try await ttl(tags[1])))
            try await Task.sleep(for: .milliseconds(20))
            #expect(try await store.entry(for: key, tags: tags) == nil)
        }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
    @Test func simultaneousCallsGetTheSameVersion() async throws {
        try await withStore { store, _ in
            let versions = try await withThrowingTaskGroup(of: [String].self) { group in
                for _ in 0..<50 { group.addTask { [tags] in try await store.versions(of: tags, ttl: .seconds(10)) } }
                return try await group.reduce(into: Set()) { $0.insert($1) }
            }
            #expect(versions.count == 1)
        }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
    @Test func worksInTiers() async throws {
        try await withStore { store, _ in
            let servers = (0..<2).map { _ in Cache(store: .tiered(.memory(), store, memoryTTL: .milliseconds(50))) }
            func get(_ server: Int, _ value: String) async throws -> String {
                try await servers[server].get(key, ttl: .minutes(1), tags: tags) { value }
            }
            #expect(try await get(0, "first") == "first")
            #expect(try await get(1, "second") == "first")
            try await servers[0].invalidate(tags: [tags[0]])
            #expect(try await get(0, "third") == "third")
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await get(1, "fourth") == "third")
        }
    }
}
#endif
