import Foundation
import UIKit

/// The Apps tab's `UICollectionViewLayout`: the packer's placements (`RelayAppsGridPacker`) on the grid's metrics,
/// computed once per change of the items or the width, so scrolling only reads frames.
final class RelayAppsGridLayout: UICollectionViewLayout {
    var items: [RelayAppsGridItem] = [] {
        didSet {
            if self.items != oldValue {
                self.invalidateLayout()
            }
        }
    }
    /// The side inset of the grid (the gutter plus the safe area).
    var sideInset: CGFloat = RelayAppsGridMetrics.gutter
    private(set) var metrics = RelayAppsGridMetrics(width: 362.0)
    private var frames: [CGRect] = []
    private var attributes: [UICollectionViewLayoutAttributes] = []
    private var contentHeight: CGFloat = 0.0
    private var preparedWidth: CGFloat = -1.0
    private var preparedItems: [RelayAppsGridItem] = []
    private var preparedInset: CGFloat = -1.0

    override func prepare() {
        super.prepare()
        guard let collectionView = self.collectionView else {
            return
        }
        let width = collectionView.bounds.width
        if width == self.preparedWidth, self.items == self.preparedItems, self.sideInset == self.preparedInset {
            return
        }
        self.preparedWidth = width
        self.preparedItems = self.items
        self.preparedInset = self.sideInset
        self.metrics = RelayAppsGridMetrics(width: max(100.0, width - self.sideInset * 2.0))
        let placements = RelayAppsGridPacker.pack(self.items.map(\.span), columns: self.metrics.columns)
        let rowPitch = RelayAppsGridMetrics.iconRowHeight + RelayAppsGridMetrics.rowGap
        let columnPitch = self.metrics.columnWidth + RelayAppsGridMetrics.gutter
        // Centre the grid (the column width is rounded down to half points).
        let used = self.metrics.spanWidth(self.metrics.columns)
        let left = floor((width - used) / 2.0)
        var frames: [CGRect] = []
        var attributes: [UICollectionViewLayoutAttributes] = []
        var maxY: CGFloat = 0.0
        for (index, placement) in placements.enumerated() {
            let frame = CGRect(x: left + CGFloat(placement.column) * columnPitch, y: CGFloat(placement.row) * rowPitch, width: self.metrics.spanWidth(placement.columns), height: self.metrics.rowsHeight(placement.rows))
            frames.append(frame)
            let item = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
            item.frame = frame
            attributes.append(item)
            maxY = max(maxY, frame.maxY)
        }
        self.frames = frames
        self.attributes = attributes
        self.contentHeight = maxY
    }

    override var collectionViewContentSize: CGSize {
        return CGSize(width: self.collectionView?.bounds.width ?? 0.0, height: self.contentHeight)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        // Rows are in order: a linear scan over at most a few hundred frames.
        return self.attributes.filter { $0.frame.intersects(rect) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        return indexPath.item < self.attributes.count ? self.attributes[indexPath.item] : nil
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        return newBounds.width != self.preparedWidth
    }

    override func invalidateLayout() {
        self.preparedWidth = -1.0
        super.invalidateLayout()
    }

    /// The slot of item `index` in content coordinates.
    func frame(at index: Int) -> CGRect? {
        return index < self.frames.count ? self.frames[index] : nil
    }

    /// A widget's glass inside its slot: top-aligned and centred.
    func glassFrame(at index: Int, size: RelayWidgetSize) -> CGRect? {
        guard let slot = self.frame(at: index) else {
            return nil
        }
        let glass = self.metrics.glassSize(size)
        return CGRect(x: slot.minX + floor((slot.width - glass.width) / 2.0), y: slot.minY, width: glass.width, height: glass.height)
    }
}
