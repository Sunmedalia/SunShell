import Foundation
import Observation
import TaskShellCore

enum WorkspaceDragKind: String, Codable, Sendable {
    case tab
    case pane
    case connection
}

/// A single payload format is used by tabs, pane headers, and sidebar
/// connections. The in-memory interaction state remains authoritative, while
/// the encoded value lets AppKit recognize every SunShell workspace drag as the
/// same kind of operation.
struct WorkspaceDragPayload: Codable, Equatable, Sendable {
    var kind: WorkspaceDragKind
    var id: UUID
    var sourceTabID: UUID?

    var encodedString: String {
        guard let data = try? JSONEncoder().encode(self) else { return "sunshell-workspace-item" }
        return "sunshell-workspace-item:\(data.base64EncodedString())"
    }
}

/// High-frequency workspace UI state that must not invalidate the persisted archive.
///
/// Tab selection and drag previews live here so keyboard navigation and pointer
/// movement only notify the views that actually render those interactions.
@MainActor @Observable
final class WorkspaceInteractionState {
    private var activeTabIDs: [UUID: UUID] = [:]

    var draggedTabID: UUID?
    var draggedPaneID: UUID?
    var draggedPaneSourceTabID: UUID?
    var draggedConnectionID: UUID?
    var tabDropTarget: TabDockEdge?
    var tabDropPaneID: UUID?
    var tabInsertionIndex: Int?

    var isWorkspaceItemDragging: Bool {
        draggedTabID != nil || draggedPaneID != nil || draggedConnectionID != nil
    }

    private(set) var previewWorkspaceID: UUID?
    private(set) var previewTabOrder: [UUID]?
    private var lastPreviewInsertionIndex: Int?

    func activeTabID(in workspace: Workspace) -> UUID {
        if let candidate = activeTabIDs[workspace.id],
           workspace.tabs.contains(where: { $0.id == candidate }) {
            return candidate
        }
        return workspace.activeTabID
    }

    func setActiveTabID(_ tabID: UUID, in workspace: Workspace) {
        guard workspace.tabs.contains(where: { $0.id == tabID }) else { return }
        activeTabIDs[workspace.id] = tabID
    }

    func clearActiveTabID(for workspaceID: UUID) {
        activeTabIDs.removeValue(forKey: workspaceID)
    }

    func beginTabReorder(_ tabID: UUID, in workspace: Workspace) {
        draggedTabID = tabID
        draggedPaneID = nil
        draggedPaneSourceTabID = nil
        draggedConnectionID = nil
        tabInsertionIndex = nil
        previewWorkspaceID = workspace.id
        previewTabOrder = workspace.tabs.map(\.id)
        lastPreviewInsertionIndex = nil
    }

    /// Previews a Chrome-style insertion slot. For a tab drag, the provisional
    /// order moves immediately. Pane and connection drags leave the persisted
    /// tabs untouched and only expose a placeholder slot.
    @discardableResult
    func previewTabInsertion(at requestedIndex: Int, in workspace: Workspace) -> Bool {
        let insertionIndex = min(max(0, requestedIndex), workspace.tabs.count)
        tabInsertionIndex = insertionIndex
        guard let sourceID = draggedTabID else { return true }
        guard previewWorkspaceID == workspace.id,
              lastPreviewInsertionIndex != insertionIndex else { return false }

        var order = previewTabOrder ?? workspace.tabs.map(\.id)
        guard let sourceIndex = order.firstIndex(of: sourceID) else { return false }
        let tabID = order.remove(at: sourceIndex)
        var destination = insertionIndex
        if sourceIndex < destination { destination -= 1 }
        destination = min(max(0, destination), order.count)
        order.insert(tabID, at: destination)
        lastPreviewInsertionIndex = insertionIndex
        guard order != previewTabOrder else { return false }
        previewTabOrder = order
        return true
    }

    func orderedTabs(in workspace: Workspace) -> [WorkspaceTab] {
        guard previewWorkspaceID == workspace.id,
              let order = previewTabOrder,
              order.count == workspace.tabs.count else { return workspace.tabs }
        let tabs = Dictionary(uniqueKeysWithValues: workspace.tabs.map { ($0.id, $0) })
        let ordered = order.compactMap { tabs[$0] }
        return ordered.count == workspace.tabs.count ? ordered : workspace.tabs
    }

    func clearDragState() {
        draggedTabID = nil
        draggedPaneID = nil
        draggedPaneSourceTabID = nil
        draggedConnectionID = nil
        tabDropTarget = nil
        tabDropPaneID = nil
        tabInsertionIndex = nil
        previewWorkspaceID = nil
        previewTabOrder = nil
        lastPreviewInsertionIndex = nil
    }
}
