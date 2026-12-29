// swift-tools-version: 6.1
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let valkey: TargetDependencyCondition? = .when(traits: ["Valkey"])
let postgres: TargetDependencyCondition? = .when(traits: ["Postgres"])
let lock: TargetDependencyCondition? = .when(traits: ["Lock"])

let logging: Target.Dependency = .product(name: "Logging", package: "swift-log")
let tracing: Target.Dependency = .product(name: "Tracing", package: "swift-distributed-tracing")

let package = Package(
    name: "swift-cache",
    platforms: [
        // Same floor as swift-rate-limiter. Linux is unaffected by this declaration.
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "Cache", targets: ["Cache"]),
        .library(name: "CacheValkey", targets: ["CacheValkey"]),
        .library(name: "CachePostgres", targets: ["CachePostgres"]),
        .library(name: "CacheLock", targets: ["CacheLock"]),
    ],
    // Off by default, so that nobody downloads what they do not use.
    traits: [
        .trait(name: "Valkey", description: "Enables the CacheValkey product"),
        .trait(name: "Postgres", description: "Enables the CachePostgres product"),
        .trait(name: "Lock", description: "Enables the CacheLock product"),
    ],
    dependencies: [
        .package(
            url: "https://github.com/Dean151/swift-lock.git", from: "0.1.0",
            traits: [
                .trait(name: "Valkey", condition: .when(traits: ["Valkey"])),
                .trait(name: "Postgres", condition: .when(traits: ["Postgres"])),
            ]
        ),
        .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/valkey-io/valkey-swift.git", from: "1.0.0"),
        .package(url: "https://github.com/vapor/postgres-nio.git", from: "1.25.0"),
    ],
    targets: [
        .target(name: "Cache", dependencies: [logging, tracing]),
        .target(
            name: "CacheValkey",
            dependencies: ["Cache", .product(name: "Valkey", package: "valkey-swift", condition: valkey)]
        ),
        .target(
            name: "CachePostgres",
            dependencies: [
                "Cache", logging,
                .product(name: "PostgresNIO", package: "postgres-nio", condition: postgres),
            ]
        ),
        .target(
            name: "CacheLock",
            dependencies: ["Cache", .product(name: "Lock", package: "swift-lock", condition: lock)]
        ),
        // Needs the `Valkey` and `Lock` traits to do anything.
        .executableTarget(
            name: "CacheDemo",
            dependencies: [
                "CacheValkey", "CacheLock", logging,
                .product(name: "LockValkey", package: "swift-lock", condition: lock),
                .product(name: "Valkey", package: "valkey-swift", condition: valkey),
            ],
            path: "Demo/CacheDemo"
        ),
        .testTarget(
            name: "CacheTests",
            dependencies: [
                "Cache", logging, tracing,
                .product(name: "InMemoryTracing", package: "swift-distributed-tracing"),
            ]
        ),
        // Needs the `Lock` trait to do anything, and `Valkey` for some tests.
        .testTarget(
            name: "CacheLockTests",
            dependencies: [
                "CacheLock", "CacheValkey", logging,
                .product(name: "Lock", package: "swift-lock", condition: lock),
                .product(name: "LockValkey", package: "swift-lock", condition: lock),
                .product(name: "Valkey", package: "valkey-swift", condition: valkey),
            ]
        ),
        .testTarget(
            name: "CachePostgresTests",
            dependencies: [
                "CachePostgres", logging,
                .product(name: "PostgresNIO", package: "postgres-nio", condition: postgres),
            ]
        ),
        .testTarget(
            name: "CacheValkeyTests",
            dependencies: ["CacheValkey", logging, .product(name: "Valkey", package: "valkey-swift", condition: valkey)]
        ),
    ],
    swiftLanguageModes: [.v6]
)
