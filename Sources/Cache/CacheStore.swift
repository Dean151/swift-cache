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

/// A value in a ``CacheStore``.
public struct CacheEntry: Sendable, Hashable {
    /// The encoded value.
    public var value: [UInt8]
    /// How long it took to compute the value.
    public var computeTime: Duration
    /// How long the value has left.
    public var timeToLive: Duration

    public init(value: [UInt8], computeTime: Duration, timeToLive: Duration) {
        self.value = value
        self.computeTime = computeTime
        self.timeToLive = timeToLive
    }
}

/// Where values are kept.
///
/// Conform your own type to use another database.
///
/// Stores do not search for the values of a tag. Instead, each tag has a
/// version, and each entry remembers the versions of its tags. Invalidating a
/// tag forgets its version, so the entries that have it no longer match.
///
/// Tags are always sorted and without duplicates.
public protocol CacheStore: Sendable {
    /// Returns the entry of `key`, unless it has expired or was not stored with
    /// the current versions of exactly these tags.
    func entry(for key: String, tags: [String]) async throws -> CacheEntry?

    /// Returns the version of each tag, in the same order.
    ///
    /// A tag without a version gets a new one, which must never have been used:
    /// a random one, and not a counter. Two simultaneous calls must return the
    /// same one.
    ///
    /// - Parameter ttl: How long the versions have to be kept at least.
    func versions(of tags: [String], ttl: Duration) async throws -> [String]

    /// Stores an entry, until its time to live has passed.
    ///
    /// - Parameter versions: What ``versions(of:ttl:)`` returned before the
    ///   value was computed. They may be outdated since.
    func set(_ entry: CacheEntry, for key: String, tags: [String], versions: [String]) async throws

    /// Removes the entry of `key`.
    func remove(_ key: String) async throws

    /// Forgets the versions of `tags`.
    func invalidate(tags: [String]) async throws
}

package func makeVersion() -> String {
    String(UInt64.random(in: .min ... .max), radix: 36)
}
