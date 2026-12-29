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

import InMemoryTracing
import Logging
import Synchronization
import Testing
import Tracing
@testable import Cache

/// A clock that only moves when told to.
final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    // Only used from one task at a time.
    private(set) var now = Instant(offset: .zero)
    let minimumResolution = Duration.zero

    func advance(by duration: Duration) { now = now.advanced(by: duration) }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws { now = max(now, deadline) }
}

struct TestError: Error, CustomStringConvertible {
    var description: String { "failed for secret" }
}

private struct FailingStore: CacheStore {
    var error: any Error = TestError()
    func entry(for key: String, tags: [String]) async throws -> CacheEntry? { throw error }
    func versions(of tags: [String], ttl: Duration) async throws -> [String] { throw error }
    func set(_ entry: CacheEntry, for key: String, tags: [String], versions: [String]) async throws { throw error }
    func remove(_ key: String) async throws { throw error }
    func invalidate(tags: [String]) async throws { throw error }
}

private final class Recorder: LogHandler, @unchecked Sendable {
    // Only used from one task at a time.
    var lines: [String] = []
    var metadata: Logger.Metadata = [:]
    var logLevel = Logger.Level.trace
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }
    func log(event: LogEvent) { lines.append("\(event.message) \(event.metadata ?? [:])") }
}

/// Lets a test decide when a computation ends.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private func eventually(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while await !condition() {
        try #require(ContinuousClock.now < deadline, "Took too long")
        try await Task.sleep(for: .milliseconds(1))
    }
}

@Suite struct CacheTests {
    private let clock = ManualClock()

    private func makeCache(random: Double = 0) -> Cache {
        Cache(store: InMemoryCacheStore(clock: clock), earlyExpiration: 1, logger: .cacheDisabled) { random }
    }

    @Test func computesOnceUntilTheExpiration() async throws {
        let cache = makeCache()
        var count = 0
        func get() async throws -> Int {
            try await cache.get("key", ttl: .minutes(1)) {
                count += 1
                return count
            }
        }
        #expect(try await get() == 1)
        clock.advance(by: .seconds(59))
        #expect(try await get() == 1)
        clock.advance(by: .seconds(1))
        #expect(try await get() == 2)
        try await cache.remove("key")
        #expect(try await get() == 3)
    }

    @Test func keepsNil() async throws {
        let cache = makeCache()
        let first: String? = try await cache.get("key", ttl: .minutes(1)) { nil }
        let second: String? = try await cache.get("key", ttl: .minutes(1)) { "computed again" }
        #expect(first == nil && second == nil)
    }

    @Test func computesAgainWhenTheTypeChanges() async throws {
        let cache = makeCache()
        #expect(try await cache.get("key", ttl: .minutes(1)) { "text" } == "text")
        #expect(try await cache.get("key", ttl: .minutes(1)) { 1 } == 1)
        #expect(try await cache.get("key", ttl: .minutes(1)) { 2 } == 1)
    }

    @Test(arguments: [Cache.TTL.seconds(0), .seconds(-1)]) func doesNotKeepWithoutTTL(ttl: Cache.TTL) async throws {
        let cache = makeCache()
        #expect(try await cache.get("key", ttl: ttl, tags: ["tag"]) { 1 } == 1)
        #expect(try await cache.get("key", ttl: ttl, tags: ["tag"]) { 2 } == 2)
    }

    @Test func ttlUnits() {
        #expect(Cache.TTL.milliseconds(1500).duration == .seconds(1.5))
        #expect(Cache.TTL.minutes(2) == .seconds(120))
        #expect(Cache.TTL.hours(2) == .minutes(120))
        #expect(Cache.TTL.days(2) == .hours(48))
        #expect(Cache.TTL.days(1_000_000) == .days(36_500))
    }

    // MARK: Tags

    @Test func invalidatesByTag() async throws {
        let cache = makeCache()
        func get(_ key: String, _ tags: [String], _ value: Int) async throws -> Int {
            try await cache.get(key, ttl: .minutes(1), tags: tags) { value }
        }
        _ = try await get("a", ["x", "y"], 1)
        _ = try await get("b", ["y"], 1)
        _ = try await get("c", [], 1)
        try await cache.invalidate(tags: ["x"])
        #expect(try await get("a", ["y", "x", "y"], 2) == 2)
        #expect(try await get("b", ["y"], 2) == 1)
        #expect(try await get("c", [], 2) == 1)
        try await cache.invalidate(tags: ["y", "unknown"])
        #expect(try await get("a", ["x", "y"], 3) == 3)
        #expect(try await get("b", ["y"], 3) == 3)
        try await cache.invalidate(tags: [])
        #expect(try await get("a", ["x", "y"], 4) == 3)
    }

    @Test func ignoresAValueWithOtherTags() async throws {
        let cache = makeCache()
        #expect(try await cache.get("key", ttl: .minutes(1)) { 1 } == 1)
        #expect(try await cache.get("key", ttl: .minutes(1), tags: ["tag"]) { 2 } == 2)
        #expect(try await cache.get("key", ttl: .minutes(1)) { 3 } == 3)
    }

    @Test(arguments: [true, false]) func forgetsWhatIsBeingComputed(byTag: Bool) async throws {
        let cache = makeCache()
        let (started, gate) = (Gate(), Gate())
        async let old = cache.get("key", ttl: .minutes(1), tags: ["tag"]) {
            await started.open()
            await gate.wait()
            return "old"
        }
        await started.wait()
        if byTag { try await cache.invalidate(tags: ["tag"]) } else { try await cache.remove("key") }
        // Does not wait for the outdated value, and is not replaced by it.
        #expect(try await cache.get("key", ttl: .minutes(1), tags: ["tag"]) { "new" } == "new")
        await gate.open()
        #expect(try await old == "old")
        #expect(try await cache.get("key", ttl: .minutes(1), tags: ["tag"]) { "newer" } == "new")
    }

    // MARK: Simultaneous calls

    @Test func computesOnceForSimultaneousCalls() async throws {
        let cache = makeCache()
        let count = Gate.Counter()
        let gate = Gate()
        let values = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    try await cache.get("key", ttl: .minutes(1)) {
                        await gate.wait()
                        return await count.next()
                    }
                }
            }
            try await eventually { cache.flights.waiterCount == 99 }
            await gate.open()
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(values == Array(repeating: 1, count: 100))
    }

    @Test func sharesTheErrorOfSimultaneousCalls() async throws {
        let cache = makeCache()
        let gate = Gate()
        let count = Gate.Counter()
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    do {
                        _ = try await cache.get("key", ttl: .minutes(1)) { () async throws -> Int in
                            await gate.wait()
                            _ = await count.next()
                            throw TestError()
                        }
                        return false
                    } catch { return error is TestError }
                }
            }
            try? await eventually { cache.flights.waiterCount == 9 }
            await gate.open()
            for await failed in group { #expect(failed) }
        }
        #expect(await count.next() == 2)
        #expect(try await cache.get("key", ttl: .minutes(1)) { 1 } == 1)
    }

    @Test func anotherCallTakesOverACancelledOne() async throws {
        let cache = makeCache()
        let started = Gate()
        let first = Task {
            try await cache.get("key", ttl: .minutes(1)) {
                await started.open()
                try await Task.sleep(for: .seconds(60))
                return 1
            }
        }
        await started.wait()
        let second = Task { try await cache.get("key", ttl: .minutes(1)) { 2 } }
        try await eventually { cache.flights.waiterCount == 1 }
        first.cancel()
        #expect(try await second.value == 2)
        await #expect(throws: CancellationError.self) { try await first.value }
    }

    @Test func aWaitingCallCanBeCancelled() async throws {
        let cache = makeCache()
        let (started, gate) = (Gate(), Gate())
        let first = Task {
            try await cache.get("key", ttl: .minutes(1)) {
                await started.open()
                await gate.wait()
                return 1
            }
        }
        await started.wait()
        let second = Task { try await cache.get("key", ttl: .minutes(1)) { 2 } }
        try await eventually { cache.flights.waiterCount == 1 }
        second.cancel()
        await #expect(throws: CancellationError.self) { try await second.value }
        await gate.open()
        #expect(try await first.value == 1)
    }

    @Test func survivesRandomCancellations() async throws {
        let cache = Cache(store: .memory())
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<2000 {
                group.addTask {
                    let task = Task {
                        try await cache.get("key\(index % 7)", ttl: .milliseconds(1), tags: ["tag"]) {
                            try await Task.sleep(for: .microseconds(index % 300))
                            return index % 7
                        }
                    }
                    if index % 3 == 0 { task.cancel() }
                    if index % 50 == 0 { try? await cache.invalidate(tags: ["tag"]) }
                    switch await task.result {
                    case .success(let value): #expect(value == index % 7)
                    case .failure(let error): #expect(error is CancellationError && index % 3 == 0)
                    }
                }
            }
        }
        #expect(cache.flights.waiterCount == 0)
    }

    @MainActor @Test func computesOnTheActorOfTheCaller() async throws {
        final class NotSendable { var count = 0 }
        let object = NotSendable()
        _ = try await makeCache().get("key", ttl: .minutes(1)) {
            MainActor.assertIsolated()
            object.count += 1
            return object.count
        }
        #expect(object.count == 1)
    }

    // MARK: Early expiration

    @Test func expiresEarly() async throws {
        let store = InMemoryCacheStore(clock: clock)
        func cache(_ random: Double, _ earlyExpiration: Double = 1) -> Cache {
            Cache(store: store, earlyExpiration: earlyExpiration, logger: .cacheDisabled) { random }
        }
        func reset() async {
            let entry = CacheEntry(value: Array("1".utf8), computeTime: .seconds(10), timeToLive: .seconds(20))
            await store.set(entry, for: "key", tags: [], versions: [])
        }
        await reset()
        // Early from 10 s × -ln(1 - 0.8) = 16.1 s before the expiration.
        #expect(try await cache(0.8).get("key", ttl: .minutes(1)) { 2 } == 1)
        clock.advance(by: .seconds(4))
        #expect(try await cache(0.7).get("key", ttl: .minutes(1)) { 2 } == 1)
        #expect(try await cache(0.999, 0).get("key", ttl: .minutes(1)) { 2 } == 1)
        #expect(try await cache(0.8).get("key", ttl: .minutes(1)) { 2 } == 2)
        #expect(try await cache(0).get("key", ttl: .minutes(1)) { 3 } == 2)

        // A failure does not matter yet.
        await reset()
        #expect(try await cache(0.999).get("key", ttl: .minutes(1)) { throw TestError() } == 1)
    }

    @Test func othersKeepTheValueDuringAnEarlyComputation() async throws {
        let store = InMemoryCacheStore(clock: clock)
        await store.set(
            CacheEntry(value: Array("1".utf8), computeTime: .seconds(10), timeToLive: .seconds(20)),
            for: "key", tags: [], versions: []
        )
        let cache = Cache(store: store, earlyExpiration: 1, logger: .cacheDisabled) { 0.999 }
        let (started, gate) = (Gate(), Gate())
        async let early = cache.get("key", ttl: .minutes(1)) {
            await started.open()
            await gate.wait()
            return 2
        }
        await started.wait()
        #expect(try await cache.get("key", ttl: .minutes(1)) { 3 } == 1)
        await gate.open()
        #expect(try await early == 2)
    }

    // MARK: Failures

    @Test func computesWhenTheStoreFails() async throws {
        let recorder = Recorder()
        let cache = Cache(store: FailingStore(), logger: Logger(label: "test") { _ in recorder })
        #expect(try await cache.get("secret", ttl: .minutes(1), tags: ["secret"]) { 1 } == 1)
        #expect(try await cache.get("secret", ttl: .minutes(1)) { 2 } == 2)
        #expect(recorder.lines.count == 4)
        #expect(recorder.lines.allSatisfy { $0.contains("TestError") && !$0.contains("secret") })
    }

    @Test func throwsWhenItCannotForget() async throws {
        let cache = Cache(store: FailingStore())
        let error = await #expect(throws: CacheError.self) { try await cache.invalidate(tags: ["secret"]) }
        #expect(error?.description == "The store failed with TestError")
        await #expect(throws: CacheError.self) { try await cache.remove("secret") }
        let cancelled = Cache(store: FailingStore(error: CancellationError()))
        await #expect(throws: CancellationError.self) { try await cancelled.remove("secret") }
        await #expect(throws: CancellationError.self) { try await cancelled.get("secret", ttl: .minutes(1)) { 1 } }
    }

    @Test func throwsWhatCannotBeEncoded() async throws {
        await #expect(throws: EncodingError.self) {
            try await makeCache().get("key", ttl: .minutes(1)) { Double.nan }
        }
    }
}

extension Gate {
    fileprivate actor Counter {
        private var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }
}

/// The tracer is global, so everything about it is in one test.
@Suite struct TracingTests {
    @Test func tracesComputationsOnly() async throws {
        let tracer = InMemoryTracer()
        InstrumentationSystem.bootstrap(tracer)
        let cache = Cache(store: .memory())
        let operation = "parent \(#function)"
        await withSpan(operation) { _ in
            for _ in 0..<2 { _ = try? await cache.get("secret", ttl: .minutes(1)) { 1 } }
            _ = try? await cache.get("other", ttl: .minutes(1)) { () async throws -> Int in
                withSpan("child") { _ in }
                throw TestError()
            }
        }
        let parent = try #require(tracer.finishedSpans.first { $0.operationName == operation })
        let spans = tracer.finishedSpans.filter { $0.parentSpanID == parent.spanID }
        #expect(spans.map(\.operationName) == ["cache compute", "cache compute"])
        let failed = try #require(spans.last)
        #expect(failed.status?.code == .error)
        #expect(failed.errors.isEmpty)
        #expect(failed.attributes.get("error.type") == "TestError".toSpanAttribute())
        #expect(tracer.finishedSpans.contains { $0.operationName == "child" && $0.parentSpanID == failed.spanID })
        #expect(!"\(spans.map(\.attributes))".contains("secret"))
    }
}
