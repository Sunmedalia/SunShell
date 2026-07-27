import Foundation
import Testing
@testable import TaskShellApp

/// Collects the pacer's scheduled ticks so tests drive the cadence directly
/// instead of racing a wall clock.
@MainActor
private final class PacerHarness {
    let pacer: TerminalOutputPacer
    private(set) var fed = [UInt8]()
    private(set) var backpressureChanges = [Bool]()
    private var ticks: [@MainActor () -> Void] = []

    init() {
        pacer = TerminalOutputPacer()
        pacer.schedule = { [weak self] work in self?.ticks.append(work) }
        pacer.feed = { [weak self] slice in self?.fed.append(contentsOf: slice) }
        pacer.onBackpressureChanged = { [weak self] value in
            self?.backpressureChanges.append(value)
        }
    }

    var hasPendingTick: Bool { !ticks.isEmpty }

    func appendOutOfBand(_ bytes: [UInt8]) {
        fed.append(contentsOf: bytes)
    }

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
@Test func pacerRateLimitsAStreamOfSmallChunksWithoutReorderingIt() {
    let harness = PacerHarness()
    harness.pacer.accept(Array("first".utf8)[...])
    harness.pacer.accept(Array("second".utf8)[...])

    #expect(harness.fed == Array("first".utf8))
    #expect(harness.hasPendingTick)
    harness.runTicks()
    #expect(harness.fed == Array("firstsecond".utf8))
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
@Test func pacerDataEntryPointPreservesImmediateAndBufferedByteOrder() {
    let harness = PacerHarness()
    let prompt = Data("prompt$ ".utf8)
    harness.pacer.accept(prompt)
    #expect(harness.fed == Array(prompt))

    let burst = Data(repeating: 0x45, count: 64 * 1_024)
    let trailer = Data(";done".utf8)
    harness.pacer.accept(burst)
    harness.pacer.accept(trailer)
    harness.runTicks()

    #expect(harness.fed == Array(prompt + burst + trailer))
}

@MainActor
@Test func pacerBarrierRunsBeforeOutOfBandInjection() {
    let harness = PacerHarness()
    harness.pacer.accept([UInt8](repeating: 0x42, count: 64 * 1_024)[...])
    #expect(harness.fed.isEmpty)

    harness.pacer.enqueueBarrier {
        harness.appendOutOfBand(Array("\u{1B}[3J".utf8))
    }
    harness.runTicks()
    #expect(harness.fed.count == 64 * 1_024 + 4)
    #expect(Array(harness.fed.suffix(4)) == Array("\u{1B}[3J".utf8))
}

@MainActor
@Test func pacerSignalsBackpressureWithoutSynchronousDrain() {
    let harness = PacerHarness()
    let megabyte = [UInt8](repeating: 0x43, count: 1_024 * 1_024)
    var total = 0
    for _ in 0..<5 {
        harness.pacer.accept(megabyte[...])
        total += megabyte.count
    }
    #expect(harness.fed.isEmpty)
    #expect(harness.pacer.isBackpressured)
    #expect(harness.backpressureChanges == [true])

    harness.runTicks()
    #expect(harness.fed.count == total)
    #expect(harness.fed.allSatisfy { $0 == 0x43 })
    #expect(!harness.pacer.isBackpressured)
    #expect(harness.backpressureChanges == [true, false])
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
