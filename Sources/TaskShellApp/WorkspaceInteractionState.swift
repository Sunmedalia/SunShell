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
    var draggedConnectionID: UUID?
    var tabDropTarget: TabDockEdge?
    var tabDropPaneID: UUID?
    /// Value snapshots taken once at drag start. Dock previews render from
    /// these instead of copying the whole selected workspace per drag frame;
    /// drops are the only mid-drag mutation and they end the drag.
    var draggedSourceTabSnapshot: WorkspaceTab?
    var draggedItemTitleSnapshot: String?
    /// Where a dragged pane or connection would land as a tab. Tab drags use
    /// the same value when driven by an explicit insertion-slot update.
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
        draggedConnectionID = nil
        tabInsertionIndex = nil
        previewWorkspaceID = workspace.id
        previewTabOrder = workspace.tabs.map(\.id)
        lastPreviewInsertionIndex = nil
    }

    /// Continuous reorder: recomputed on every `dropUpdated` tick rather than
    /// only when the drag crosses into a whole new tab's hit-region.
    /// `placeAfter` picks which side of `targetID` the dragged tab lands on
    /// (Chrome's swap-at-midpoint behavior). The trailing equality guard is
    /// the only de-dupe — a plain O(n) UUID-array comparison, cheap even at
    /// pointer-sample rate.
    @discardableResult
    func previewTabPosition(over targetID: UUID, placeAfter: Bool, in workspace: Workspace) -> Bool {
        guard previewWorkspaceID == workspace.id,
              let sourceID = draggedTabID,
              sourceID != targetID else { return false }
        var order = previewTabOrder ?? workspace.tabs.map(\.id)
        guard let sourceIndex = order.firstIndex(of: sourceID),
              let targetIndex = order.firstIndex(of: targetID) else { return false }
        var destinationIndex = placeAfter ? targetIndex + 1 : targetIndex
        if sourceIndex < destinationIndex { destinationIndex -= 1 }
        destinationIndex = min(max(destinationIndex, 0), order.count - 1)
        guard destinationIndex != sourceIndex else { return false }
        let tabID = order.remove(at: sourceIndex)
        order.insert(tabID, at: destinationIndex)
        lastPreviewInsertionIndex = nil
        guard order != previewTabOrder else { return false }
        previewTabOrder = order
        return true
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
        draggedSourceTabSnapshot = nil
        draggedItemTitleSnapshot = nil
        tabInsertionIndex = nil
        previewWorkspaceID = nil
        previewTabOrder = nil
        lastPreviewInsertionIndex = nil
    }
}
