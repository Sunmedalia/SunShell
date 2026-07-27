import Foundation

/// Bounds how much terminal parsing runs per main-thread turn.
///
/// SwiftTerm delivers PTY data on the main queue and drains it in back-to-back
/// 4 ms slices that re-enqueue themselves, so a flooding session can occupy the
/// main thread continuously and starve SwiftUI: clicking anything in the
/// inspector waits behind the emulator. The pacer buffers large bursts and
/// feeds them from a timer-sourced block instead, which the run loop cannot
/// coalesce into the same drain pass — so the window server's input source is
/// always serviced between ticks.
///
/// Bytes are never dropped or reordered. Small chunks bypass the buffer
/// entirely so interactive echo stays immediate, and a backlog past the ceiling
/// falls back to a synchronous drain rather than growing without bound.
@MainActor
final class TerminalOutputPacer {
    /// Parsing budget per drain, matching SwiftTerm's own slice size.
    private let sliceBudgetNanoseconds: UInt64 = 4_000_000
    /// Gap between drains. With the budget above this leaves roughly half the
    /// main thread available to the UI under sustained output.
    private let tickInterval: DispatchTimeInterval = .milliseconds(8)
    /// Past this the pacer stops buffering, restoring SwiftTerm's own
    /// backpressure behaviour rather than growing an unbounded buffer.
    private let backlogCeiling = 4 * 1_024 * 1_024
    /// Chunks at or below this size are fed straight through when nothing is
    /// queued: typing echo must not wait for a tick.
    private let passthroughLimit = 16 * 1_024

    /// Feeds bytes into the emulator. Set by the owning terminal view.
    var feed: (ArraySlice<UInt8>) -> Void = { _ in }
    /// Schedules `work` after the tick interval. Injectable so tests drive the
    /// cadence directly instead of racing a wall clock.
    var schedule: (@escaping @MainActor () -> Void) -> Void

    private var pending: [UInt8] = []
    private var drainedIndex = 0
    private var scheduled = false

    init(schedule: ((@escaping @MainActor () -> Void) -> Void)? = nil) {
        if let schedule {
            self.schedule = schedule
        } else {
            let interval = tickInterval
            self.schedule = { work in
                DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
                    MainActor.assumeIsolated { work() }
                }
            }
        }
    }

    func accept(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else { return }
        if pendingCount == 0, bytes.count <= passthroughLimit {
            feed(bytes)
            return
        }
        pending.append(contentsOf: bytes)
        if pendingCount >= backlogCeiling {
            PerformanceSignposts.event("PacerBacklog")
            drainAll()
            return
        }
        scheduleDrain()
    }

    /// Drains everything synchronously. Callers that inject bytes out of band —
    /// a local clear sequence, a refresh after unhiding, process termination —
    /// must call this first, or their bytes would jump ahead of buffered output.
    func flush() { drainAll() }

    private var pendingCount: Int { pending.count - drainedIndex }

    private func scheduleDrain() {
        guard !scheduled else { return }
        scheduled = true
        schedule { [weak self] in
            guard let self else { return }
            self.scheduled = false
            self.drainSlice()
        }
    }

    private func drainSlice() {
        let signpost = PerformanceSignposts.begin("PacerDrain")
        defer { PerformanceSignposts.end("PacerDrain", signpost) }
        let deadline = DispatchTime.now().uptimeNanoseconds + sliceBudgetNanoseconds
        while let chunk = takeChunk() {
            feed(chunk[...])
            if DispatchTime.now().uptimeNanoseconds >= deadline { break }
        }
        if pendingCount > 0 { scheduleDrain() }
    }

    private func drainAll() {
        while let chunk = takeChunk() { feed(chunk[...]) }
    }

    /// Removes the next chunk from the buffer *before* it is fed, so no access
    /// to `pending` is outstanding while the emulator parses — the emulator can
    /// re-enter through a delegate callback.
    private func takeChunk() -> [UInt8]? {
        guard pendingCount > 0 else { return nil }
        let end = min(drainedIndex + passthroughLimit, pending.count)
        let chunk = Array(pending[drainedIndex..<end])
        drainedIndex = end
        compact()
        return chunk
    }

    private func compact() {
        guard drainedIndex > 0 else { return }
        // Amortized: only reclaim once the drained prefix is worth moving.
        if drainedIndex >= pending.count {
            pending.removeAll(keepingCapacity: true)
            drainedIndex = 0
        } else if drainedIndex >= passthroughLimit, drainedIndex * 2 >= pending.count {
            pending.removeFirst(drainedIndex)
            drainedIndex = 0
        }
    }
}
