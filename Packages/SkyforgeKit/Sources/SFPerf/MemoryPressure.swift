// SKYFORGE — Apache-2.0
// Memory-pressure response. The policy is pure Swift (Linux-testable). The monitor is Darwin-only and never crashes:
// it only forwards system events. The renderer decides what to evict when the handler fires.
import Foundation
#if canImport(Darwin)
import Dispatch
#endif

public enum MemoryPressure: Sendable, Equatable {
    case warning, critical
}

public enum MemoryPressurePolicy {
    /// Quality levels index `QualityLadder.plans`, where higher means more trimmed. Any pressure steps down one level.
    public static func level(after pressure: MemoryPressure, current: Int, maxLevel: Int) -> Int {
        min(max(current, 0) + 1, max(maxLevel, 0))
    }
}

#if canImport(Darwin)
/// Forwards system memory-pressure events to `handler`. Call `stop()` to cancel.
public final class MemoryPressureMonitor: @unchecked Sendable {
    private var source: DispatchSourceMemoryPressure?

    public init() {}

    public func start(queue: DispatchQueue = .main, handler: @escaping @Sendable (MemoryPressure) -> Void) {
        stop()
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        s.setEventHandler { [weak s] in
            guard let s else { return }
            handler(s.data.contains(.critical) ? .critical : .warning)
        }
        s.resume()
        source = s
    }

    public func stop() {
        source?.cancel()
        source = nil
    }
}
#endif
