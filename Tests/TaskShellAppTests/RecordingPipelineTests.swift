import Foundation
import Testing
@testable import TaskShellApp
@testable import TaskShellCore

@Test func outputGateFiresOnlyOnFirstOutput() {
    var gate = TerminalOutputGate()
    let first = gate.consume()
    #expect(first)
    for _ in 0..<1_000 {
        let repeated = gate.consume()
        #expect(!repeated)
    }
    #expect(gate.sawFirstOutput)
}

@Test func outputGateRearmsAfterRelaunch() {
    var gate = TerminalOutputGate()
    let first = gate.consume()
    #expect(first)
    let repeated = gate.consume()
    #expect(!repeated)
    gate.reset()
    #expect(!gate.sawFirstOutput)
    let rearmed = gate.consume()
    #expect(rearmed)
}

@Test func pipelineBufferPreservesOrderAcrossCoalescing() {
    var buffer = RecordingPipelineBuffer()
    for event in [RecordedTerminalEvent.output(Data("a".utf8)), .resize(columns: 80, rows: 24),
                  .output(Data("b".utf8)), .output(Data("c".utf8))] {
        let accepted = buffer.append(event)
        #expect(accepted)
    }
    let batch = buffer.popBatch(limit: 64)
    #expect(batch == [.output(Data("a".utf8)), .resize(columns: 80, rows: 24), .output(Data("bc".utf8))])
    #expect(buffer.isEmpty)
}

@Test func pipelineBufferCoalescesOnlyUpToTheBatchLimit() {
    var buffer = RecordingPipelineBuffer()
    let chunk = Data(repeating: 0x61, count: RecordingPipelineBuffer.maximumOutputBatchBytes)
    for event in [RecordedTerminalEvent.output(chunk), .output(Data("tail".utf8))] {
        let accepted = buffer.append(event)
        #expect(accepted)
    }
    let batch = buffer.popBatch(limit: 64)
    #expect(batch.count == 2)
    #expect(batch.first == .output(chunk))
    #expect(batch.last == .output(Data("tail".utf8)))
}

@Test func pipelineBufferRejectsPastTheBufferedByteCeiling() {
    var buffer = RecordingPipelineBuffer()
    let megabyte = Data(repeating: 0x62, count: 1_024 * 1_024)
    var accepted = 0
    while buffer.append(.output(megabyte)) {
        accepted += 1
        if accepted > 64 { break }
    }
    #expect(accepted <= 16)
    let rejected = buffer.append(.output(megabyte))
    #expect(!rejected)
}

@Test func pipelineBufferCompactsWithoutLosingEvents() {
    var buffer = RecordingPipelineBuffer()
    var expected = Data()
    var drained = Data()
    // Interleave a resize so appends cannot coalesce, forcing 3000 distinct
    // events across the internal compaction threshold.
    for index in 0..<3_000 {
        let payload = Data("\(index);".utf8)
        expected.append(payload)
        for event in [RecordedTerminalEvent.output(payload), .resize(columns: 80, rows: 24)] {
            let accepted = buffer.append(event)
            #expect(accepted)
        }
        for event in buffer.popBatch(limit: 1) {
            if case .output(let data) = event { drained.append(data) }
        }
    }
    while let event = buffer.popFirst() {
        if case .output(let data) = event { drained.append(data) }
    }
    #expect(drained == expected)
}

@Test func recordedEventBatchAppliesInOrder() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "taskshell-rec-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let service = TerminalRecordingService(directory: root)
    let sessionID = UUID()
    _ = try await service.start(sessionID: sessionID, title: "batch", columns: 80, rows: 24, shell: "/bin/zsh")
    let failure = await service.record([
        .output(Data("one".utf8)),
        .resize(columns: 100, rows: 30),
        .output(Data("two".utf8))
    ], sessionID: sessionID)
    #expect(failure == nil)
    let metadata = try #require(try await service.stop(sessionID: sessionID))

    let contents = try String(contentsOf: metadata.fileURL, encoding: .utf8)
    let lines = contents.split(separator: "\n").dropFirst()
    #expect(lines.count == 3)
    #expect(Array(lines)[0].contains("\"o\""))
    #expect(Array(lines)[0].contains("one"))
    #expect(Array(lines)[1].contains("\"r\""))
    #expect(Array(lines)[1].contains("100x30"))
    #expect(Array(lines)[2].contains("two"))
}

@MainActor
@Test func recordingCoordinatorPreservesOrderEndToEnd() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "taskshell-rec-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let coordinator = RecordingCoordinator()
    try await coordinator.changeDirectory(root)
    let session = TerminalSession(kind: .local, title: "order")
    try await coordinator.toggle(session: session, columns: 80, rows: 24, shell: "/bin/zsh")
    #expect(coordinator.isRecording(session.id))

    for index in 0..<200 {
        coordinator.enqueueOutput(sessionID: session.id, data: Data("\(index);".utf8))
        if index % 50 == 0 {
            coordinator.enqueueResize(sessionID: session.id, columns: 80 + index, rows: 24)
        }
    }
    try await coordinator.stop(session.id)
    #expect(!coordinator.isRecording(session.id))

    let metadata = try #require(coordinator.recordings.first { $0.sessionID == session.id })
    let contents = try String(contentsOf: metadata.fileURL, encoding: .utf8)
    let emitted = contents.split(separator: "\n").dropFirst()
        .filter { $0.contains("\"o\"") }
        .joined()
    for index in 0..<200 { #expect(emitted.contains("\(index);")) }
    // Ordering: every payload appears in ascending position.
    var cursor = emitted.startIndex
    for index in 0..<200 {
        let range = try #require(emitted.range(of: "\(index);", range: cursor..<emitted.endIndex))
        cursor = range.upperBound
    }
}
