import Foundation

/// Rows are stable pairs in server order. Both drawing and hit testing use this geometry.
public struct AgentGrid {
    public static let headerHeight: CGFloat = 58
    public let box: CGRect
    public let row: CGFloat
    public let visibleRows: Int
    public let maxStart: Int
    private let count: Int

    public init(size: CGSize, count: Int, direct: Bool) {
        self.count = count
        let rows = (count + 1) / 2
        let top: CGFloat = direct ? Self.headerHeight + 8 : 8
        let available = max(44, size.height - top - 28)
        row = min(68, max(44, floor(available / CGFloat(max(rows, 1)))))
        visibleRows = min(rows, Int(available / row))
        maxStart = rows - visibleRows
        let height = CGFloat(visibleRows) * row + 20
        let width = min(560, max(20, size.width - 16))
        box = CGRect(x: (size.width - width) / 2, y: direct ? top : (size.height - height) / 2,
                     width: width, height: height)
    }

    public func hit(_ point: CGPoint, firstRow: Int) -> Int? {
        guard box.insetBy(dx: 10, dy: 10).contains(point) else { return nil }
        let index = (firstRow + Int((point.y - box.minY - 10) / row)) * 2 + (point.x < box.midX ? 0 : 1)
        return index < count ? index : nil
    }

    /// Move only when the highlight leaves the visible rows.
    public func start(showing index: Int, from firstRow: Int) -> Int {
        min(maxStart, min(index / 2, max(firstRow, index / 2 - visibleRows + 1)))
    }
}

/// Relative motion starts at the current agent, independent of where the fingers land.
public struct AgentGridScrub {
    public let origin: Int
    private let count: Int
    private var row: Int
    private var column: Int
    private var remainder = CGPoint.zero
    public var index: Int { min(count - 1, row * 2 + column) }

    public init(origin: Int, count: Int) {
        self.origin = origin
        self.count = count
        row = origin / 2
        column = origin % 2
    }

    /// Each finger contributes only its own movement, so lifting one never shifts focus.
    public mutating func move(by delta: CGPoint) {
        remainder.x += delta.x
        remainder.y += delta.y
        Self.advance(&column, limit: 1, distance: &remainder.x, stride: 56)
        Self.advance(&row, limit: (count - 1) / 2, distance: &remainder.y, stride: 44)
    }

    private static func advance(_ position: inout Int, limit: Int, distance: inout CGFloat, stride: CGFloat) {
        let threshold = stride / 2 + 4
        while position < limit && distance >= threshold { position += 1; distance -= stride }
        while position > 0 && distance <= -threshold { position -= 1; distance += stride }
        if position == 0 { distance = max(0, distance) }
        if position == limit { distance = min(0, distance) }
    }
}
