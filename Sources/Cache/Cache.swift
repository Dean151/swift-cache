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
public import Logging
import Tracing

/// Remembers what is expensive to compute.
///
/// ```swift
/// let cache = Cache(store: .memory(maxEntries: 10_000))
///
/// let report = try await cache.get("report:\(id)", ttl: .minutes(10), tags: ["user:\(userID)"]) {
///     try await buildReport(id)
/// }
///
/// try await cache.invalidate(tags: ["user:\(userID)"])
/// ```
///
/// Create one cache and share it: simultaneous calls only wait for each other
/// within the same cache and its copies.
///
/// Stores keep keys, tags and values as they are. Never put a secret in them.
///
/// Logs, errors and spans never contain keys, tags or values. Each computation
/// is a `cache compute` span.
public struct Cache: Sendable {
    private let store: any CacheStore
    private let earlyExpiration: Double
    private let logger: Logger
    private let locks: (any CacheLocks)?
    private let random: @Sendable () -> Double
    /// Internal for the tests.
    let flights = Flights()

    /// - Parameters:
    ///   - store: Where the values are kept.
    ///   - earlyExpiration: How eagerly values are computed again before they
    ///     expire, so that servers do not all do it at the same time. Above 1
    ///     is earlier, below 1 is later, and 0 waits for the expiration.
    ///   - logger: Logs the failures that ``get(_:ttl:tags:isolation:_:)``
    ///     recovers from, such as those of the store. Nothing is logged by
    ///     default, and a cache that fails is then only slow.
    public init(store: some CacheStore, earlyExpiration: Double = 1, logger: Logger = .cacheDisabled) {
        self.init(store: store, earlyExpiration: earlyExpiration, logger: logger, locks: nil) { .random(in: 0..<1) }
    }

    package init(
        store: some CacheStore, earlyExpiration: Double, logger: Logger, locks: (any CacheLocks)? = nil,
        random: @escaping @Sendable () -> Double
    ) {
        precondition(earlyExpiration >= 0, "The early expiration cannot be negative")
        self.store = store
        self.earlyExpiration = earlyExpiration
        self.logger = logger
        self.locks = locks
        self.random = random
    }

    /// Returns the value of `key`, and computes it if it is missing.
    ///
    /// When several calls miss the same key at the same time, one computes and
    /// the others wait for its value, or its error. If the one that computes is
    /// cancelled, another takes over.
    ///
    /// A store that fails is the same as an empty one: the value is computed.
    /// A value that can no longer be decoded, because its type has changed, is
    /// computed too.
    ///
    /// - Parameters:
    ///   - key: What identifies the value.
    ///   - ttl: How long to keep the value. It is not kept if this is not
    ///     positive.
    ///   - tags: What ``invalidate(tags:)`` can find the value with. Always use
    ///     the same tags for a key: a value kept with others is ignored.
    ///   - isolation: The actor to compute on, which is the one of the caller.
    ///   - compute: Computes the value. It must not get the same key, or it
    ///     would wait for itself.
    /// - Throws: The error of `compute`, an `EncodingError`, or a
    ///   `CancellationError`.
    public func get<Value: Codable>(
        _ key: String,
        ttl: TTL,
        tags: [String] = [],
        isolation: isolated (any Actor)? = #isolation,
        _ compute: () async throws -> Value
    ) async throws -> Value {
        try await get(key, ttl: ttl, tags: tags, lockDuration: nil, isolation: isolation, compute)
    }

    /// - Parameter lockDuration: How long to lock the key for other servers, and
    ///   to wait for them.
    package func get<Value: Codable>(
        _ key: String, ttl: TTL, tags: [String], lockDuration: Duration?,
        isolation: isolated (any Actor)? = #isolation, _ compute: () async throws -> Value
    ) async throws -> Value {
        let tags = Set(tags).sorted()
        let (entry, isReadable) = try await read(key, tags: tags)

        if let entry, let value: Value = decode(entry.value) {
            let draw = random()
            guard expiresEarly(entry, draw), let flight = flights.leadIfIdle(key, tags: tags) else { return value }
            do {
                let lock = try await lock(key, for: lockDuration, waiting: false)
                // Another server is already computing it.
                if case .busy = lock {
                    flights.finish(flight, .abandoned)
                    return value
                }
                do {
                    let result: Value
                    // Another server may have just computed it.
                    if let latest = try await read(key, tags: tags, skippingMemory: true).entry,
                        !expiresEarly(latest, draw), let value: Value = decode(latest.value)
                    {
                        flights.finish(flight, .value(latest.value))
                        result = value
                    } else {
                        result = try await lead(
                            flight, key: key, ttl: ttl, tags: tags, isolation: isolation, compute
                        )
                    }
                    await release(lock)
                    return result
                } catch {
                    await release(lock)
                    throw error
                }
            } catch {
                // Does nothing if `lead` has finished it.
                flights.finish(flight, .abandoned)
                if Task.isCancelled { throw error }
                logger.warning("Early computation failed, the value is still valid", metadata: metadata(error))
                return value
            }
        }

        while true {
            try Task.checkCancellation()
            switch await flights.join(key, tags: tags) {
            case .lead(let flight):
                func finish(with entry: CacheEntry?) -> Value? {
                    guard let entry, let value: Value = decode(entry.value) else { return nil }
                    flights.finish(flight, .value(entry.value))
                    return value
                }
                do {
                    // Another call may have stored the value since the first read.
                    if isReadable, let value = finish(with: try await read(key, tags: tags).entry) { return value }
                    let lock = try await lock(key, for: lockDuration, waiting: true)
                    do {
                        let result: Value
                        // And another server, while this one waited.
                        if isReadable, lockDuration != nil,
                            let value = finish(with: try await read(key, tags: tags).entry)
                        {
                            result = value
                        } else {
                            result = try await lead(
                                flight, key: key, ttl: ttl, tags: tags, isolation: isolation, compute
                            )
                        }
                        await release(lock)
                        return result
                    } catch {
                        await release(lock)
                        throw error
                    }
                } catch {
                    // Does nothing if `lead` has finished it.
                    flights.finish(flight, .abandoned)
                    throw error
                }
            case .finished(.value(let bytes)):
                // Fails if the other call wanted another type.
                if let value: Value = decode(bytes) { return value }
            case .finished(.failure(let error)):
                throw error
            case .finished(.abandoned):
                break
            }
        }
    }

    /// Forgets the value of `key`.
    ///
    /// If another server is computing the value at this moment, it can still
    /// store it. ``invalidate(tags:)`` does not have this limit.
    ///
    /// - Throws: ``CacheError/storeUnavailable(_:)`` if the store fails, or a
    ///   `CancellationError`. The value may still be there.
    public func remove(_ key: String) async throws {
        flights.detach { $0.key == key }
        try await throwing { try await store.remove(key) }
    }

    /// Forgets all the values that have at least one of `tags`, including those
    /// being computed at this moment.
    ///
    /// - Throws: ``CacheError/storeUnavailable(_:)`` if the store fails, or a
    ///   `CancellationError`. The values may still be there: try again.
    public func invalidate(tags: [String]) async throws {
        let tags = Set(tags)
        guard !tags.isEmpty else { return }
        flights.detach { !tags.isDisjoint(with: $0.tags) }
        try await throwing { try await store.invalidate(tags: tags.sorted()) }
    }

    private func throwing(_ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            // Clients have their own errors for this, but it is not a failure.
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw CacheError.storeUnavailable(error)
        }
    }

    /// Descriptions could contain a key: only the type is logged.
    private func metadata(_ error: any Error) -> Logger.Metadata {
        ["error.type": "\(type(of: error))"]
    }

    /// Locks `key` for other servers, and returns `nil` if there is no lock to
    /// take or if it fails.
    ///
    /// Locks only avoid useless work: the value is also computed without them.
    private func lock(
        _ key: String, for duration: Duration?, waiting: Bool
    ) async throws -> CacheLockOutcome? {
        guard let duration, duration > .zero else { return nil }
        guard let locks else {
            logger.warning("This cache has no locks")
            return nil
        }
        return try await recovering("Cache lock failed") {
            try await locks.acquire(key, for: duration, waiting: waiting)
        }
    }

    private func release(_ lock: CacheLockOutcome?) async {
        guard case .acquired(let release) = lock else { return }
        do {
            if try await !release() { logger.notice("The lock expired before the end of the computation") }
        } catch {
            logger.warning("Cache lock not released, it will expire", metadata: metadata(error))
        }
    }

    /// Computes and stores the value, and always finishes the flight.
    private func lead<Value: Codable>(
        _ flight: Flights.ID, key: String, ttl: TTL, tags: [String], isolation: isolated (any Actor)?,
        _ compute: () async throws -> Value
    ) async throws -> Value {
        do {
            // Read before computing: if a tag is invalidated in the meantime,
            // the value will be stored with a version that is already outdated.
            let versions = try await recovering { () async throws -> [String]? in
                tags.isEmpty || ttl.duration <= .zero ? [] : try await store.versions(of: tags, ttl: ttl.duration)
            }
            let start = ContinuousClock.now
            let value = try await traced(isolation: isolation, compute)
            let entry = CacheEntry(
                value: Array(try JSONEncoder().encode(value)),
                computeTime: start.duration(to: .now),
                timeToLive: ttl.duration
            )
            if let versions, ttl.duration > .zero, flights.isCurrent(flight) {
                do {
                    try await store.set(entry, for: key, tags: tags, versions: versions)
                } catch {
                    if !Task.isCancelled { logger.warning("Cache store failed", metadata: metadata(error)) }
                }
            }
            flights.finish(flight, .value(entry.value))
            return value
        } catch {
            let isCancelled = Task.isCancelled || error is CancellationError
            flights.finish(flight, isCancelled ? .abandoned : .failure(error))
            throw error
        }
    }

    /// Runs `compute` in a span. By itself, `withSpan` would record the
    /// description of errors, which can contain anything.
    private func traced<Value>(
        isolation: isolated (any Actor)?, _ compute: () async throws -> Value
    ) async throws -> Value {
        let span = startSpan("cache compute")
        defer { span.end() }
        do {
            return try await ServiceContext.withValue(span.context, isolation: isolation) { try await compute() }
        } catch {
            span.attributes["error.type"] = "\(type(of: error))"
            span.setStatus(SpanStatus(code: .error))
            throw error
        }
    }

    /// - Parameter skippingMemory: Whether to ignore the copies in memory, which
    ///   can be older than the value of the shared store.
    private func read(
        _ key: String, tags: [String], skippingMemory: Bool = false
    ) async throws -> (entry: CacheEntry?, isReadable: Bool) {
        let result = try await recovering { () async throws -> CacheEntry?? in
            if skippingMemory, let store = store as? TieredCacheStore {
                return .some(try await store.sharedEntry(for: key, tags: tags))
            }
            return .some(try await store.entry(for: key, tags: tags))
        }
        return (result ?? nil, result != nil)
    }

    /// Returns `nil` and reports the error if the store fails.
    private func recovering<Result: Sendable>(
        _ message: Logger.Message = "Cache store failed", _ body: () async throws -> Result?
    ) async throws -> Result? {
        do {
            return try await body()
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            logger.warning(message, metadata: metadata(error))
            return nil
        }
    }

    private func decode<Value: Decodable>(_ bytes: [UInt8]) -> Value? {
        try? JSONDecoder().decode(Value.self, from: Data(bytes))
    }

    /// The probability grows as the expiration approaches, and with the time it
    /// takes to compute the value.
    ///
    /// - Parameter draw: A random number from 0 to 1, excluded.
    ///
    /// This is the XFetch algorithm, from "Optimal Probabilistic Cache Stampede
    /// Prevention" (Vattani, Chierichetti and Lowenstein, 2015).
    private func expiresEarly(_ entry: CacheEntry, _ draw: Double) -> Bool {
        guard earlyExpiration > 0 else { return false }
        return entry.timeToLive / .seconds(1)
            <= entry.computeTime / .seconds(1) * earlyExpiration * -log(1 - draw)
    }
}

extension Cache {
    /// How long a value is kept.
    public struct TTL: Sendable, Hashable {
        public let duration: Duration

        /// Durations are limited to a hundred years.
        public init(_ duration: Duration) {
            self.duration = min(duration, .seconds(100 * 365 * 86_400))
        }

        public static func milliseconds(_ count: Int) -> TTL { TTL(.milliseconds(count)) }
        public static func seconds(_ count: Int) -> TTL { TTL(.seconds(count)) }
        public static func minutes(_ count: Int) -> TTL { TTL(.seconds(count) * 60) }
        public static func hours(_ count: Int) -> TTL { TTL(.seconds(count) * 3600) }
        public static func days(_ count: Int) -> TTL { TTL(.seconds(count) * 86_400) }
    }
}

/// Why a cache could not forget values.
///
/// The description never contains keys or tags, so it can be logged.
public enum CacheError: Error, Sendable {
    /// The store failed, with its own error. Outdated values can still be
    /// returned until they expire, so try again.
    case storeUnavailable(any Error)
}

extension CacheError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .storeUnavailable(let error): "The store failed with \(type(of: error))"
        }
    }
}

extension Logger {
    /// The default logger of the library, which discards everything.
    public static var cacheDisabled: Logger {
        Logger(label: "swift-cache", factory: { _ in SwiftLogNoOpLogHandler() })
    }
}
