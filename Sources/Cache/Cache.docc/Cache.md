# ``Cache``

Remember what is expensive to compute.

## Overview

A ``Cache/Cache`` returns the value of a key, and computes it if it is missing. Simultaneous calls compute it only once, and tags invalidate several values together.

```swift
import Cache

let cache = Cache(store: .memory(maxEntries: 10_000))

let report = try await cache.get("report:\(id)", ttl: .minutes(10), tags: ["user:\(userID)"]) {
    try await buildReport(id)
}

try await cache.invalidate(tags: ["user:\(userID)"])
```

The `CacheValkey` and `CachePostgres` products of the package keep the values in Valkey and Postgres. A ``TieredCacheStore`` adds copies in memory in front of them. The `CacheLock` product lets a single server compute a value at a time.

## Topics

### Caching

- ``Cache/Cache``
- ``CacheError``

### Storing

- ``InMemoryCacheStore``
- ``FileCacheStore``
- ``TieredCacheStore``
- ``CacheStore``
- ``CacheEntry``
