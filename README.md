# swift-cache

[![](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FDean151%2Fswift-cache%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/Dean151/swift-cache)
[![](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FDean151%2Fswift-cache%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/Dean151/swift-cache)

Remember what is expensive to compute, in Swift.

- **One call**: `get` returns the value, or computes and keeps it.
- **No stampede**: simultaneous calls compute a value once, and servers do not
  all compute it again when it expires.
- **Tags**: invalidate all the values of a user at once, even those being
  computed.
- **Memory, files, Valkey or Postgres**: with copies in memory in front of a shared store.
- **Any framework, or none**: nothing depends on Vapor or Hummingbird.

## Products

| Product | Contains | Trait |
| --- | --- | --- |
| `Cache` | `Cache`, `InMemoryCacheStore`, `FileCacheStore`, `TieredCacheStore` | |
| `CacheValkey` | `ValkeyCacheStore` | `Valkey` |
| `CachePostgres` | `PostgresCacheStore` | `Postgres` |
| `CacheLock` | One computation at a time for all your servers | `Lock` |

## Requirements

- Swift **6.1** or later (Swift 6 language mode)
- Linux, macOS 14+, iOS 17+, tvOS 17+, visionOS 1+
- `CacheValkey` needs Valkey, or Redis 7 and later, and macOS 15+, iOS 18+,
  tvOS 18+ or visionOS 2+, like valkey-swift

## Installation

```swift
dependencies: [
    .package(
        url: "https://github.com/Dean151/swift-cache.git", from: "0.1.0",
        traits: ["Valkey"]
    ),
],
targets: [
    .target(
        name: "MyServer",
        dependencies: [
            .product(name: "Cache", package: "swift-cache"),
            .product(name: "CacheValkey", package: "swift-cache"),
        ]
    ),
]
```

Without their trait, `CacheValkey`, `CachePostgres` and `CacheLock` are empty.

## Usage

```swift
import Cache
import CacheValkey

let cache = Cache(store: .tiered(.memory(maxEntries: 10_000), ValkeyCacheStore(valkey)))

let report = try await cache.get("report:\(id)", ttl: .minutes(10), tags: ["user:\(userID)"]) {
    try await buildReport(id)
}

try await cache.invalidate(tags: ["user:\(userID)"])
```

- Values are `Codable`, and kept as JSON. One that can no longer be decoded,
  because its type has changed, is computed again.
- The closure runs on the actor of the caller, and can use what is not
  `Sendable`. It must not get the same key, or it would wait for itself.
- `remove(key)` forgets a single value.
- Create one `Cache` and share it: calls only wait for each other within the
  same one.

**Never put a secret in a key, a tag or a value**: stores keep them as they are.

### Vapor

Vapor has a `Cache` too. In files that import both, say which one you want:

```swift
import Vapor
import struct Cache.Cache
```

## Simultaneous calls

When several calls miss the same key, one computes and the others wait for its
value, or its error. If its task is cancelled, another takes over.

This is within a process: several servers can compute the same value at the same
time. To make it rare, a value can be computed again shortly before it expires,
by one call at random, while the others still get the current value. The longer
it takes to compute, the earlier this happens. If it fails, the current value is
returned.

`Cache(store:earlyExpiration:)` changes how early: 1 by default, more is
earlier, and 0 waits for the expiration.

### Across servers

For a value that is really expensive, let a single server compute it, with
[swift-lock](https://github.com/Dean151/swift-lock) and the `Lock` trait:

```swift
import CacheLock
import Lock
import LockValkey

let cache = Cache(store: store, locks: LockFactory(store: ValkeyLockStore(client: valkey)))

let report = try await cache.get("report:\(id)", ttl: .hours(1), lockedFor: .seconds(30)) {
    try await buildReport(id)
}
```

- The other servers wait for the value, up to `lockedFor`, then compute it
  anyway. Choose more than it usually takes.
- The lock only avoids useless work: if it fails, the value is computed.
- During an early computation, nobody waits: the others get the current value.
- Without `lockedFor`, nothing is locked. A lock adds a few requests each time the
  value is missing, which most values are not worth.

## Tags

A value computed from data read before an invalidation is never returned after
it, even if another server was computing it at this moment. Only copies in memory
can last a little longer, see [Tiered](#tiered). `remove` does not have this
guarantee between servers: prefer tags for data that changes.

Always use the same tags for a key: a value kept with others is ignored.

## Stores

### Memory

`.memory(maxEntries:)` is for tests, and servers with a single instance. It
removes the least recently used values first. It limits their number and not
their size. Tests can control the time with `InMemoryCacheStore(clock:)`.

### Files

```swift
let store = FileCacheStore(directory: "/var/cache/my-server")
```

For command-line tools, or the processes of a single machine. Values survive a
restart, and only the current user can read them.

- Call `deleteExpired()` from time to time, for example every hour: files do not
  expire by themselves, and nothing limits the size of the directory.
- Do not put anything else in the directory, and use a local one.
- `.tiered(.memory(), .files(in: directory))` avoids most reads.

### Valkey

```swift
let store = ValkeyCacheStore(valkey)
```

Takes a `ValkeyClient`, a `ValkeyClusterClient` or a connection. Everything
expires by itself, and Valkey can evict any key: an invalidated value never
comes back. Tags make each read a little longer, not the number of round trips.

### Postgres

```swift
import CachePostgres

let store = PostgresCacheStore(postgres)
try await store.createTables()
```

For servers that already have Postgres 12 or later, and values that take much
longer to compute than a query. Call `deleteExpired()` from time to time, for
example every hour: Postgres does not expire rows by itself.

`createTables()` creates `UNLOGGED` tables, which are faster but emptied if
Postgres crashes. If you prefer a migration:

```sql
CREATE UNLOGGED TABLE cache (
    key text PRIMARY KEY,
    value bytea NOT NULL,
    compute_time bigint NOT NULL,
    versions text[] NOT NULL,
    expires_at bigint NOT NULL
);
CREATE UNLOGGED TABLE cache_tags (
    tag text PRIMARY KEY,
    version text NOT NULL,
    expires_at bigint NOT NULL
);
```

### Tiered

```swift
let store = TieredCacheStore(.memory(), ValkeyCacheStore(valkey), memoryTTL: .seconds(10))
```

Each server keeps copies in its memory, which avoids most requests to Valkey. It
also works with files and Postgres.

The server that invalidates or removes a value sees it at once, but **the others
can return their copy for up to `memoryTTL`**, 10 seconds by default. Lower it,
or use Valkey alone, for what cannot wait.

### Your own

Conform a type to `CacheStore`.

## Errors

- `get` only throws the errors of your closure, an `EncodingError` or a
  `CancellationError`. When the store fails, the value is computed.
- `invalidate` and `remove` throw `CacheError.storeUnavailable`: outdated values
  can still be there, so try again.

## Logs and traces

- Pass a `logger` to know when the store or a lock fails. Nothing is logged by default,
  and a cache that fails is then only slow.
- Each computation is a `cache compute` span of
  [swift-distributed-tracing](https://github.com/apple/swift-distributed-tracing).
- Logs and spans never contain keys, tags or values.

## Demo

The `CacheDemo` target plays two servers that share a Valkey, and shows what
each of them computes:

```sh
docker run -d --rm -p 6379:6379 valkey/valkey:8-alpine
swift run --enable-all-traits CacheDemo
```

To use another server, put `VALKEY_HOST` and `VALKEY_PORT` in a git-ignored
`.env` file (see `Demo/CacheDemo/main.swift`).

## Contributions

Issues and PRs welcome. Run every test, servers included, with:

```sh
docker run -d --rm -p 6379:6379 valkey/valkey:8-alpine
docker run -d --rm -p 5432:5432 -e POSTGRES_PASSWORD=postgres postgres:17-alpine
VALKEY_HOST=localhost POSTGRES_HOST=localhost swift test --enable-all-traits
```

Without these variables, the tests of Valkey and Postgres are skipped.

## License

[MIT](LICENSE) © Thomas Durand.
