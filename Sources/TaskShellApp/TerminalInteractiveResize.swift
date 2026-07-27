import AppKit

/// Coordinates layout gestures that would otherwise resize every mounted
/// SwiftTerm view on every pointer update.
///
/// SwiftTerm reflows its scrollback and reports a new PTY size whenever its
/// frame size changes. During an interactive drag we therefore keep each
/// terminal's grid fixed, clip it to its changing container, and commit the
/// final size once the last gesture ends.
@MainActor
final class TerminalInteractiveResizeCoordinator {
    struct Token: Hashable {
        fileprivate let id = UUID()
    }

    private let containers = NSHashTable<RuntimeContainerView>.weakObjects()
    private var activeTokens: Set<Token> = []

    var isActive: Bool { !activeTokens.isEmpty }
    var activeTokenCount: Int { activeTokens.count }

    func register(_ container: RuntimeContainerView) {
        containers.add(container)
        if isActive {
            container.setCoordinatedResizeActive(true)
        }
    }

    func unregister(_ container: RuntimeContainerView) {
        containers.remove(container)
        container.setCoordinatedResizeActive(false)
    }

    @discardableResult
    func begin() -> Token {
        let token = Token()
        let wasInactive = activeTokens.isEmpty
        activeTokens.insert(token)
        if wasInactive {
            PerformanceSignposts.event("ResizeFreeze")
            for container in containers.allObjects {
                container.setCoordinatedResizeActive(true)
            }
        }
        return token
    }

    func end(_ token: Token) {
        guard activeTokens.remove(token) != nil else { return }
        guard activeTokens.isEmpty else { return }
        for container in containers.allObjects {
            container.setCoordinatedResizeActive(false)
        }
    }
}
