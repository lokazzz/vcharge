import Foundation

/// Token-bucket rate limiter keyed by caller (PID §6.8: "requests are rate-limited per token").
/// Thread-safe; time is injectable for tests.
public final class RateLimiter: @unchecked Sendable {
    public struct Decision: Equatable, Sendable {
        public var allowed: Bool
        /// Seconds until one more request would be allowed (0 when allowed).
        public var retryAfter: Double
    }

    private struct Bucket { var tokens: Double; var updated: TimeInterval }

    private let rate: Double
    private let burst: Double
    private let now: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var buckets: [String: Bucket] = [:]

    public init(requestsPerSecond: Double, burst: Int,
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.rate = max(0.001, requestsPerSecond)
        self.burst = Double(max(1, burst))
        self.now = now
    }

    /// Consumes one token for `key` if available.
    public func consume(_ key: String) -> Decision {
        let t = now()
        lock.lock(); defer { lock.unlock() }
        var b = buckets[key] ?? Bucket(tokens: burst, updated: t)
        b.tokens = min(burst, b.tokens + max(0, t - b.updated) * rate)
        b.updated = t
        let decision: Decision
        if b.tokens >= 1 {
            b.tokens -= 1
            decision = Decision(allowed: true, retryAfter: 0)
        } else {
            decision = Decision(allowed: false, retryAfter: (1 - b.tokens) / rate)
        }
        buckets[key] = b
        // Bound memory: drop buckets that have refilled completely.
        if buckets.count > 1024 {
            buckets = buckets.filter { min(burst, $0.value.tokens + (t - $0.value.updated) * rate) < burst }
        }
        return decision
    }
}
