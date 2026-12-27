import UIKit

/// The Apps drawer's layout (docs/relay-apps-drawer.md, "Content"): sections in order, each with its header; icons four
/// to a row; widgets at the tab's sizes. Every widget was an S square before, and a wide one's picture was cropped (the
/// owner, TestFlight 32296).
///
/// A widget section (Top: the first 2 widgets; More widgets: the rest) is its widgets packed on their own with the
/// tab's packer and metrics (`RelayAppsGridPacker`, `RelayAppsGridMetrics.frames`, the tab's centring, sizes and
/// corners: the tile geometry of infra/relay-browser/relevance/vectors/tile-geometry.json), so the sizes are the tab's
/// and there are no holes where the tab has icons (x may differ from the tab's). Its bands (runs of packer rows no
/// widget spans out of: an L's rows together, two S side by side) stack with the tab's row gap; the half detent runs
/// through Top's first band. Android's drawer lays out the same way.
final class RelayAppsDrawerLayout: UICollectionViewLayout {
    /// A packed widget: its glass frame on the grid and the packer rows its slot takes.
    struct Tile: Equatable {
        var frame: CGRect
        var rows: Range<Int>
    }

    struct Section: Equatable {
        /// The header's height (0: none).
        var header: CGFloat
        /// Icons in the section (when `widgets` is nil).
        var icons: Int
        /// The widgets in order, packed (nil: an icon section).
        var widgets: [Tile]?
    }

    static let iconRowHeight: CGFloat = RelayAppsDrawerView.iconRowHeight
    static let iconInsets = UIEdgeInsets(top: 4.0, left: 10.0, bottom: 4.0, right: 10.0)
    static let widgetInsets = UIEdgeInsets(top: 8.0, left: 0.0, bottom: 8.0, right: 0.0)

    /// The drawer's sections now (asked at every `prepare`).
    var sections: () -> [Section] = { [] }
    private var cells: [[UICollectionViewLayoutAttributes]] = []
    private var headers: [UICollectionViewLayoutAttributes?] = []
    /// Per section, the bottom of its first band (the first widget row; nil: no widgets).
    private(set) var firstBandBottom: [CGFloat?] = []
    private var contentHeight: CGFloat = 0.0
    private var preparedWidth: CGFloat = -1.0

    /// The tab's grid at `width` (the tab's side inset, the gutter): its metrics and its left edge.
    static func grid(width: CGFloat) -> (metrics: RelayAppsGridMetrics, left: CGFloat) {
        let metrics = RelayAppsGridMetrics(width: max(100.0, width - RelayAppsGridMetrics.gutter * 2.0))
        return (metrics, floor((width - metrics.spanWidth(metrics.columns)) / 2.0))
    }

    /// `sizes` packed on their own at `width` with the tab's packer, frames and centring (a widget's glass at the top
    /// of its slot, centred across it, as the tab's `glassFrame`).
    static func packed(_ sizes: [RelayWidgetSize], width: CGFloat) -> [Tile] {
        let grid = self.grid(width: width)
        let placements = RelayAppsGridPacker.pack(sizes.map(\.span), columns: grid.metrics.columns)
        let slots = grid.metrics.frames(placements, left: grid.left)
        return sizes.enumerated().map { index, size in
            let slot = slots[index]
            let glass = grid.metrics.glassSize(size)
            let placement = placements[index]
            return Tile(frame: CGRect(x: slot.minX + floor((slot.width - glass.width) / 2.0), y: slot.minY, width: glass.width, height: glass.height), rows: placement.row ..< placement.row + placement.rows)
        }
    }

    /// The widgets' frames in a section starting at y 0: bands of the tab's rows, stacked with the row gap. Also each
    /// band's bottom.
    static func bands(_ tiles: [Tile]) -> (frames: [CGRect], bottoms: [CGFloat]) {
        guard !tiles.isEmpty else {
            return ([], [])
        }
        // Merge the tiles' row ranges into bands (overlapping ranges: one band).
        var ranges: [Range<Int>] = []
        for rows in tiles.map(\.rows).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = ranges.last, rows.lowerBound < last.upperBound {
                ranges[ranges.count - 1] = last.lowerBound ..< max(last.upperBound, rows.upperBound)
            } else {
                ranges.append(rows)
            }
        }
        var offsets: [(tabTop: CGFloat, y: CGFloat)] = []
        var bottoms: [CGFloat] = []
        var y: CGFloat = 0.0
        for (index, range) in ranges.enumerated() {
            let inBand = tiles.filter { range.contains($0.rows.lowerBound) }
            let tabTop = inBand.map(\.frame.minY).min() ?? 0.0
            let height = (inBand.map(\.frame.maxY).max() ?? tabTop) - tabTop
            if index > 0 {
                y += RelayAppsGridMetrics.rowGap
            }
            offsets.append((tabTop, y))
            y += height
            bottoms.append(y)
        }
        let frames = tiles.map { tile -> CGRect in
            let band = ranges.firstIndex(where: { $0.contains(tile.rows.lowerBound) }) ?? 0
            let offset = offsets[band]
            return CGRect(x: tile.frame.minX, y: offset.y + tile.frame.minY - offset.tabTop, width: tile.frame.width, height: tile.frame.height)
        }
        return (frames, bottoms)
    }

    /// The frames of `sections` at `width` (pure: the layout and its tests use it).
    static func frames(_ sections: [Section], width: CGFloat) -> (cells: [[CGRect]], headers: [CGRect?], firstBandBottom: [CGFloat?], height: CGFloat) {
        var cells: [[CGRect]] = []
        var headers: [CGRect?] = []
        var firstBands: [CGFloat?] = []
        var y: CGFloat = 0.0
        for section in sections {
            let count = section.widgets?.count ?? section.icons
            guard count > 0 else {
                cells.append([])
                headers.append(nil)
                firstBands.append(nil)
                continue
            }
            if section.header > 0.0 {
                headers.append(CGRect(x: 0.0, y: y, width: width, height: section.header))
                y += section.header
            } else {
                headers.append(nil)
            }
            if let tiles = section.widgets {
                y += RelayAppsDrawerLayout.widgetInsets.top
                let laid = self.bands(tiles)
                let top = y
                cells.append(laid.frames.map { $0.offsetBy(dx: 0.0, dy: top) })
                firstBands.append(laid.bottoms.first.map { $0 + top })
                y += (laid.bottoms.last ?? 0.0) + RelayAppsDrawerLayout.widgetInsets.bottom
            } else {
                let insets = RelayAppsDrawerLayout.iconInsets
                y += insets.top
                let cellWidth = floor((width - insets.left - insets.right) / 4.0)
                var frames: [CGRect] = []
                for index in 0 ..< count {
                    let row = index / 4
                    let column = index % 4
                    frames.append(CGRect(x: insets.left + CGFloat(column) * cellWidth, y: y + CGFloat(row) * RelayAppsDrawerLayout.iconRowHeight, width: cellWidth, height: RelayAppsDrawerLayout.iconRowHeight))
                }
                cells.append(frames)
                firstBands.append(nil)
                y += CGFloat((count + 3) / 4) * RelayAppsDrawerLayout.iconRowHeight + insets.bottom
            }
        }
        return (cells, headers, firstBands, y)
    }

    override func prepare() {
        super.prepare()
        guard let collectionView = self.collectionView else {
            return
        }
        let width = collectionView.bounds.width
        self.preparedWidth = width
        let laid = RelayAppsDrawerLayout.frames(self.sections(), width: width)
        self.cells = laid.cells.enumerated().map { section, frames in
            frames.enumerated().map { item, frame in
                let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: item, section: section))
                attributes.frame = frame
                return attributes
            }
        }
        self.headers = laid.headers.enumerated().map { section, frame in
            frame.map { frame in
                let attributes = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, with: IndexPath(item: 0, section: section))
                attributes.frame = frame
                return attributes
            }
        }
        self.firstBandBottom = laid.firstBandBottom
        self.contentHeight = laid.height
    }

    override var collectionViewContentSize: CGSize {
        return CGSize(width: self.collectionView?.bounds.width ?? 0.0, height: self.contentHeight)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var out = self.headers.compactMap { $0 }.filter { $0.frame.intersects(rect) }
        for section in self.cells {
            out.append(contentsOf: section.filter { $0.frame.intersects(rect) })
        }
        return out
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section < self.cells.count, indexPath.item < self.cells[indexPath.section].count else {
            return nil
        }
        return self.cells[indexPath.section][indexPath.item]
    }

    override func layoutAttributesForSupplementaryView(ofKind elementKind: String, at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard elementKind == UICollectionView.elementKindSectionHeader, indexPath.section < self.headers.count else {
            return nil
        }
        return self.headers[indexPath.section]
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        return newBounds.width != self.preparedWidth
    }
}
