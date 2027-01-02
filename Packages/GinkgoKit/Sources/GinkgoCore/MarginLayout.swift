import CoreGraphics

/// Places margin items (cards, marks) next to their anchors without overlapping.
public enum MarginLayout {
    public struct Item<ID: Hashable & Sendable>: Hashable, Sendable {
        public var id: ID
        /// Where the item would like to start: the top of its anchor, in the column's coordinates.
        public var anchorY: CGFloat
        public var height: CGFloat

        public init(id: ID, anchorY: CGFloat, height: CGFloat) {
            self.id = id
            self.anchorY = anchorY
            self.height = height
        }
    }

    /// Each item starts at its anchor, or just below the previous item if that would overlap.
    /// Returns the top of every item, keyed by id.
    public static func stack<ID>(_ items: [Item<ID>], gap: CGFloat = 10) -> [ID: CGFloat] {
        var tops: [ID: CGFloat] = [:]
        var floor = -CGFloat.infinity
        for item in items.sorted(by: { $0.anchorY < $1.anchorY }) {
            let top = max(item.anchorY, floor)
            tops[item.id] = top
            floor = top + item.height + gap
        }
        return tops
    }

    /// Like `stack`, but inside `range` and never overlapping. When the items cannot all fit, the last ones are left
    /// out of the result (never `keeping`, nor the only one left), for the caller to show some other way.
    public static func fit<ID>(_ items: [Item<ID>], in range: ClosedRange<CGFloat>, gap: CGFloat = 10,
                               keeping kept: ID? = nil) -> [ID: CGFloat] {
        var shown = items.sorted { $0.anchorY < $1.anchorY }
        func total() -> CGFloat { shown.reduce(-gap) { $0 + $1.height + gap } }
        while shown.count > 1, total() > range.upperBound - range.lowerBound,
              let index = shown.lastIndex(where: { $0.id != kept }) {
            shown.remove(at: index)
        }
        var tops = stack(shown.map { Item(id: $0.id, anchorY: max($0.anchorY, range.lowerBound), height: $0.height) }, gap: gap)
        // Push up from the bottom edge. The total fits, so this never runs past the top.
        var limit = range.upperBound
        for item in shown.reversed() {
            let top = max(range.lowerBound, min(tops[item.id] ?? item.anchorY, limit - item.height))
            tops[item.id] = top
            limit = top - gap
        }
        return tops
    }
}
