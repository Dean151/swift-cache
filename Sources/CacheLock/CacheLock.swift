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
@_exported import Cache
public import Lock
public import Logging

extension Cache {
    /// Creates a cache that can lock keys, so that only one server computes a
    /// value at a time.
    ///
    /// Only the calls to ``get(_:ttl:tags:lockedFor:isolation:_:)`` use the locks.
    ///
    /// - Parameters:
    ///   - store: Where the values are kept. It must be shared by the servers,
    ///     like `locks`.
    ///   - locks: What locks the keys, which then start with `cache:`.
    ///   - earlyExpiration: How eagerly values are computed again before they
    ///     expire. Above 1 is earlier, below 1 is later, and 0 waits for the
    ///     expiration.
    ///   - logger: Logs the failures that `get` recovers from, such as those of
    ///     the store and of the locks. Nothing is logged by default.
    public init(
        store: some CacheStore, locks: LockFactory, earlyExpiration: Double = 1, logger: Logger = .cacheDisabled
    ) {
        self.init(
            store: store, earlyExpiration: earlyExpiration, logger: logger, locks: FactoryLocks(factory: locks)
        ) { .random(in: 0..<1) }
    }

    /// Returns the value of `key`, and computes it if it is missing, on a single
    /// server at a time.
    ///
    /// This is for values that are expensive to compute: it adds a few requests
    /// when the value is missing. Otherwise, it is the same as `get` without
    /// `lockedFor`.
    ///
    /// The lock only avoids useless work. If another server takes longer than
    /// `duration`, or if locks fail, the value is computed anyway.
    ///
    /// - Parameters:
    ///   - key: What identifies the value.
    ///   - ttl: How long to keep the value.
    ///   - tags: What `invalidate(tags:)` can find the value with. Always use the
    ///     same tags for a key.
    ///   - duration: How long to wait for another server, and how long others
    ///     wait for this one. Choose more than `compute` usually takes. The cache
    ///     must have been created with locks.
    ///   - isolation: The actor to compute on, which is the one of the caller.
    ///   - compute: Computes the value. It must not get the same key.
    /// - Throws: The error of `compute`, an `EncodingError`, or a
    ///   `CancellationError`.
    public func get<Value: Codable>(
        _ key: String,
        ttl: TTL,
        tags: [String] = [],
        lockedFor duration: Duration,
        isolation: isolated (any Actor)? = #isolation,
        _ compute: () async throws -> Value
    ) async throws -> Value {
        try await get(key, ttl: ttl, tags: tags, lockDuration: duration, isolation: isolation, compute)
    }
}

/// The lock is not renewed, and `compute` is not cancelled if it is lost: a value
/// computed twice is better than one never computed.
struct FactoryLocks: CacheLocks {
    let factory: LockFactory

    func acquire(_ key: String, for duration: Duration, waiting: Bool) async throws -> CacheLockOutcome {
        // The prefix avoids the locks that the caller may have for the same key.
        guard let lock = try await factory.tryAcquire(
            "cache:" + key, ttl: .init(duration), waitingUpTo: waiting ? duration : .zero
        ) else { return .busy }
        return .acquired {
            do {
                try await lock.release()
                return true
            } catch LockError.lost {
                return false
            }
        }
    }
}
#endif
