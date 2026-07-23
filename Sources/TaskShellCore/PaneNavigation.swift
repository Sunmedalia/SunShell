import CoreGraphics
import Foundation

public enum PaneDirection: String, CaseIterable, Codable, Sendable {
    case left, right, up, down
}

public extension PaneNode {
    func updatingSplit(id target: UUID, ratio: Double) -> PaneNode {
        switch self {
        case .terminal:
            return self
        case .split(let id, let axis, let oldRatio, let first, let second):
            return .split(
                id: id,
                axis: axis,
                ratio: id == target ? min(0.9, max(0.1, ratio)) : oldRatio,
                first: first.updatingSplit(id: target, ratio: ratio),
                second: second.updatingSplit(id: target, ratio: ratio)
            )
        }
    }

    func equalizingSplits() -> PaneNode {
        switch self {
        case .terminal:
            return self
        case .split(let id, let axis, _, let first, let second):
            return .split(
                id: id,
                axis: axis,
                ratio: 0.5,
                first: first.equalizingSplits(),
                second: second.equalizingSplits()
            )
        }
    }

    func terminalRects(in rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [UUID: CGRect] {
        switch self {
        case .terminal(let session):
            return [session.id: rect]
        case .split(_, let axis, let ratio, let first, let second):
            let firstRect: CGRect
            let secondRect: CGRect
            if axis == .horizontal {
                firstRect = CGRect(
                    x: rect.minX,
                    y: rect.minY,
                    width: rect.width * ratio,
                    height: rect.height
                )
                secondRect = CGRect(
                    x: firstRect.maxX,
                    y: rect.minY,
                    width: rect.width * (1 - ratio),
                    height: rect.height
                )
            } else {
                firstRect = CGRect(
                    x: rect.minX,
                    y: rect.minY,
                    width: rect.width,
                    height: rect.height * ratio
                )
                secondRect = CGRect(
                    x: rect.minX,
                    y: firstRect.maxY,
                    width: rect.width,
                    height: rect.height * (1 - ratio)
                )
            }
            return first.terminalRects(in: firstRect).merging(second.terminalRects(in: secondRect)) { $1 }
        }
    }

    func neighbor(of id: UUID, direction: PaneDirection) -> UUID? {
        let rects = terminalRects()
        guard let source = rects[id] else { return nil }
        return rects.filter { $0.key != id }.compactMap { candidate -> (UUID, Double)? in
            let dx = candidate.value.midX - source.midX
            let dy = candidate.value.midY - source.midY
            let valid = switch direction {
            case .left: dx < 0
            case .right: dx > 0
            case .up: dy < 0
            case .down: dy > 0
            }
            guard valid else { return nil }
            let isHorizontal = direction == .left || direction == .right
            let primary = isHorizontal ? abs(dx) : abs(dy)
            let secondary = isHorizontal ? abs(dy) : abs(dx)
            return (candidate.key, primary + secondary * 2)
        }.min { $0.1 < $1.1 }?.0
    }
}
