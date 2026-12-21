import Foundation

/// Sliding-window throughput of the bytes actually fetched for one playback
/// stream. System playback and local decoding share the same meter so the HUD
/// reports the same live network speed for both. The window is short (4s by
/// default) and the meter returns nil when nothing was read recently.
actor NetworkMeter {
    private struct Sample {
        let time: Double
        let bytes: Int
    }

    private let window: Double
    /// Avoid dividing a single burst by a nearly zero elapsed time.
    private let minimumSpan: Double
    private let now: @Sendable () -> Double
    private var samples: [Sample] = []

    init(window: Double = 4, minimumSpan: Double = 0.25,
         now: @escaping @Sendable () -> Double = { Date().timeIntervalSinceReferenceDate }) {
        self.window = max(0.5, window)
        self.minimumSpan = min(max(0.05, minimumSpan), self.window)
        self.now = now
    }

    /// Records a completed read. Zero-byte reads are ignored so an idle stream
    /// produces "—" rather than a fake rate.
    func record(bytes: Int) {
        guard bytes > 0 else { return }
        let time = now()
        prune(at: time)
        samples.append(Sample(time: time, bytes: bytes))
    }

    /// Bytes per second over the samples still inside the window. Nil when no
    /// read happened within the window (or the clock moved backwards).
    func bytesPerSecond() -> Double? {
        let time = now()
        prune(at: time)
        guard let oldest = samples.first?.time else { return nil }
        let total = samples.reduce(0) { $0 + $1.bytes }
        let elapsed = min(max(time - oldest, minimumSpan), window)
        guard elapsed > 0 else { return nil }
        return Double(total) / elapsed
    }

    private func prune(at time: Double) {
        let cutoff = time - window
        samples.removeAll { $0.time < cutoff }
    }
}
