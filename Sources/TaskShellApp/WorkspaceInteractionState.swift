import Foundation
import Observation
import TaskShellCore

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
    var tabDropTarget: TabDockEdge?
    var tabDropPaneID: UUID?

    private(set) var previewWorkspaceID: UUID?
    private(set) var previewTabOrder: [UUID]?
    private var lastPreviewTargetID: UUID?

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
        previewWorkspaceID = workspace.id
        previewTabOrder = workspace.tabs.map(\.id)
        lastPreviewTargetID = nil
    }

    @discardableResult
    func previewTabPosition(over targetID: UUID, in workspace: Workspace) -> Bool {
        guard previewWorkspaceID == workspace.id,
              let sourceID = draggedTabID,
              sourceID != targetID,
              lastPreviewTargetID != targetID else { return false }
        var order = previewTabOrder ?? workspace.tabs.map(\.id)
        guard let sourceIndex = order.firstIndex(of: sourceID),
              let targetIndex = order.firstIndex(of: targetID),
              sourceIndex != targetIndex else { return false }
        let tabID = order.remove(at: sourceIndex)
        order.insert(tabID, at: min(targetIndex, order.count))
        guard order != previewTabOrder else { return false }
        previewTabOrder = order
        lastPreviewTargetID = targetID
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
        tabDropTarget = nil
        tabDropPaneID = nil
        previewWorkspaceID = nil
        previewTabOrder = nil
        lastPreviewTargetID = nil
    }
}
