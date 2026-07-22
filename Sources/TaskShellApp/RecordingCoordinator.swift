import AppKit
import Observation
import SwiftUI
import TaskShellCore

@MainActor @Observable
final class RecordingCoordinator {
    private enum PipelineEvent {
        case output(Data)
        case resize(columns: Int, rows: Int)
    }

    private struct PipelineBuffer {
        private static let maximumOutputBatchBytes = 64 * 1_024
        private static let maximumBufferedOutputBytes = 16 * 1_024 * 1_024
        var events: [PipelineEvent] = []
        var nextIndex = 0
        var bufferedOutputBytes = 0

        var isEmpty: Bool { nextIndex >= events.count }

        mutating func append(_ event: PipelineEvent) -> Bool {
            if case .output(let data) = event,
               bufferedOutputBytes + data.count > Self.maximumBufferedOutputBytes {
                return false
            }
            // PTYs commonly deliver many tiny chunks. Combining only events that
            // have not been popped keeps ordering intact while avoiding an actor
            // hop, JSON encode and file write for every small chunk.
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

        mutating func popFirst() -> PipelineEvent? {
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
    }

    private(set) var states: [UUID: RecordingState] = [:]
    private(set) var recordings: [RecordingMetadata] = []
    private(set) var recoveredCount = 0
    private(set) var directory: URL
    private let service: TerminalRecordingService
    private var pipelines: [UUID: Task<Void, Never>] = [:]
    private var pipelineBuffers: [UUID: PipelineBuffer] = [:]
    private var isShuttingDown = false

    init() {
        let stored = UserDefaults.standard.string(forKey: "recordingDirectory")
        let selected = stored.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? RecordingCatalog.defaultDirectory
        directory = selected; service = TerminalRecordingService(directory: selected)
    }

    func load() async {
        do {
            recoveredCount = try await service.catalog.recoverPartials().count
            recordings = try await service.catalog.recordings()
        } catch {
            // The main model presents actionable errors; an unavailable catalog must not block terminals.
            recordings = []
        }
    }

    func state(for sessionID: UUID) -> RecordingState { states[sessionID] ?? .inactive }

    func toggle(session: TerminalSession, columns: Int, rows: Int, shell: String) async throws {
        switch state(for: session.id) {
        case .recording, .finishing:
            try await stop(session.id)
        case .inactive, .failed:
            let metadata = try await service.start(sessionID: session.id, title: session.title,
                                                   columns: columns, rows: rows, shell: shell)
            states[session.id] = .recording(startedAt: metadata.startedAt, fileURL: metadata.fileURL)
        }
    }

    func enqueueOutput(sessionID: UUID, data: Data) {
        enqueue(.output(data), sessionID: sessionID)
    }

    func enqueueResize(sessionID: UUID, columns: Int, rows: Int) {
        enqueue(.resize(columns: columns, rows: rows), sessionID: sessionID)
    }

    private func enqueue(_ event: PipelineEvent, sessionID: UUID) {
        guard !isShuttingDown, case .recording = state(for: sessionID) else { return }
        var buffer = pipelineBuffers[sessionID, default: PipelineBuffer()]
        guard buffer.append(event) else {
            let message = String(localized: "Recording stopped because output exceeded the disk writer buffer.")
            states[sessionID] = .failed(message)
            Task { [weak self] in await self?.finishOverloadedPipeline(sessionID, message: message) }
            return
        }
        pipelineBuffers[sessionID] = buffer
        startPipelineIfNeeded(sessionID)
    }

    private func finishOverloadedPipeline(_ sessionID: UUID, message: String) async {
        await pipelines[sessionID]?.value
        pipelines.removeValue(forKey: sessionID)
        pipelineBuffers.removeValue(forKey: sessionID)
        if let metadata = try? await service.stop(sessionID: sessionID) {
            recordings.removeAll { $0.id == metadata.id }
            recordings.insert(metadata, at: 0)
        }
        states[sessionID] = .failed(message)
    }

    private func startPipelineIfNeeded(_ sessionID: UUID) {
        guard pipelines[sessionID] == nil, pipelineBuffers[sessionID]?.isEmpty == false else { return }
        let service = service
        pipelines[sessionID] = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(8))
            guard !Task.isCancelled else { return }
            while let event = self.nextPipelineEvent(sessionID) {
                switch event {
                case .output(let data):
                    await service.recordOutput(sessionID: sessionID, data: data)
                case .resize(let columns, let rows):
                    await service.recordResize(sessionID: sessionID, columns: columns, rows: rows)
                }
                if case .failed(let message) = await service.state(for: sessionID) {
                    self.states[sessionID] = .failed(message)
                    break
                }
            }
            self.pipelineBuffers.removeValue(forKey: sessionID)
            self.pipelines.removeValue(forKey: sessionID)
        }
    }

    private func nextPipelineEvent(_ sessionID: UUID) -> PipelineEvent? {
        guard var buffer = pipelineBuffers[sessionID] else { return nil }
        let event = buffer.popFirst()
        pipelineBuffers[sessionID] = buffer
        return event
    }

    func stop(_ sessionID: UUID) async throws {
        guard state(for: sessionID) != .inactive else { return }
        states[sessionID] = .finishing
        await pipelines[sessionID]?.value
        pipelines.removeValue(forKey: sessionID)
        pipelineBuffers.removeValue(forKey: sessionID)
        do {
            if let metadata = try await service.stop(sessionID: sessionID) {
                recordings.removeAll { $0.id == metadata.id }; recordings.insert(metadata, at: 0)
            }
            states[sessionID] = .inactive
        } catch {
            states[sessionID] = .failed(error.localizedDescription); throw error
        }
    }

    func stopIfNeeded(_ sessionID: UUID) {
        guard !isShuttingDown, state(for: sessionID) != .inactive else { return }
        Task { try? await stop(sessionID) }
    }

    func prepareForShutdown() { isShuttingDown = true }

    func shutdown() async {
        for task in Array(pipelines.values) { await task.value }
        pipelines.removeAll()
        pipelineBuffers.removeAll()
        let completed = await service.stopAll()
        for metadata in completed {
            recordings.removeAll { $0.id == metadata.id }; recordings.insert(metadata, at: 0)
            if let sessionID = metadata.sessionID { states[sessionID] = .inactive }
        }
    }

    func changeDirectory(_ url: URL) async throws {
        try await service.setDirectory(url)
        directory = url
        UserDefaults.standard.set(url.path, forKey: "recordingDirectory")
        recordings = try await service.catalog.recordings()
    }

    func importCast(_ url: URL) async throws -> RecordingMetadata {
        let metadata = try await service.catalog.importCast(at: url)
        recordings.removeAll { $0.id == metadata.id }; recordings.insert(metadata, at: 0)
        return metadata
    }

    func delete(_ metadata: RecordingMetadata) async throws {
        try await service.catalog.remove(metadata.id)
        recordings.removeAll { $0.id == metadata.id }
    }

    func rename(_ metadata: RecordingMetadata, title: String) async throws {
        let updated = try await service.catalog.rename(metadata.id, title: title)
        if let index = recordings.firstIndex(where: { $0.id == updated.id }) { recordings[index] = updated }
    }
}
