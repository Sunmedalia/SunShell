import AppKit
import Observation
import SwiftUI
import TaskShellCore

@MainActor @Observable
final class RecordingCoordinator {
    private static let drainBatchLimit = 64

    private(set) var states: [UUID: RecordingState] = [:] {
        didSet { activityGeneration &+= 1 }
    }
    private(set) var activityGeneration: UInt64 = 0
    private(set) var recordings: [RecordingMetadata] = []
    private(set) var recoveredCount = 0
    private(set) var directory: URL
    private let service: TerminalRecordingService
    // Pipeline bookkeeping is private and mutated for every PTY chunk, so it
    // must not go through the observation registrar.
    @ObservationIgnored private var pipelines: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pipelineBuffers: [UUID: RecordingPipelineBuffer] = [:]
    @ObservationIgnored private var isShuttingDown = false
    /// Non-observed mirror of "is this session recording", so the terminal's
    /// per-chunk capture check does not register an observation access.
    @ObservationIgnored private var recordingSessionIDs: Set<UUID> = []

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

    /// Cheap, non-observing counterpart to `state(for:)` for the terminal's
    /// per-chunk capture check.
    func isRecording(_ sessionID: UUID) -> Bool { recordingSessionIDs.contains(sessionID) }

    /// The only place `states` is written, so the non-observed mirror can
    /// never drift from it.
    private func setState(_ state: RecordingState, for sessionID: UUID) {
        states[sessionID] = state
        if case .recording = state {
            recordingSessionIDs.insert(sessionID)
        } else {
            recordingSessionIDs.remove(sessionID)
        }
    }

    func toggle(session: TerminalSession, columns: Int, rows: Int, shell: String) async throws {
        switch state(for: session.id) {
        case .recording, .finishing:
            try await stop(session.id)
        case .inactive, .failed:
            let metadata = try await service.start(sessionID: session.id, title: session.title,
                                                   columns: columns, rows: rows, shell: shell)
            setState(.recording(startedAt: metadata.startedAt, fileURL: metadata.fileURL), for: session.id)
        }
    }

    func enqueueOutput(sessionID: UUID, data: Data) {
        enqueue(.output(data), sessionID: sessionID)
    }

    func enqueueResize(sessionID: UUID, columns: Int, rows: Int) {
        enqueue(.resize(columns: columns, rows: rows), sessionID: sessionID)
    }

    private func enqueue(_ event: RecordedTerminalEvent, sessionID: UUID) {
        guard !isShuttingDown, isRecording(sessionID) else { return }
        // Mutate through the `default:` subscript so the buffer stays uniquely
        // referenced. Copying it out and back made every append deep-copy the
        // whole event array on the main actor, once per PTY chunk.
        guard pipelineBuffers[sessionID, default: RecordingPipelineBuffer()].append(event) else {
            let message = String(localized: "Recording stopped because output exceeded the disk writer buffer.")
            setState(.failed(message), for: sessionID)
            Task { [weak self] in await self?.finishOverloadedPipeline(sessionID, message: message) }
            return
        }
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
        setState(.failed(message), for: sessionID)
    }

    private func startPipelineIfNeeded(_ sessionID: UUID) {
        guard pipelines[sessionID] == nil, pipelineBuffers[sessionID]?.isEmpty == false else { return }
        let service = service
        let limit = Self.drainBatchLimit
        // Detached so the drain loop does not inherit MainActor isolation: as a
        // MainActor task every event cost two hops on the thread the UI needs.
        pipelines[sessionID] = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(8))
            guard !Task.isCancelled else { return }
            while let batch = await self?.nextPipelineBatch(sessionID, limit: limit), !batch.isEmpty {
                if let failure = await service.record(batch, sessionID: sessionID) {
                    await self?.failPipeline(sessionID, message: failure)
                    return
                }
            }
        }
    }

    /// Pops up to `limit` events in order. An empty batch means the pipeline is
    /// drained, and retiring it in the same synchronous step as that decision
    /// keeps a concurrently enqueued event from being stranded.
    private func nextPipelineBatch(_ sessionID: UUID, limit: Int) -> [RecordedTerminalEvent] {
        guard pipelineBuffers[sessionID] != nil else { return [] }
        let batch = pipelineBuffers[sessionID, default: RecordingPipelineBuffer()].popBatch(limit: limit)
        if batch.isEmpty { retirePipeline(sessionID) }
        return batch
    }

    private func retirePipeline(_ sessionID: UUID) {
        pipelineBuffers.removeValue(forKey: sessionID)
        pipelines.removeValue(forKey: sessionID)
    }

    private func failPipeline(_ sessionID: UUID, message: String) {
        setState(.failed(message), for: sessionID)
        retirePipeline(sessionID)
    }

    func stop(_ sessionID: UUID) async throws {
        guard state(for: sessionID) != .inactive else { return }
        setState(.finishing, for: sessionID)
        await pipelines[sessionID]?.value
        pipelines.removeValue(forKey: sessionID)
        pipelineBuffers.removeValue(forKey: sessionID)
        do {
            if let metadata = try await service.stop(sessionID: sessionID) {
                recordings.removeAll { $0.id == metadata.id }; recordings.insert(metadata, at: 0)
            }
            setState(.inactive, for: sessionID)
        } catch {
            setState(.failed(error.localizedDescription), for: sessionID); throw error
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
            if let sessionID = metadata.sessionID { setState(.inactive, for: sessionID) }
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
