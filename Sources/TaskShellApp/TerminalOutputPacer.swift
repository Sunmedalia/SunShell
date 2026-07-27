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
/// entirely so interactive echo stays immediate. A high/low-watermark signal
/// pauses the producer instead of synchronously parsing the entire backlog.
@MainActor
final class TerminalOutputPacer {
    /// Parsing budget per drain, matching SwiftTerm's own slice size.
    private let sliceBudgetNanoseconds: UInt64 = 4_000_000
    /// Gap between drains. With the budget above this leaves roughly half the
    /// main thread available to the UI under sustained output.
    private let tickInterval: DispatchTimeInterval = .milliseconds(8)
    private let highWatermark = 2 * 1_024 * 1_024
    private let lowWatermark = 512 * 1_024
    /// Chunks at or below this size are fed straight through when nothing is
    /// queued: typing echo must not wait for a tick.
    private let passthroughLimit = 16 * 1_024
    /// Only one small chunk may bypass per tick-sized window. Without this
    /// guard, a producer delivering a flood as many 4–16 KiB packets could
    /// keep finding an empty queue and monopolize the main actor indefinitely.
    private let passthroughCooldownNanoseconds: UInt64 = 8_000_000

    /// Feeds bytes into the emulator. Set by the owning terminal view.
    var feed: (ArraySlice<UInt8>) -> Void = { _ in }
    /// The owner pauses or resumes its read source when this changes.
    var onBackpressureChanged: (Bool) -> Void = { _ in }
    /// Schedules `work` after the tick interval. Injectable so tests drive the
    /// cadence directly instead of racing a wall clock.
    var schedule: (@escaping @MainActor () -> Void) -> Void

    private var pending: [UInt8] = []
    private var drainedIndex = 0
    private var scheduled = false
    private var acceptedByteCount: UInt64 = 0
    private var drainedByteCount: UInt64 = 0
    private var nextPassthroughUptimeNanoseconds: UInt64 = 0
    private var barriers: [(offset: UInt64, action: @MainActor () -> Void)] = []
    private var capacityWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private(set) var isBackpressured = false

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

    @discardableResult
    func accept(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard !bytes.isEmpty else { return !isBackpressured }
        acceptedByteCount &+= UInt64(bytes.count)
        if canPassThrough(byteCount: bytes.count) {
            feed(bytes)
            drainedByteCount &+= UInt64(bytes.count)
            return !isBackpressured
        }
        pending.append(contentsOf: bytes)
        updateBackpressureAfterAccept()
        scheduleDrain()
        return !isBackpressured
    }

    /// Data-native entry point for managed SSH. Large channel reads append
    /// directly into the owned queue instead of first materializing a second
    /// `[UInt8]` containing the complete packet.
    @discardableResult
    func accept(_ data: Data) -> Bool {
        guard !data.isEmpty else { return !isBackpressured }
        acceptedByteCount &+= UInt64(data.count)
        if canPassThrough(byteCount: data.count) {
            let bytes = [UInt8](data)
            feed(bytes[...])
            drainedByteCount &+= UInt64(bytes.count)
            return !isBackpressured
        }
        pending.append(contentsOf: data)
        updateBackpressureAfterAccept()
        scheduleDrain()
        return !isBackpressured
    }

    /// Runs `action` after all bytes accepted before this call have been fed.
    /// Bytes accepted later remain behind the barrier, preserving ordering
    /// without a synchronous main-thread flush.
    func enqueueBarrier(_ action: @escaping @MainActor () -> Void) {
        barriers.append((acceptedByteCount, action))
        scheduleDrain()
    }

    func waitUntilBelowLowWatermark() async {
        guard isBackpressured else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || !isBackpressured {
                    continuation.resume()
                } else {
                    capacityWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeCapacityWaiter(id)
            }
        }
    }

    private var pendingCount: Int { pending.count - drainedIndex }

    private func canPassThrough(byteCount: Int) -> Bool {
        guard pendingCount == 0, barriers.isEmpty, byteCount <= passthroughLimit else {
            return false
        }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= nextPassthroughUptimeNanoseconds else { return false }
        nextPassthroughUptimeNanoseconds = now &+ passthroughCooldownNanoseconds
        return true
    }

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
        runReadyBarriers()
        while let chunk = takeChunk() {
            feed(chunk[...])
            drainedByteCount &+= UInt64(chunk.count)
            runReadyBarriers()
            updateBackpressure()
            if DispatchTime.now().uptimeNanoseconds >= deadline { break }
        }
        if pendingCount > 0 || !barriers.isEmpty { scheduleDrain() }
    }

    /// Removes the next chunk from the buffer *before* it is fed, so no access
    /// to `pending` is outstanding while the emulator parses — the emulator can
    /// re-enter through a delegate callback.
    private func takeChunk() -> [UInt8]? {
        guard pendingCount > 0 else { return nil }
        let nextBarrierOffset = barriers.first?.offset ?? UInt64.max
        let bytesBeforeBarrier = nextBarrierOffset > drainedByteCount
            ? Int(min(nextBarrierOffset - drainedByteCount, UInt64(Int.max)))
            : 0
        guard bytesBeforeBarrier > 0 else { return nil }
        let end = min(
            drainedIndex + min(passthroughLimit, bytesBeforeBarrier),
            pending.count
        )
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

    private func runReadyBarriers() {
        while let barrier = barriers.first,
              barrier.offset <= drainedByteCount {
            barriers.removeFirst()
            barrier.action()
        }
    }

    private func updateBackpressure() {
        guard isBackpressured, pendingCount <= lowWatermark else { return }
        isBackpressured = false
        onBackpressureChanged(false)
        let waiters = capacityWaiters.values
        capacityWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func updateBackpressureAfterAccept() {
        guard pendingCount >= highWatermark, !isBackpressured else { return }
        isBackpressured = true
        PerformanceSignposts.event("PacerBacklog")
        onBackpressureChanged(true)
    }

    private func resumeCapacityWaiter(_ id: UUID) {
        capacityWaiters.removeValue(forKey: id)?.resume()
    }
}
