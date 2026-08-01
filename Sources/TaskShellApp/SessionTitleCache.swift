import Foundation
import Observation
import TaskShellCore

/// Keeps per-command OSC title/directory churn off the persisted archive.
/// A stock shell prompt reports a title on every command, and writing each
/// one through `WorkspaceArchive` invalidates every view reading any part of
/// the document. Values live here instead and settle into the archive only
/// after a quiet period, or through an explicit flush before anything deep
/// clones or captures the archive.
@MainActor @Observable
final class SessionTitleCache {
    private(set) var titles: [UUID: String] = [:]
    private(set) var directoryEntries: [UUID: TerminalDirectorySnapshot] = [:]
    @ObservationIgnored var onFlush: ((UUID, String?, String?) -> Void)?
    @ObservationIgnored var flushDelay: Duration = .seconds(5)
    @ObservationIgnored private var flushTasks: [UUID: Task<Void, Never>] = [:]

    func title(for session: TerminalSession) -> String {
        titles[session.id] ?? session.title
    }

    func directory(for session: TerminalSession) -> String? {
        let expectedTarget: TerminalDirectoryTarget = switch session.kind {
        case .local:
            .local
        case .ssh(let hostID):
            .ssh(hostID)
        }
        if let entry = directoryEntries[session.id],
           entry.identity.sessionID == session.id,
           entry.identity.target == expectedTarget {
            return entry.directory
        }
        return session.directoryIntent
    }

    func directoryEntry(for id: UUID) -> TerminalDirectorySnapshot? {
        directoryEntries[id]
    }

    /// A tab shows its active pane's live title until the debounced flush
    /// writes it into `WorkspaceTab.title`.
    func title(forTab tab: WorkspaceTab) -> String {
        titles[tab.activePaneID] ?? tab.title
    }

    func setTitle(_ title: String, for id: UUID) {
        guard titles[id] != title else { return }
        titles[id] = title
        scheduleFlush(id)
    }

    func setDirectory(_ snapshot: TerminalDirectorySnapshot) {
        let id = snapshot.identity.sessionID
        guard directoryEntries[id] != snapshot else { return }
        directoryEntries[id] = snapshot
        scheduleFlush(id)
    }

    /// Settles pending values into the archive immediately. Must run before
    /// anything reads the archive for a durable snapshot — template capture,
    /// export, workspace stop, shutdown — or the snapshot observes stale
    /// titles and directory intent.
    func flush(_ id: UUID) {
        flushTasks[id]?.cancel()
        flushTasks[id] = nil
        let title = titles[id]
        let directory = directoryEntries[id]?.directory
        guard title != nil || directory != nil else { return }
        onFlush?(id, title, directory)
    }

    func flushAll() {
        for id in Set(titles.keys).union(directoryEntries.keys) { flush(id) }
    }

    /// Drops cached values for a session that is being removed. Skips the
    /// flush: a deleted pane has no archive row left to update.
    func forget(_ id: UUID) {
        flushTasks[id]?.cancel()
        flushTasks[id] = nil
        titles[id] = nil
        directoryEntries[id] = nil
    }

    private func scheduleFlush(_ id: UUID) {
        flushTasks[id]?.cancel()
        flushTasks[id] = Task { [weak self] in
            guard let delay = self?.flushDelay else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flushTasks[id] = nil
            self?.flush(id)
        }
    }
}
