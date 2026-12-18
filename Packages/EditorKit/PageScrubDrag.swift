import Foundation

/// A held thumb maps finger travel to the entire document. Discard initial
/// jitter before applying that scale, and ignore a drag across the track.
struct PageScrubDrag {
    static let movementTolerance: CGFloat = 6
    private let origin: CGPoint
    private let initialOffset: CGFloat
    private let horizontal: Bool
    private enum Phase { case waiting, dragging, rejected }
    private var phase = Phase.waiting
    var moved: Bool { phase == .dragging }

    init(origin: CGPoint, offset: CGFloat, horizontal: Bool) {
        self.origin = origin
        self.initialOffset = offset
        self.horizontal = horizontal
    }

    mutating func offset(at point: CGPoint, range: (lower: CGFloat, span: CGFloat), travel: CGFloat) -> CGFloat? {
        guard phase != .rejected, travel > 0, range.span > 0 else { return nil }
        let dx = point.x - origin.x, dy = point.y - origin.y
        let along = horizontal ? dx : dy, cross = horizontal ? dy : dx
        let threshold = Self.movementTolerance
        if phase == .waiting {
            guard max(abs(along), abs(cross)) > threshold else { return nil }
            guard abs(along) > abs(cross) * 1.15 else { phase = .rejected; return nil }
            phase = .dragging
        }
        let delta = along - min(threshold, max(-threshold, along))
        let target = initialOffset + delta * range.span / travel
        return min(range.lower + range.span, max(range.lower, target))
    }
}
