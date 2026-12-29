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

#if Valkey && Lock
import CacheLock
import CacheValkey
import Foundation
import Lock
import LockValkey
import Logging
import Valkey

// Plays two servers that share a Valkey, and shows what each of them computes.
// The settings are optional. Keep them in a local, git-ignored `.env` file:
//
//     VALKEY_HOST=localhost
//     VALKEY_PORT=6379
//
// then run `set -a; source .env; set +a; swift run --enable-all-traits CacheDemo`.

let environment = ProcessInfo.processInfo.environment
let logger = Logger(label: "demo")

/// Each server has its own cache, and its own copies in memory.
@available(macOS 15.0, *)
func makeServer(_ valkey: ValkeyClient) -> Cache {
    Cache(
        store: .tiered(.memory(), ValkeyCacheStore(valkey, prefix: "demo:"), memoryTTL: .seconds(1)),
        locks: LockFactory(store: ValkeyLockStore(client: valkey)), logger: logger
    )
}

@Sendable func report(_ name: String, from cache: Cache, lockedFor duration: Duration = .zero) async throws {
    let start = ContinuousClock.now
    let value = try await cache.get("report", ttl: .minutes(1), tags: ["user:42"], lockedFor: duration) {
        print("  \(name) computes the report…")
        try await Task.sleep(for: .milliseconds(500))
        return "report of \(Date.now.formatted(date: .omitted, time: .standard))"
    }
    print("  \(name) has the \(value) after \(start.duration(to: .now))")
}

@available(macOS 15.0, *)
func runDemo() async throws {
    let valkey = ValkeyClient(
        .hostname(
            environment["VALKEY_HOST"] ?? "localhost", port: environment["VALKEY_PORT"].flatMap { Int($0) } ?? 6379
        ),
        logger: logger
    )
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { await valkey.run() }
        defer { group.cancelAll() }

        let (a, b) = (makeServer(valkey), makeServer(valkey))
        try await a.invalidate(tags: ["user:42"])

        print("Five simultaneous requests on server A:")
        try await withThrowingTaskGroup(of: Void.self) { requests in
            for _ in 0..<5 { requests.addTask { try await report("A", from: a) } }
            try await requests.waitForAll()
        }
        print("Server B gets it from Valkey, then from its memory:")
        try await report("B", from: b)
        try await report("B", from: b)

        print("Server A invalidates the tag:")
        try await a.invalidate(tags: ["user:42"])
        try await report("A", from: a)
        print("Server B keeps its copy for up to a second:")
        try await report("B", from: b)
        try await Task.sleep(for: .seconds(1))
        try await report("B", from: b)

        print("Both servers miss an expensive report, and one computes it:")
        try await a.invalidate(tags: ["user:42"])
        try await Task.sleep(for: .seconds(1))
        try await withThrowingTaskGroup(of: Void.self) { requests in
            requests.addTask { try await report("A", from: a, lockedFor: .seconds(10)) }
            requests.addTask { try await report("B", from: b, lockedFor: .seconds(10)) }
            try await requests.waitForAll()
        }
    }
}

do {
    if #available(macOS 15.0, *) {
        try await runDemo()
    } else {
        print("The demo needs macOS 15")
    }
} catch {
    print("Failed: \(error)")
    exit(1)
}
#else
print("Run the demo with: swift run --enable-all-traits CacheDemo")
#endif
