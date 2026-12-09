import Foundation

/// No sockets or playback authority. Coalesces path changes, fences stale binds,
/// and bounds retries. Wall-clock changes cannot extend this monotonic schedule.
struct DiscoveryBindingLifecycle {
    private(set) var revision: UInt64 = 0
    private(set) var pending = false
    private(set) var inFlight: UInt64?
    private(set) var failures = 0
    private(set) var nextAttemptAt = 0.0
    mutating func request(now: Double) {
        revision &+= 1; pending = true
        // A newer path does not erase an existing failure backoff.
        nextAttemptAt = max(nextAttemptAt, now + 0.20)
    }
    mutating func begin(now: Double) -> UInt64? {
        guard pending, inFlight == nil, now >= nextAttemptAt else { return nil }
        pending = false; inFlight = revision; return revision
    }
    func mayCommit(_ token: UInt64) -> Bool { inFlight == token && revision == token }
    mutating func finish(_ token: UInt64, succeeded: Bool, now: Double) {
        guard inFlight == token else { return }
        inFlight = nil
        if token != revision { pending = true; return }
        if succeeded { failures = 0; nextAttemptAt = now; return }
        failures += 1; pending = true
        nextAttemptAt = now + min(8, 0.5 * pow(2, Double(min(failures - 1, 4))))
    }
}

/// Initial construction retries only classified transient bind failures, at most
/// three times. Permission/configuration failures are returned, never worked around.
enum DiscoveryInitialBinding {
    static func acquire<T>(shouldRetry: (Error) -> Bool,
                           pause: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
                           make: () async throws -> T) async throws -> T {
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do { return try await make() }
            catch {
                guard attempt < 2, shouldRetry(error), !(error is CancellationError) else { throw error }
                try await pause(UInt64(500_000_000) << attempt)
            }
        }
        throw CancellationError() // Exhaustion is thrown in the catch above.
    }
}

/// Synchronous cross-executor fence: actor callbacks capture a stamp before
/// enqueueing MainActor work. Consumption and every readiness read revalidate it.
final class DiscoveryCallbackFence: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    var current: UInt64 { lock.lock(); defer { lock.unlock() }; return value }
    @discardableResult func advance() -> UInt64 { lock.lock(); defer { lock.unlock() }; value &+= 1; return value }
    func isCurrent(_ stamp: UInt64) -> Bool { current == stamp }
}
