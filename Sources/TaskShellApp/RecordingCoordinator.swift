import AppKit
import Observation
import SwiftUI
import TaskShellCore

@MainActor @Observable
final class RecordingCoordinator {
    private(set) var states: [UUID: RecordingState] = [:]
    private(set) var recordings: [RecordingMetadata] = []
    private(set) var recoveredCount = 0
    private(set) var directory: URL
    private let service: TerminalRecordingService
    private var pipelines: [UUID: Task<Void, Never>] = [:]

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
        guard case .recording = state(for: sessionID) else { return }
        let previous = pipelines[sessionID]
        let service = service
        let task = Task {
            await previous?.value
            await service.recordOutput(sessionID: sessionID, data: data)
            if case .failed(let message) = await service.state(for: sessionID) {
                states[sessionID] = .failed(message)
            }
        }
        pipelines[sessionID] = task
    }

    func enqueueResize(sessionID: UUID, columns: Int, rows: Int) {
        guard case .recording = state(for: sessionID) else { return }
        let previous = pipelines[sessionID]
        let service = service
        let task = Task {
            await previous?.value
            await service.recordResize(sessionID: sessionID, columns: columns, rows: rows)
            if case .failed(let message) = await service.state(for: sessionID) {
                states[sessionID] = .failed(message)
            }
        }
        pipelines[sessionID] = task
    }

    func stop(_ sessionID: UUID) async throws {
        guard state(for: sessionID) != .inactive else { return }
        states[sessionID] = .finishing
        await pipelines.removeValue(forKey: sessionID)?.value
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
        guard state(for: sessionID) != .inactive else { return }
        Task { try? await stop(sessionID) }
    }

    func shutdown() async {
        for task in pipelines.values { await task.value }
        pipelines.removeAll()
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
