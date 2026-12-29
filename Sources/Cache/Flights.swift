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

/// The values being computed, so that each is only computed once at a time.
final class Flights: @unchecked Sendable {
    typealias ID = Int

    enum Outcome: Sendable {
        case value([UInt8])
        case failure(any Error)
        /// Nobody has the value: a call that waited has to compute it.
        case abandoned
    }

    enum Role: Sendable {
        /// The caller has to compute the value, then to call `finish`.
        case lead(ID)
        case finished(Outcome)
    }

    struct Flight {
        let key: String
        let tags: [String]
        fileprivate var waiters: [Int: CheckedContinuation<Role, Never>] = [:]
    }

    /// Protects everything below. `Mutex` would need macOS 15.
    private let lock = NSLock()
    private var flights: [ID: Flight] = [:]
    /// The flight that new calls wait for.
    private var current: [String: ID] = [:]
    private var lastID = 0

    /// Waits for the flight of `key`, or starts one.
    func join(_ key: String, tags: [String]) async -> Role {
        let waiter = lock.withLock { makeID() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Role, Never>) in
                let role: Role? = lock.withLock {
                    // Checked with the lock: a later cancellation finds the waiter.
                    if Task.isCancelled { return .finished(.abandoned) }
                    // Calls with other tags expect another entry.
                    guard let id = current[key], flights[id]?.tags == tags else {
                        return .lead(start(key, tags: tags))
                    }
                    flights[id]?.waiters[waiter] = continuation
                    return nil
                }
                if let role { continuation.resume(returning: role) }
            }
        } onCancel: {
            cancel(waiter)
        }
    }

    /// Starts a flight, unless there is already one for `key`.
    func leadIfIdle(_ key: String, tags: [String]) -> ID? {
        lock.withLock { current[key] == nil ? start(key, tags: tags) : nil }
    }

    func finish(_ id: ID, _ outcome: Outcome) {
        let flight = lock.withLock {
            let flight = flights.removeValue(forKey: id)
            if let flight, current[flight.key] == id { current[flight.key] = nil }
            return flight
        }
        for waiter in flight?.waiters.values ?? [:].values { waiter.resume(returning: .finished(outcome)) }
    }

    /// Whether the flight was neither detached nor replaced.
    func isCurrent(_ id: ID) -> Bool {
        lock.withLock { flights[id].map { current[$0.key] == id } ?? false }
    }

    /// Lets the flights finish for those who wait already, but not for new
    /// calls: their values may be outdated.
    func detach(where isOutdated: (Flight) -> Bool) {
        lock.withLock {
            current = current.filter { _, id in flights[id].map { !isOutdated($0) } ?? false }
        }
    }

    /// The number of calls that wait.
    var waiterCount: Int {
        lock.withLock { flights.values.reduce(0) { $0 + $1.waiters.count } }
    }

    private func cancel(_ waiter: Int) {
        let continuation = lock.withLock {
            flights.first { $0.value.waiters[waiter] != nil }
                .flatMap { flights[$0.key]?.waiters.removeValue(forKey: waiter) }
        }
        continuation?.resume(returning: .finished(.abandoned))
    }

    // Only called with the lock.

    private func start(_ key: String, tags: [String]) -> ID {
        let id = makeID()
        flights[id] = Flight(key: key, tags: tags)
        current[key] = id
        return id
    }

    private func makeID() -> Int {
        lastID += 1
        return lastID
    }
}
