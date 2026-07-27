import Foundation
import Testing
@testable import TaskShellApp

/// Collects the pacer's scheduled ticks so tests drive the cadence directly
/// instead of racing a wall clock.
@MainActor
private final class PacerHarness {
    let pacer: TerminalOutputPacer
    private(set) var fed = [UInt8]()
    private var ticks: [@MainActor () -> Void] = []

    init() {
        pacer = TerminalOutputPacer()
        pacer.schedule = { [weak self] work in self?.ticks.append(work) }
        pacer.feed = { [weak self] slice in self?.fed.append(contentsOf: slice) }
    }

    var hasPendingTick: Bool { !ticks.isEmpty }

    /// Runs queued ticks until nothing more is scheduled.
    func runTicks(limit: Int = 10_000) {
        var iterations = 0
        while !ticks.isEmpty, iterations < limit {
            let pending = ticks
            ticks.removeAll()
            for work in pending { work() }
            iterations += 1
        }
    }
}

@MainActor
@Test func pacerPassesSmallChunksThroughImmediately() {
    let harness = PacerHarness()
    harness.pacer.accept(Array("prompt$ ".utf8)[...])
    // Interactive echo must not wait for a tick.
    #expect(harness.fed == Array("prompt$ ".utf8))
    #expect(!harness.hasPendingTick)
}

@MainActor
@Test func pacerPreservesByteOrderAcrossSlices() {
    let harness = PacerHarness()
    var expected = [UInt8]()
    // One oversized chunk starts the buffering path; everything after it must
    // queue behind it rather than overtaking it.
    let burst = [UInt8](repeating: 0x41, count: 64 * 1_024)
    expected += burst
    harness.pacer.accept(burst[...])
    for index in 0..<200 {
        let chunk = Array("chunk-\(index);".utf8)
        expected += chunk
        harness.pacer.accept(chunk[...])
    }
    harness.runTicks()
    #expect(harness.fed == expected)
    #expect(!harness.hasPendingTick)
}

@MainActor
@Test func pacerFlushDrainsBeforeOutOfBandInjection() {
    let harness = PacerHarness()
    harness.pacer.accept([UInt8](repeating: 0x42, count: 64 * 1_024)[...])
    #expect(harness.fed.isEmpty)

    harness.pacer.flush()
    #expect(harness.fed.count == 64 * 1_024)

    // The out-of-band write lands after everything already buffered.
    harness.pacer.accept(Array("\u{1B}[3J".utf8)[...])
    #expect(Array(harness.fed.suffix(4)) == Array("\u{1B}[3J".utf8))
}

@MainActor
@Test func pacerFallsBackToSynchronousFeedAtTheBacklogCeiling() {
    let harness = PacerHarness()
    let megabyte = [UInt8](repeating: 0x43, count: 1_024 * 1_024)
    var total = 0
    for _ in 0..<5 {
        harness.pacer.accept(megabyte[...])
        total += megabyte.count
    }
    // Past the ceiling the pacer drains synchronously rather than buffering
    // without bound; no bytes are dropped either way.
    harness.runTicks()
    #expect(harness.fed.count == total)
    #expect(harness.fed.allSatisfy { $0 == 0x43 })
}

@MainActor
@Test func pacerReschedulesUntilTheBacklogIsDrained() {
    let harness = PacerHarness()
    let burst = [UInt8](repeating: 0x44, count: 512 * 1_024)
    harness.pacer.accept(burst[...])
    #expect(harness.hasPendingTick)
    harness.runTicks()
    #expect(harness.fed.count == burst.count)
    #expect(!harness.hasPendingTick)
}
