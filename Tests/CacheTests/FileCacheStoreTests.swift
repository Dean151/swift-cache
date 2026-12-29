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

import Foundation
import Testing
@testable import Cache

private final class ManualTime: @unchecked Sendable {
    // Only used from one task at a time.
    var now = 1_800_000_000.25
}

@Suite final class FileCacheStoreTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("swift-cache-tests-\(UUID().uuidString)").path
    private let time = ManualTime()
    private let entry = CacheEntry(
        value: Array("value\n\0".utf8) + [0xFF], computeTime: .milliseconds(1500), timeToLive: .seconds(60)
    )

    /// Each store is like another process: they only share the directory.
    private func makeStore() -> FileCacheStore { FileCacheStore(directory: directory) { [time] in time.now } }

    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory).sorted()
    }

    deinit { try? FileManager.default.removeItem(atPath: directory) }

    @Test(arguments: ["key", "", "a/../b\n\0 é", String(repeating: "long", count: 1000)])
    func keepsEntries(key: String) async throws {
        #expect(try await makeStore().entry(for: key, tags: []) == nil)
        try await makeStore().remove(key)
        try await makeStore().set(entry, for: key, tags: [], versions: [])
        time.now += 20
        let stored = try #require(try await makeStore().entry(for: key, tags: []))
        #expect(stored.value == entry.value)
        #expect(stored.computeTime == entry.computeTime)
        #expect(abs(stored.timeToLive / .seconds(1) - 40) < 0.001)
        time.now += 40
        #expect(try await makeStore().entry(for: key, tags: []) == nil)
        try await makeStore().set(entry, for: key, tags: [], versions: [])
        try await makeStore().remove(key)
        #expect(try await makeStore().entry(for: key, tags: []) == nil)
        #expect(try files().isEmpty)
    }

    @Test func invalidatesTags() async throws {
        let (a, b) = (makeStore(), makeStore())
        let versions = try await a.versions(of: ["x", "y"], ttl: .seconds(60))
        #expect(Set(versions).count == 2)
        #expect(try await b.versions(of: ["x", "y"], ttl: .seconds(60)) == versions)
        try await a.set(entry, for: "key", tags: ["x", "y"], versions: versions)
        #expect(try await b.entry(for: "key", tags: ["x", "y"]) != nil)
        #expect(try await b.entry(for: "key", tags: ["x"]) == nil)
        try await b.invalidate(tags: ["y", "unknown"])
        #expect(try await a.entry(for: "key", tags: ["x", "y"]) == nil)
        // A value computed before the invalidation stays outdated.
        #expect(try await b.versions(of: ["x", "y"], ttl: .seconds(60))[1] != versions[1])
        try await a.set(entry, for: "key", tags: ["x", "y"], versions: versions)
        #expect(try await b.entry(for: "key", tags: ["x", "y"]) == nil)
    }

    @Test func deletesExpiredFiles() async throws {
        let store = makeStore()
        try await store.deleteExpired()
        let versions = try await store.versions(of: ["tag"], ttl: .seconds(1))
        try await store.set(entry, for: "long", tags: ["tag"], versions: versions)
        var short = entry
        short.timeToLive = .seconds(10)
        try await store.set(short, for: "short", tags: ["tag"], versions: versions)
        FileManager.default.createFile(atPath: directory + "/other", contents: nil)
        #expect(try files().count == 4)

        time.now += 10
        try await store.deleteExpired()
        // The tag lives as long as the longest value.
        #expect(try files().count == 3)
        #expect(try await store.entry(for: "long", tags: ["tag"]) != nil)
        time.now += 50
        try await store.deleteExpired()
        #expect(try files() == ["other"])
    }

    @Test func deletesAbandonedTemporaryFiles() async throws {
        time.now = Date().timeIntervalSince1970
        try await makeStore().set(entry, for: "key", tags: [], versions: [])
        FileManager.default.createFile(atPath: directory + "/a.tmp", contents: nil)
        try await makeStore().deleteExpired()
        #expect(try files().contains("a.tmp"))
        time.now += 3601
        try await makeStore().deleteExpired()
        #expect(try files().isEmpty)
    }

    @Test func ignoresDamagedAndForeignFiles() async throws {
        let store = makeStore()
        try await store.set(entry, for: "key", tags: [], versions: [])
        let path = directory + "/" + FileCacheStore.hash("key") + ".value"
        let content = try #require(FileManager.default.contents(atPath: path))
        for length in 0..<content.count {
            // In place, which keeps no date: far in the future instead.
            try content.prefix(length).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: time.now + 60)], ofItemAtPath: path
            )
            #expect(try await store.entry(for: "key", tags: []) == nil)
        }
        // As if both keys had the same hash.
        try await store.set(entry, for: "key", tags: [], versions: [])
        try FileManager.default.moveItem(
            atPath: path, toPath: directory + "/" + FileCacheStore.hash("yek") + ".value"
        )
        #expect(try await store.entry(for: "yek", tags: []) == nil)
    }

    @Test func onlyTheUserCanRead() async throws {
        try await makeStore().set(entry, for: "key", tags: [], versions: [])
        func permissions(_ path: String) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        }
        #expect(try permissions(directory) == 0o700)
        #expect(try permissions(directory + "/" + files()[0]) == 0o600)
    }

    @Test func reportsTheErrorOfTheSystem() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        FileManager.default.createFile(atPath: file, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: file) }
        let error = await #expect(throws: FileCacheError.self) {
            try await FileCacheStore(directory: file).entry(for: "key", tags: [])
        }
        #expect(error?.code == ENOTDIR)
    }

    @Test func simultaneousCallsGetTheSameVersion() async throws {
        let versions = try await withThrowingTaskGroup(of: [String].self) { group in
            for _ in 0..<200 {
                let store = makeStore()
                group.addTask { try await store.versions(of: ["tag"], ttl: .seconds(60)) }
            }
            return try await group.reduce(into: Set()) { $0.insert($1) }
        }
        #expect(versions.count == 1)
        #expect(try files().count == 1)
    }

    /// Writers, readers, invalidations and clean-ups at once: readers only see
    /// whole values, and never one older than the last invalidation.
    @Test func survivesSimultaneousChanges() async throws {
        // Temporary files have the date of the system until they are complete.
        time.now = Date().timeIntervalSince1970
        let stores = (0..<4).map { _ in makeStore() }
        let generation = Generation()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<400 {
                let store = stores[index % 4]
                group.addTask { [entry] in
                    if index % 20 == 0 {
                        let next = await generation.start()
                        try await store.invalidate(tags: ["tag"])
                        await generation.finish(next)
                    } else if index % 33 == 0 {
                        try await store.deleteExpired()
                    } else if index % 2 == 0 {
                        let versions = try await store.versions(of: ["tag"], ttl: .seconds(60))
                        var entry = entry
                        entry.value = [UInt8](repeating: await generation.started, count: 50_000)
                        try await store.set(entry, for: "key", tags: ["tag"], versions: versions)
                    } else {
                        let oldest = await generation.finished
                        if let value = try await store.entry(for: "key", tags: ["tag"])?.value {
                            #expect(value.count == 50_000 && Set(value).count == 1)
                            #expect(value[0] >= oldest)
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(try files().allSatisfy { !$0.hasSuffix(".tmp") })
    }

    @Test func worksInACacheAndInTiers() async throws {
        let servers = (0..<2).map { _ in
            Cache(store: .tiered(.memory(), .files(in: directory), memoryTTL: .milliseconds(20)))
        }
        func get(_ server: Int, _ value: Int) async throws -> Int {
            try await servers[server].get("key", ttl: .minutes(1), tags: ["tag"]) { value }
        }
        #expect(try await get(0, 1) == 1)
        #expect(try await get(1, 2) == 1)
        try await servers[0].invalidate(tags: ["tag"])
        #expect(try await get(0, 3) == 3)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await get(1, 4) == 3)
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
