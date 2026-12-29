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

#if Lock
import Foundation
import Lock
import Logging
import Testing
@testable import Cache
@testable import CacheLock

#if Valkey
import CacheValkey
import LockValkey
import Valkey
#endif

private actor Counter {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

private actor Signal {
    private var isSent = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if !isSent { await withCheckedContinuation { waiters.append($0) } }
    }
    func send() {
        isSent = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private struct TestError: Error {}

private struct FailingLockStore: LockStore {
    func acquire(_ key: String, token: String, ttl: Duration) async throws -> Bool { throw TestError() }
    func renew(_ key: String, token: String, ttl: Duration) async throws -> Bool { throw TestError() }
    func release(_ key: String, token: String) async throws -> Bool { throw TestError() }
}

/// Several servers: their caches only share the store and the locks.
@Suite struct CacheLockTests {
    private let store = InMemoryCacheStore()
    private let locks = InMemoryLockStore()

    private func makeServer() -> Cache {
        Cache(store: store, locks: LockFactory(store: locks))
    }

    /// A value that `computeTime` makes expire early for sure, or not at all.
    private func fill(early: Bool, store: InMemoryCacheStore) async {
        let entry = CacheEntry(
            value: Array("0".utf8), computeTime: early ? .seconds(1_000_000_000) : .zero, timeToLive: .seconds(60)
        )
        await store.set(entry, for: "key", tags: [], versions: [])
    }

    private func earlyServer(_ store: some CacheStore) -> Cache {
        Cache(
            store: store, earlyExpiration: 1, logger: .cacheDisabled,
            locks: FactoryLocks(factory: LockFactory(store: locks))
        ) { 0.5 }
    }

    @Test func oneServerComputes() async throws {
        let counter = Counter()
        let values = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<5 {
                let server = makeServer()
                for _ in 0..<5 {
                    group.addTask {
                        try await server.get("key", ttl: .minutes(1), tags: ["tag"], lockedFor: .seconds(20)) {
                            try await Task.sleep(for: .milliseconds(50))
                            return await counter.next()
                        }
                    }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(values == Array(repeating: 1, count: 25))
        // Released.
        #expect(try await LockFactory(store: locks).tryAcquire("cache:key") != nil)
    }

    @Test func computesAnywayWhenTheLockStaysBusy() async throws {
        let lock = try await LockFactory(store: locks).tryAcquire("cache:key", ttl: .minutes(1))
        #expect(lock != nil)
        let start = ContinuousClock.now
        #expect(try await makeServer().get("key", ttl: .minutes(1), lockedFor: .milliseconds(100)) { 1 } == 1)
        #expect(start.duration(to: .now) >= .milliseconds(100))
    }

    @Test func keepsAValueThatOutlastsItsLock() async throws {
        let server = makeServer()
        let value = try await server.get("key", ttl: .minutes(1), lockedFor: .milliseconds(10)) {
            try await Task.sleep(for: .milliseconds(100))
            return 1
        }
        #expect(value == 1)
        #expect(try await server.get("key", ttl: .minutes(1)) { 2 } == 1)
    }

    @Test func computesWhenLocksFail() async throws {
        let server = Cache(store: store, locks: LockFactory(store: FailingLockStore()))
        #expect(try await server.get("key", ttl: .minutes(1), lockedFor: .seconds(20)) { 1 } == 1)
        #expect(try await server.get("key", ttl: .minutes(1), lockedFor: .seconds(20)) { 2 } == 1)
    }

    @Test func computesWithoutLocks() async throws {
        let server = Cache(store: store)
        #expect(try await server.get("a", ttl: .minutes(1), lockedFor: .seconds(20)) { 1 } == 1)
        #expect(try await makeServer().get("b", ttl: .minutes(1), lockedFor: .zero) { 1 } == 1)
    }

    @Test func releasesAfterAnError() async throws {
        await #expect(throws: TestError.self) {
            try await makeServer().get("key", ttl: .minutes(1), lockedFor: .seconds(60)) { () async throws -> Int in
                throw TestError()
            }
        }
        #expect(try await LockFactory(store: locks).tryAcquire("cache:key") != nil)
    }

    @Test func canBeCancelledWhileWaiting() async throws {
        let lock = try await LockFactory(store: locks).tryAcquire("cache:key", ttl: .minutes(1))
        #expect(lock != nil)
        let server = makeServer()
        let task = Task { try await server.get("key", ttl: .minutes(1), lockedFor: .seconds(60)) { 1 } }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // Nobody waits for the cancelled call.
        #expect(try await server.get("key", ttl: .minutes(1)) { 2 } == 2)
    }

    @Test func doesNotWaitForAnEarlyComputation() async throws {
        await fill(early: true, store: store)
        let (a, b) = (earlyServer(store), earlyServer(store))
        let (started, end) = (Signal(), Signal())
        async let early = a.get("key", ttl: .minutes(1), lockedFor: .seconds(60)) {
            await started.send()
            await end.wait()
            return 1
        }
        await started.wait()
        #expect(try await b.get("key", ttl: .minutes(1), lockedFor: .seconds(60)) { 2 } == 0)
        await end.send()
        #expect(try await early == 1)
    }

    @Test(arguments: [nil, Duration.seconds(20)]) func usesWhatAnotherServerRefreshed(lock: Duration?) async throws {
        await fill(early: true, store: store)
        let server = earlyServer(.tiered(.memory(), store))
        // Copies the value in memory, without computing it.
        let copying = try #require(server.flights.leadIfIdle("key", tags: []))
        #expect(try await server.get("key", ttl: .minutes(1)) { 1 } == 0)
        server.flights.finish(copying, .abandoned)

        await store.set(
            CacheEntry(value: Array("5".utf8), computeTime: .zero, timeToLive: .seconds(60)),
            for: "key", tags: [], versions: []
        )
        #expect(try await server.get("key", ttl: .minutes(1), tags: [], lockDuration: lock) { 1 } == 5)
        #expect(try await server.get("key", ttl: .minutes(1)) { 1 } == 5)
    }
}

#if Valkey
private let environment = ProcessInfo.processInfo.environment

/// Needs a server: `VALKEY_HOST`, and optionally `VALKEY_PORT`.
@Suite(.enabled(if: environment["VALKEY_HOST"] != nil))
struct CacheLockValkeyTests {
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
    @Test func oneServerComputes() async throws {
        let client = ValkeyClient(
            .hostname(environment["VALKEY_HOST"]!, port: Int(environment["VALKEY_PORT"] ?? "") ?? 6379),
            logger: Logger(label: "tests")
        )
        let key = UUID().uuidString
        let counter = Counter()
        try await withThrowingTaskGroup(of: Int?.self) { group in
            group.addTask {
                await client.run()
                return nil
            }
            for _ in 0..<5 {
                let server = Cache(
                    store: .tiered(.memory(), ValkeyCacheStore(client, prefix: "test:")),
                    locks: LockFactory(store: ValkeyLockStore(client: client))
                )
                for _ in 0..<5 {
                    group.addTask {
                        try await server.get(key, ttl: .minutes(1), tags: [key], lockedFor: .seconds(20)) {
                            try await Task.sleep(for: .milliseconds(100))
                            return await counter.next()
                        }
                    }
                }
            }
            for _ in 0..<25 {
                let value = try await group.next()
                #expect(value == 1)
            }
            group.cancelAll()
        }
        #expect(await counter.count == 1)
    }
}
#endif
#endif
