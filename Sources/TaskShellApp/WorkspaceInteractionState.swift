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
    private var activePaneIDs: [UUID: UUID] = [:]

    /// Monotonic version of the selection projections (active tab / active
    /// pane) alone, so `AppModel.selectedWorkspace` can memoize on it.
    ///
    /// Drag preview state is deliberately excluded: `selectedWorkspace` never
    /// reads it, and folding `previewTabOrder` in would invalidate the memo on
    /// every drag sample — re-introducing exactly the per-frame workspace copy
    /// this type exists to avoid.
    private(set) var selectionGeneration: UInt64 = 0

    var draggedTabID: UUID?
    var draggedPaneID: UUID?
    var draggedPaneSourceTabID: UUID?
    var tabDropTarget: TabDockEdge?
    var tabDropPaneID: UUID?
    /// Value snapshots taken once at drag start. Dock previews render from
    /// these instead of copying the whole selected workspace per drag frame;
    /// drops are the only mid-drag mutation and they end the drag.
    var draggedSourceTabSnapshot: WorkspaceTab?
    var draggedItemTitleSnapshot: String?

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
        guard workspace.tabs.contains(where: { $0.id == tabID }),
              activeTabIDs[workspace.id] != tabID else { return }
        activeTabIDs[workspace.id] = tabID
        selectionGeneration &+= 1
    }

    func clearActiveTabID(for workspaceID: UUID) {
        guard activeTabIDs.removeValue(forKey: workspaceID) != nil else { return }
        selectionGeneration &+= 1
    }

    // Pane focus follows the same contract as tab selection: transient here,
    // persisted into the archive only after the debounce settles.
    func activePaneID(in tab: WorkspaceTab) -> UUID {
        if let candidate = activePaneIDs[tab.id],
           tab.paneTree.terminalIDs.contains(candidate) {
            return candidate
        }
        return tab.activePaneID
    }

    func setActivePaneID(_ paneID: UUID, in tab: WorkspaceTab) {
        guard tab.paneTree.terminalIDs.contains(paneID),
              activePaneIDs[tab.id] != paneID else { return }
        activePaneIDs[tab.id] = paneID
        selectionGeneration &+= 1
    }

    func clearActivePaneID(for tabID: UUID) {
        guard activePaneIDs.removeValue(forKey: tabID) != nil else { return }
        selectionGeneration &+= 1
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
        draggedSourceTabSnapshot = nil
        draggedItemTitleSnapshot = nil
        previewWorkspaceID = nil
        previewTabOrder = nil
        lastPreviewTargetID = nil
    }
}
