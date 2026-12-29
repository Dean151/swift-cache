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
@_exported import Cache
import Foundation
public import Logging
public import PostgresNIO

/// Keeps values in two tables of Postgres 12 and later.
///
/// Create the tables with ``createTables()`` or your own migration, and call
/// ``deleteExpired()`` from time to time, because Postgres does not expire rows
/// by itself.
///
/// Postgres measures the time, so the clocks of the servers do not matter.
public struct PostgresCacheStore: CacheStore {
    /// How long versions outlive their values, because these are only stored
    /// once computed. After that, a value would only be computed again.
    private static let margin = 3_600_000

    private let client: PostgresClient
    private let table: String
    private let tagsTable: String
    private let logger: Logger?

    /// - Parameters:
    ///   - client: The client, which only answers while it runs.
    ///   - table: The name of the table of values. The one of tags is the same,
    ///     followed by `_tags`.
    ///   - logger: Logs the queries.
    public init(_ client: PostgresClient, table: String = "cache", logger: Logger? = nil) {
        self.client = client
        self.table = Self.quote(table)
        self.tagsTable = Self.quote(table + "_tags")
        self.logger = logger
    }

    /// Creates the tables, unless they exist.
    ///
    /// They are `UNLOGGED`: much faster to write, but emptied if Postgres
    /// crashes, and absent from replicas.
    public func createTables() async throws {
        try await run(
            """
            CREATE UNLOGGED TABLE IF NOT EXISTS \(unescaped: table) (
                key text PRIMARY KEY,
                value bytea NOT NULL,
                compute_time bigint NOT NULL,
                versions text[] NOT NULL,
                expires_at bigint NOT NULL
            )
            """
        )
        try await run(
            """
            CREATE UNLOGGED TABLE IF NOT EXISTS \(unescaped: tagsTable) (
                tag text PRIMARY KEY,
                version text NOT NULL,
                expires_at bigint NOT NULL
            )
            """
        )
    }

    /// Deletes the rows that nobody can use anymore, for example every hour.
    public func deleteExpired() async throws {
        try await run("DELETE FROM \(unescaped: table) WHERE expires_at <= \(unescaped: Self.clock)")
        // Never waits for a tag, so that this cannot be part of a deadlock.
        try await run(
            """
            DELETE FROM \(unescaped: tagsTable) WHERE tag IN (
                SELECT tag FROM \(unescaped: tagsTable) WHERE expires_at <= \(unescaped: Self.clock)
                FOR UPDATE SKIP LOCKED
            )
            """
        )
    }

    public func entry(for key: String, tags: [String]) async throws -> CacheEntry? {
        // A tag without a version is null, which is not equal to any version.
        let rows = try await client.query(
            """
            SELECT value, compute_time, expires_at - \(unescaped: Self.clock)
            FROM \(unescaped: table)
            WHERE key = \(key) AND expires_at > \(unescaped: Self.clock) AND versions = ARRAY(
                SELECT t.version
                FROM unnest(\(tags)::text[]) WITH ORDINALITY AS u (tag, position)
                LEFT JOIN \(unescaped: tagsTable) AS t ON t.tag = u.tag
                ORDER BY u.position
            )
            """,
            logger: logger
        )
        var entry: CacheEntry?
        for try await (value, computeTime, timeToLive) in rows.decode((Data, Int, Int).self) {
            entry = CacheEntry(
                value: Array(value), computeTime: .milliseconds(computeTime), timeToLive: .milliseconds(timeToLive)
            )
        }
        return entry
    }

    public func versions(of tags: [String], ttl: Duration) async throws -> [String] {
        guard !tags.isEmpty else { return [] }
        // Most versions already exist, and reading does not lock them.
        let needed = ttl.milliseconds + Self.margin
        let current = try await versions(
            """
            SELECT tag, version FROM \(unescaped: tagsTable)
            WHERE tag = ANY(\(tags)) AND expires_at >= \(unescaped: Self.clock) + \(needed)::bigint
            """
        )
        if current.count == tags.count { return tags.compactMap { current[$0] } }

        // Twice as long as needed, so that the next calls only have to read.
        // Tags are always locked in the same order, to avoid deadlocks.
        let new = tags.map { _ in makeVersion() }
        let updated = try await versions(
            """
            INSERT INTO \(unescaped: tagsTable) AS t (tag, version, expires_at)
            SELECT u.tag, u.version, \(unescaped: Self.clock) + \(2 * needed)::bigint
            FROM unnest(\(tags)::text[], \(new)::text[]) WITH ORDINALITY AS u (tag, version, position)
            ORDER BY u.position
            ON CONFLICT (tag) DO UPDATE SET expires_at = greatest(t.expires_at, excluded.expires_at)
            RETURNING tag, version
            """
        )
        guard updated.count == tags.count else { throw PostgresCacheError.noRow }
        return tags.compactMap { updated[$0] }
    }

    public func set(_ entry: CacheEntry, for key: String, tags: [String], versions: [String]) async throws {
        try await run(
            """
            INSERT INTO \(unescaped: table) (key, value, compute_time, versions, expires_at)
            VALUES (\(key), \(Data(entry.value)), \(entry.computeTime.milliseconds), \(versions),
                \(unescaped: Self.clock) + \(entry.timeToLive.milliseconds)::bigint)
            ON CONFLICT (key) DO UPDATE SET (value, compute_time, versions, expires_at)
                = (excluded.value, excluded.compute_time, excluded.versions, excluded.expires_at)
            """
        )
    }

    public func remove(_ key: String) async throws {
        try await run("DELETE FROM \(unescaped: table) WHERE key = \(key)")
    }

    public func invalidate(tags: [String]) async throws {
        // The same order as in `versions`.
        try await run(
            """
            WITH locked AS MATERIALIZED (
                SELECT t.tag
                FROM unnest(\(tags)::text[]) WITH ORDINALITY AS u (tag, position)
                JOIN \(unescaped: tagsTable) AS t ON t.tag = u.tag
                ORDER BY u.position
                FOR UPDATE OF t
            )
            DELETE FROM \(unescaped: tagsTable) WHERE tag IN (SELECT tag FROM locked)
            """
        )
    }

    private func versions(_ query: PostgresQuery) async throws -> [String: String] {
        var versions: [String: String] = [:]
        for try await (tag, version) in try await client.query(query, logger: logger).decode((String, String).self) {
            versions[tag] = version
        }
        return versions
    }

    private func run(_ query: PostgresQuery) async throws {
        for try await _ in try await client.query(query, logger: logger) {}
    }

    private static func quote(_ name: String) -> String {
        "\"" + name.split(separator: "\"", omittingEmptySubsequences: false).joined(separator: "\"\"") + "\""
    }

    /// The time in milliseconds. Unlike `now()`, not the start of the
    /// transaction.
    private static let clock = "floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"
}

public enum PostgresCacheError: Error, Sendable {
    /// The table of tags did not accept a row, probably because of a trigger.
    case noRow
}
#endif
