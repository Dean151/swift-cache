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
@_exported import Cache
public import Valkey

/// Keeps values in Valkey, or Redis 7 and later.
///
/// Values and tags expire by themselves, and can be evicted at any time without
/// bringing back an invalidated value. Valkey measures the time, so the clocks
/// of the servers do not matter.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
public struct ValkeyCacheStore<Client: ValkeyClientProtocol>: CacheStore {
    private let client: Client
    private let prefix: String

    /// - Parameters:
    ///   - client: A `ValkeyClient`, a `ValkeyClusterClient` or a connection.
    ///     Clients only answer while they run.
    ///   - prefix: What the keys start with in Valkey.
    public init(_ client: Client, prefix: String = "cache:") {
        self.client = client
        self.prefix = prefix
    }

    // Each command has a single key, because those of a cluster can be on
    // different nodes.

    public func entry(for key: String, tags: [String]) async throws -> CacheEntry? {
        var commands: [any ValkeyCommand] = [GET(valueKey(key)), PTTL(valueKey(key))]
        for tag in tags { commands.append(GET(tagKey(tag))) }
        let replies = try await execute(commands)
        let timeToLive = try replies[1].decode(as: Int.self)
        guard let bytes = try replies[0].decode(as: RESPBulkString?.self), timeToLive > 0,
            let stored = StoredValue(Array(bytes))
        else { return nil }
        let versions = try replies.dropFirst(2).map { try $0.decode(as: String?.self) }
        guard versions == stored.versions else { return nil }
        return CacheEntry(
            value: stored.value, computeTime: .milliseconds(stored.computeTime),
            timeToLive: .milliseconds(timeToLive)
        )
    }

    public func versions(of tags: [String], ttl: Duration) async throws -> [String] {
        let new = tags.map { _ in makeVersion() }
        let replies = try await execute(
            zip(tags, new).map { tag, version in
                SET(tagKey(tag), value: version, condition: .nx, get: true, expiration: .milliseconds(ttl.milliseconds))
            }
        )
        // Valkey answers with the version that was already there.
        return try zip(replies, new).map { try $0.decode(as: String?.self) ?? $1 }
    }

    public func set(_ entry: CacheEntry, for key: String, tags: [String], versions: [String]) async throws {
        let stored = StoredValue(
            computeTime: entry.computeTime.milliseconds, versions: versions, value: entry.value
        )
        let ttl = entry.timeToLive.milliseconds
        var commands: [any ValkeyCommand] = [
            SET(valueKey(key), value: stored.bytes, expiration: .milliseconds(ttl))
        ]
        // A version must live as long as the values that have it.
        for tag in tags { commands.append(PEXPIRE(tagKey(tag), milliseconds: ttl, condition: .gt)) }
        _ = try await execute(commands)
    }

    public func remove(_ key: String) async throws {
        _ = try await client.del(keys: [valueKey(key)])
    }

    public func invalidate(tags: [String]) async throws {
        _ = try await execute(tags.map { DEL(keys: [tagKey($0)]) })
    }

    private func valueKey(_ key: String) -> ValkeyKey { ValkeyKey("\(prefix)value:\(key)") }
    private func tagKey(_ tag: String) -> ValkeyKey { ValkeyKey("\(prefix)tag:\(tag)") }

    /// Sends all the commands at once.
    private func execute(_ commands: [any ValkeyCommand]) async throws -> [RESPToken] {
        guard !commands.isEmpty else { return [] }
        return try await client.execute(commands).map { try $0.get() }
    }
}
#endif
