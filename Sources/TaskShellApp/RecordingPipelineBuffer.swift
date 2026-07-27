import Foundation
import TaskShellCore

/// FIFO staging area between the main-thread PTY output handler and the
/// recording writer actor.
///
/// It exists to keep the hot path cheap: a flooding terminal delivers many tiny
/// chunks, and one actor hop, JSON encode and file write per chunk is far more
/// expensive than coalescing them here first. Coalescing only ever merges
/// events that have not been popped, so ordering is preserved by construction.
struct RecordingPipelineBuffer {
    static let maximumOutputBatchBytes = 64 * 1_024
    static let maximumBufferedOutputBytes = 16 * 1_024 * 1_024

    private(set) var events: [RecordedTerminalEvent] = []
    private(set) var nextIndex = 0
    private(set) var bufferedOutputBytes = 0

    var isEmpty: Bool { nextIndex >= events.count }

    /// Returns false when the writer has fallen so far behind that buffering
    /// more output would be unbounded; the caller stops the recording.
    mutating func append(_ event: RecordedTerminalEvent) -> Bool {
        if case .output(let data) = event,
           bufferedOutputBytes + data.count > Self.maximumBufferedOutputBytes {
            return false
        }
        if nextIndex < events.count, let lastIndex = events.indices.last {
            switch (events[lastIndex], event) {
            case (.output(var buffered), .output(let incoming))
                where buffered.count + incoming.count <= Self.maximumOutputBatchBytes:
                buffered.append(incoming)
                events[lastIndex] = .output(buffered)
                bufferedOutputBytes += incoming.count
                return true
            case (.resize, .resize):
                events[lastIndex] = event
                return true
            default:
                break
            }
        }
        events.append(event)
        if case .output(let data) = event { bufferedOutputBytes += data.count }
        return true
    }

    mutating func popFirst() -> RecordedTerminalEvent? {
        guard nextIndex < events.count else { return nil }
        let event = events[nextIndex]
        nextIndex += 1
        if case .output(let data) = event { bufferedOutputBytes -= data.count }
        if nextIndex >= 1_024, nextIndex * 2 >= events.count {
            events.removeFirst(nextIndex)
            nextIndex = 0
        }
        return event
    }

    mutating func popBatch(limit: Int) -> [RecordedTerminalEvent] {
        var batch: [RecordedTerminalEvent] = []
        batch.reserveCapacity(min(limit, events.count - nextIndex))
        while batch.count < limit, let event = popFirst() { batch.append(event) }
        return batch
    }
}
