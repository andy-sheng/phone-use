/// Columns and rows for showing several device pictures at once, every cell shaped like the
/// pictures. The iPhone lays out its screen and its combined recordings with it.
public struct RemoteGrid: Equatable, Sendable {
    public let columns: Int
    public let rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = max(columns, 1)
        self.rows = max(rows, 1)
    }

    /// The largest cell `aspect` times as tall as wide whose grid fits a `width` × `height` area
    /// with `spacing` between cells.
    public func cell(width: Double, height: Double, spacing: Double = 0, aspect: Double) -> (width: Double, height: Double) {
        let aspect = Self.usable(aspect)
        let across = (width - spacing * Double(columns - 1)) / Double(columns)
        let down = (height - spacing * Double(rows - 1)) / Double(rows)
        let cellWidth = max(0, min(across, down / aspect))
        return (cellWidth, cellWidth * aspect)
    }

    /// The grid that shows `count` pictures, `aspect` times as tall as wide, at the largest size a
    /// `width` × `height` area allows. Of equally good grids, the one with fewer columns wins.
    public static func fitting(_ count: Int, aspect: Double, width: Double, height: Double, spacing: Double = 0) -> RemoteGrid {
        let count = max(count, 1)
        var best = RemoteGrid(columns: 1, rows: count)
        // Cells are never narrower than zero, so the first grid always wins over this.
        var bestWidth = -1.0
        for columns in 1...count {
            let grid = RemoteGrid(columns: columns, rows: (count + columns - 1) / columns)
            let cellWidth = grid.cell(width: width, height: height, spacing: spacing, aspect: aspect).width
            // Rounding alone must not trade a grid for a wider one.
            if cellWidth > bestWidth + max(abs(bestWidth), 1) * 1e-9 {
                best = grid
                bestWidth = cellWidth
            }
        }
        return best
    }

    /// How many of `count` pictures one page shows, when every picture at once would leave cells
    /// narrower than `minimumWidth`: as many as keep cells that wide, and at least one. Pages
    /// keep the device under a finger from being too small to touch accurately.
    public static func pageCapacity(_ count: Int, aspect: Double, width: Double, height: Double, spacing: Double = 0,
                                    minimumWidth: Double) -> Int {
        let count = max(count, 1)
        func fits(_ shown: Int) -> Bool {
            let grid = fitting(shown, aspect: aspect, width: width, height: height, spacing: spacing)
            return grid.cell(width: width, height: height, spacing: spacing, aspect: aspect).width >= minimumWidth
        }
        if fits(count) { return count }
        // Fewer pictures never make the largest cell smaller, so the count that fits is a bound.
        var low = 1, high = count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(middle) { low = middle } else { high = middle - 1 }
        }
        return low
    }

    private static func usable(_ aspect: Double) -> Double {
        aspect.isFinite && aspect > 0 ? aspect : 1
    }
}
