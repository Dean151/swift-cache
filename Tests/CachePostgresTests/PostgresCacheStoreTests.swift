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

#if Postgres
import Foundation
import Logging
import PostgresNIO
import Testing
@testable import CachePostgres

private let environment = ProcessInfo.processInfo.environment

/// Needs a server: `POSTGRES_HOST`, and optionally `POSTGRES_PORT`. The password
/// of `postgres` is `postgres`.
@Suite(.enabled(if: environment["POSTGRES_HOST"] != nil))
struct PostgresCacheStoreTests {
    private let entry = CacheEntry(
        value: Array("value\n\0".utf8) + [0xFF], computeTime: .milliseconds(1500), timeToLive: .seconds(100)
    )

    /// Each test has its own tables, whose name has to be quoted.
    private func withStore(_ body: (PostgresCacheStore, PostgresClient, String) async throws -> Void) async throws {
        let client = PostgresClient(
            configuration: .init(
                host: environment["POSTGRES_HOST"]!, port: Int(environment["POSTGRES_PORT"] ?? "") ?? 5432,
                username: "postgres", password: "postgres", database: "postgres", tls: .disable
            ),
            backgroundLogger: Logger(label: "tests")
        )
        let table = "test \"\(UUID().uuidString)"
        let quoted = table.replacingOccurrences(of: "\"", with: "\"\"")
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await client.run() }
            do {
                let store = PostgresCacheStore(client, table: table)
                try await store.createTables()
                try await store.createTables()
                try await body(store, client, quoted)
                try await client.query("DROP TABLE \"\(unescaped: quoted)\", \"\(unescaped: quoted)_tags\"")
            } catch let error as PSQLError {
                Issue.record("\(String(reflecting: error))")
            }
            group.cancelAll()
        }
    }

    @Test func keepsEntries() async throws {
        try await withStore { store, _, _ in
            #expect(try await store.entry(for: "key", tags: []) == nil)
            for _ in 0..<2 { try await store.set(entry, for: "key", tags: [], versions: []) }
            let stored = try #require(try await store.entry(for: "key", tags: []))
            #expect(stored.value == entry.value)
            #expect(stored.computeTime == entry.computeTime)
            #expect(stored.timeToLive > .seconds(90) && stored.timeToLive <= .seconds(100))
            #expect(try await store.entry(for: "key", tags: ["tag"]) == nil)
            try await store.remove("key")
            #expect(try await store.entry(for: "key", tags: []) == nil)
        }
    }

    @Test func invalidatesTags() async throws {
        try await withStore { store, _, _ in
            #expect(try await store.versions(of: [], ttl: .seconds(100)) == [])
            let versions = try await store.versions(of: ["x", "y"], ttl: .seconds(100))
            #expect(Set(versions).count == 2)
            #expect(try await store.versions(of: ["x", "y"], ttl: .seconds(100)) == versions)
            // A longer life, or a new tag, does not change the others.
            #expect(try await store.versions(of: ["x", "y", "z"], ttl: .seconds(100_000)).prefix(2) == versions[...])
            try await store.set(entry, for: "key", tags: ["x", "y"], versions: versions)
            #expect(try await store.entry(for: "key", tags: ["x", "y"])?.value == entry.value)
            #expect(try await store.entry(for: "key", tags: ["x"]) == nil)
            #expect(try await store.entry(for: "key", tags: ["x", "z"]) == nil)
            try await store.invalidate(tags: ["unknown", "y"])
            #expect(try await store.entry(for: "key", tags: ["x", "y"]) == nil)
            // A value computed before the invalidation stays outdated.
            #expect(try await store.versions(of: ["x", "y"], ttl: .seconds(100))[1] != versions[1])
            try await store.set(entry, for: "key", tags: ["x", "y"], versions: versions)
            #expect(try await store.entry(for: "key", tags: ["x", "y"]) == nil)
        }
    }

    @Test func deletesExpiredRows() async throws {
        try await withStore { store, client, table in
            let versions = try await store.versions(of: ["tag"], ttl: .seconds(100))
            try await store.set(entry, for: "long", tags: ["tag"], versions: versions)
            var short = entry
            short.timeToLive = .milliseconds(1)
            try await store.set(short, for: "short", tags: [], versions: [])
            _ = try await store.versions(of: ["old"], ttl: .seconds(100))
            try await client.query("UPDATE \"\(unescaped: table)_tags\" SET expires_at = 1 WHERE tag = 'old'")
            try await Task.sleep(for: .milliseconds(20))
            #expect(try await store.entry(for: "short", tags: []) == nil)
            try await store.deleteExpired()

            func column(_ query: PostgresQuery) async throws -> [String] {
                var values: [String] = []
                for try await value in try await client.query(query).decode(String.self) { values.append(value) }
                return values
            }
            #expect(try await column("SELECT key FROM \"\(unescaped: table)\"") == ["long"])
            #expect(try await column("SELECT tag FROM \"\(unescaped: table)_tags\"") == ["tag"])
            #expect(try await store.entry(for: "long", tags: ["tag"]) != nil)
        }
    }

    @Test func simultaneousCallsGetTheSameVersions() async throws {
        try await withStore { store, _, _ in
            let versions = try await withThrowingTaskGroup(of: [String].self) { group in
                for _ in 0..<50 { group.addTask { try await store.versions(of: ["x", "y"], ttl: .seconds(10)) } }
                return try await group.reduce(into: Set()) { $0.insert($1) }
            }
            #expect(versions.count == 1)
        }
    }

    /// Changes to several tags at once must not deadlock, and readers never see
    /// a value older than the last invalidation.
    @Test func survivesSimultaneousChanges() async throws {
        try await withStore { store, _, _ in
            let generation = Generation()
            let tags = (0..<8).map { "tag\($0)" }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<600 {
                    group.addTask { [entry] in
                        switch index % 6 {
                        case 0:
                            let next = await generation.start()
                            try await store.invalidate(tags: tags)
                            await generation.finish(next)
                        case 1 where index % 5 == 0:
                            try await store.deleteExpired()
                        case 1, 2, 3:
                            // Always longer, to update the versions too.
                            let versions = try await store.versions(of: tags, ttl: .seconds(100 + index * 100_000))
                            var entry = entry
                            entry.value = [await generation.started]
                            try await store.set(entry, for: "key", tags: tags, versions: versions)
                        default:
                            let oldest = await generation.finished
                            if let value = try await store.entry(for: "key", tags: tags)?.value {
                                #expect(value[0] >= oldest)
                            }
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
    }

    @Test func worksInTiers() async throws {
        try await withStore { store, _, _ in
            let servers = (0..<2).map { _ in Cache(store: .tiered(.memory(), store, memoryTTL: .milliseconds(50))) }
            func get(_ server: Int, _ value: String) async throws -> String {
                try await servers[server].get("key", ttl: .minutes(1), tags: ["x", "y"]) { value }
            }
            #expect(try await get(0, "first") == "first")
            #expect(try await get(1, "second") == "first")
            try await servers[0].invalidate(tags: ["x"])
            #expect(try await get(0, "third") == "third")
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await get(1, "fourth") == "third")
        }
    }
}

/// The data that values are computed from. An invalidation follows each change.
private actor Generation {
    private(set) var started: UInt8 = 0
    private(set) var finished: UInt8 = 0
    func start() -> UInt8 {
        started += 1
        return started
    }
    func finish(_ generation: UInt8) { finished = max(finished, generation) }
}
#endif
