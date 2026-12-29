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

import Dispatch
import Foundation

/// Keeps values in files, for the processes of a single machine.
///
/// Values survive a restart. Several processes can use the same directory at the
/// same time, and see each other's changes at once.
///
/// Nothing limits the size of the directory. Call ``deleteExpired()`` from time
/// to time: expired files are otherwise only replaced when their key is used
/// again.
///
/// The time left is measured with the clock of the system, because it has to
/// outlive the process.
public struct FileCacheStore: CacheStore {
    // Each change is a single operation of the file system, so there is no lock:
    // - an entry is written next to its place, then renamed;
    // - the version of a tag is linked to its place, which fails if there is
    //   already one, and is never written again;
    // - the modification date of a file is when it expires.
    // A race can lose an entry, but not bring back an outdated one.

    private let directory: String
    private let now: @Sendable () -> Double
    /// Files block their thread, which must not be one of Swift concurrency.
    private let queue = DispatchQueue(label: "swift-cache.files", attributes: .concurrent)

    /// - Parameter directory: Where to keep the files. It is created if it is
    ///   missing, and only the current user can read it. Do not put anything
    ///   else in it.
    public init(directory: String) {
        self.init(directory: directory) { Date().timeIntervalSince1970 }
    }

    /// - Parameter now: The seconds since 1970.
    package init(directory: String, now: @escaping @Sendable () -> Double) {
        self.directory = directory
        self.now = now
    }

    public func entry(for key: String, tags: [String]) async throws -> CacheEntry? {
        try await run {
            guard let file = try read(path(ofKey: key)), let stored = Self.decode(file.bytes, key: key) else {
                return nil
            }
            let timeToLive = file.expiration - now()
            guard timeToLive > 0, stored.versions.count == tags.count else { return nil }
            for (tag, version) in zip(tags, stored.versions) {
                guard try self.version(of: tag) == version else { return nil }
            }
            return CacheEntry(
                value: stored.value, computeTime: .milliseconds(stored.computeTime), timeToLive: .seconds(timeToLive)
            )
        }
    }

    public func versions(of tags: [String], ttl: Duration) async throws -> [String] {
        try await run {
            let expiration = now() + ttl / .seconds(1)
            return try tags.map { tag in
                let path = path(ofTag: tag)
                while true {
                    if let version = try version(of: tag) {
                        try extend(path, to: expiration)
                        return version
                    }
                    let version = makeVersion()
                    let isNew = try withTemporaryFile(Array(version.utf8), expiration: expiration) { temporary in
                        if link(temporary, path) == 0 { return true }
                        // Another call was faster: use its version.
                        guard errno == EEXIST else { throw FileCacheError(code: errno) }
                        return false
                    }
                    if isNew { return version }
                }
            }
        }
    }

    public func set(_ entry: CacheEntry, for key: String, tags: [String], versions: [String]) async throws {
        try await run {
            let expiration = now() + entry.timeToLive / .seconds(1)
            // A version must live as long as the values that have it.
            for tag in tags { try extend(path(ofTag: tag), to: expiration) }
            let stored = StoredValue(
                computeTime: entry.computeTime.milliseconds, versions: versions, value: entry.value
            )
            try withTemporaryFile(Self.encode(stored, key: key), expiration: expiration) { temporary in
                guard rename(temporary, path(ofKey: key)) == 0 else { throw FileCacheError(code: errno) }
            }
        }
    }

    public func remove(_ key: String) async throws {
        try await run { try delete(path(ofKey: key)) }
    }

    public func invalidate(tags: [String]) async throws {
        try await run {
            for tag in tags { try delete(path(ofTag: tag)) }
        }
    }

    /// Deletes the files that nobody can use anymore, for example every hour.
    ///
    /// One process is enough for a directory. The others can keep using it.
    public func deleteExpired() async throws {
        try await run {
            guard access(directory, F_OK) == 0 else { return }
            for name in try FileManager.default.contentsOfDirectory(atPath: directory) {
                let age: Double
                if name.hasSuffix(".value") || name.hasSuffix(".tag") {
                    age = 0
                } else if name.hasSuffix(".tmp") {
                    // Left by a process that stopped while it was writing.
                    age = 3600
                } else {
                    continue
                }
                let path = "\(directory)/\(name)"
                if let expiration = try expiration(of: path), expiration + age <= now() { try delete(path) }
            }
        }
    }

    private func run<Result: Sendable>(_ body: @escaping @Sendable () throws -> Result) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Swift.Result { try body() }) }
        }
    }

    // MARK: Content

    /// Different keys can have the same file name, and a file can be cut short if
    /// the machine stops: the key and the size are checked when reading.
    private static func encode(_ stored: StoredValue, key: String) -> [UInt8] {
        let (key, content) = (Array(key.utf8), stored.bytes)
        return Array("\(key.count) \(content.count)\n".utf8) + key + content
    }

    private static func decode(_ bytes: [UInt8], key: String) -> StoredValue? {
        let key = Array(key.utf8)
        guard let end = bytes.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
        let content = bytes[(end + 1)...]
        guard bytes[..<end].elementsEqual("\(key.count) \(content.count - key.count)".utf8), content.starts(with: key)
        else { return nil }
        return StoredValue(Array(content.dropFirst(key.count)))
    }

    private func path(ofKey key: String) -> String { "\(directory)/\(Self.hash(key)).value" }

    /// Two tags with the same hash would only be invalidated together.
    private func path(ofTag tag: String) -> String { "\(directory)/\(Self.hash(tag)).tag" }

    /// Keys can be too long for a file name, or have characters that file systems
    /// do not support or distinguish. This is FNV-1a.
    static func hash(_ key: String) -> String {
        let hash = key.utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        let text = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - text.count) + text
    }

    // MARK: Files

    private func version(of tag: String) throws -> String? {
        try read(path(ofTag: tag)).map { String(decoding: $0.bytes, as: UTF8.self) }
    }

    private func read(_ path: String) throws -> (bytes: [UInt8], expiration: Double)? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw FileCacheError(code: errno)
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw FileCacheError(code: errno) }
        var bytes = [UInt8](repeating: 0, count: Int(status.st_size))
        var count = 0
        while count < bytes.count {
            let result = bytes.withUnsafeMutableBytes {
                Foundation.read(descriptor, $0.baseAddress! + count, $0.count - count)
            }
            if result < 0 {
                if errno == EINTR { continue }
                throw FileCacheError(code: errno)
            }
            if result == 0 { break }
            count += result
        }
        return (Array(bytes.prefix(count)), status.modification)
    }

    /// Writes a file, and deletes it after `body` unless it was renamed.
    private func withTemporaryFile<Result>(
        _ bytes: [UInt8], expiration: Double, _ body: (String) throws -> Result
    ) throws -> Result {
        let path = "\(directory)/\(UUID().uuidString).tmp"
        let flags = O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC
        var descriptor = open(path, flags, 0o600)
        if descriptor < 0, errno == ENOENT {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            descriptor = open(path, flags, 0o600)
        }
        guard descriptor >= 0 else { throw FileCacheError(code: errno) }
        defer { unlink(path) }
        do {
            defer { close(descriptor) }
            var count = 0
            while count < bytes.count {
                let result = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress! + count, $0.count - count) }
                if result < 0 {
                    if errno == EINTR { continue }
                    throw FileCacheError(code: errno)
                }
                count += result
            }
            guard futimens(descriptor, Self.times(expiration)) == 0 else { throw FileCacheError(code: errno) }
        }
        return try body(path)
    }

    private func expiration(of path: String) throws -> Double? {
        var status = stat()
        guard stat(path, &status) == 0 else {
            if errno == ENOENT { return nil }
            throw FileCacheError(code: errno)
        }
        return status.modification
    }

    /// Does nothing if the file is missing, or expires later.
    private func extend(_ path: String, to expiration: Double) throws {
        guard let current = try self.expiration(of: path), current < expiration else { return }
        guard utimensat(AT_FDCWD, path, Self.times(expiration), 0) == 0 || errno == ENOENT else {
            throw FileCacheError(code: errno)
        }
    }

    private func delete(_ path: String) throws {
        guard unlink(path) == 0 || errno == ENOENT else { throw FileCacheError(code: errno) }
    }

    /// The access and modification dates.
    private static func times(_ seconds: Double) -> [timespec] {
        let whole = seconds.rounded(.down)
        let time = timespec(tv_sec: .init(whole), tv_nsec: .init((seconds - whole) * 1_000_000_000))
        return [time, time]
    }
}

extension stat {
    fileprivate var modification: Double {
        #if canImport(Darwin)
        let time = st_mtimespec
        #else
        let time = st_mtim
        #endif
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }
}

/// The system refused to read or write a file.
public struct FileCacheError: Error, Sendable {
    /// The `errno` of the system.
    public let code: Int32
}

extension CacheStore where Self == FileCacheStore {
    /// Keeps values in files, for the processes of a single machine.
    ///
    /// - Parameter directory: Where to keep the files. Do not put anything else
    ///   in it.
    public static func files(in directory: String) -> FileCacheStore {
        FileCacheStore(directory: directory)
    }
}
