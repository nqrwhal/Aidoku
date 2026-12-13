//
//  VerticalContentOffsetPreservingLayout.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 3/1/23.
//  Thanks to Mantton (https://github.com/Mantton) for this.
//

import UIKit
import AsyncDisplayKit

class VerticalContentOffsetPreservingLayout: UICollectionViewFlowLayout {

    private(set) var isChangingCellsAbove: Bool = false
    var onOffsetPreserved: ((CGPoint) -> Void)?

    func preserveOffsetAcrossChangeAbove() {
        isChangingCellsAbove = true
    }

    var spacing: CGFloat {
        get { minimumLineSpacing }
        set { minimumLineSpacing = newValue }
    }

    private var scale: CGFloat = 1

    private var contentSize = CGSize.zero
    override var collectionViewContentSize: CGSize {
        contentSize
    }

    private var currentAttributes: [IndexPath: UICollectionViewLayoutAttributes] = [:]
    private var orderedAttributes: [UICollectionViewLayoutAttributes] = []
    private var itemIdentifiers: [IndexPath: AnyHashable] = [:]
    private var indexPathByIdentifier: [AnyHashable: IndexPath] = [:]

    private struct ViewportAnchor {
        let indexPath: IndexPath
        // the anchored node, so the anchor follows its page if sections change above it
        let identifier: AnyHashable?
        let position: CGPoint
    }

    private var preservedViewportAnchor: ViewportAnchor?

    func preserveVisiblePosition() {
        guard let collectionView else { return }

        let bounds = collectionView.bounds
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard
            let attributes = layoutAttributesForElements(in: bounds)?
                .filter({ $0.representedElementCategory == .cell && $0.frame.width > 0 && $0.frame.height > 0 })
                .min(by: {
                    let first = max($0.frame.minY - center.y, center.y - $0.frame.maxY, 0)
                    let second = max($1.frame.minY - center.y, center.y - $1.frame.maxY, 0)
                    return first < second
                })
        else {
            preservedViewportAnchor = nil
            return
        }

        preservedViewportAnchor = ViewportAnchor(
            indexPath: attributes.indexPath,
            identifier: itemIdentifiers[attributes.indexPath],
            position: CGPoint(
                x: (center.x - attributes.frame.minX) / attributes.frame.width,
                y: (center.y - attributes.frame.minY) / attributes.frame.height
            )
        )
    }

    func clearPreservedPosition() {
        preservedViewportAnchor = nil
    }

    override init() {
        super.init()
        scrollDirection = .vertical
        minimumInteritemSpacing = 0
        minimumLineSpacing = 0
        sectionInset = .zero
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func firstAttributeIndex(withMaxYGreaterThan y: CGFloat) -> Int {
        var low = 0
        var high = orderedAttributes.count
        while low < high {
            let mid = low + (high - low) / 2
            if orderedAttributes[mid].frame.maxY > y {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return low
    }

    private func firstAttributeIndex(withMaxYAtLeast y: CGFloat) -> Int {
        var low = 0
        var high = orderedAttributes.count
        while low < high {
            let mid = low + (high - low) / 2
            if orderedAttributes[mid].frame.maxY >= y {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return low
    }

    override func prepare() {
        guard let collectionView else { return }

        // Anchor the top visible cell using the previous layout (O(log N) via sorted orderedAttributes)
        let anchor: UICollectionViewLayoutAttributes?
        if isChangingCellsAbove {
            let idx = firstAttributeIndex(withMaxYGreaterThan: collectionView.contentOffset.y)
            anchor = idx < orderedAttributes.count ? orderedAttributes[idx] : nil
        } else {
            anchor = nil
        }
        let anchorIdentifier = anchor.flatMap { itemIdentifiers[$0.indexPath] }
        let oldAnchorY = anchor?.frame.minY
        isChangingCellsAbove = false

        let sectionCount = collectionView.numberOfSections
        var totalItems = 0
        for section in 0..<sectionCount {
            totalItems += collectionView.numberOfItems(inSection: section)
        }

        // calculate collection view size
        currentAttributes.removeAll(keepingCapacity: true)
        currentAttributes.reserveCapacity(totalItems)
        orderedAttributes.removeAll(keepingCapacity: true)
        orderedAttributes.reserveCapacity(totalItems)
        itemIdentifiers.removeAll(keepingCapacity: true)
        itemIdentifiers.reserveCapacity(totalItems)
        indexPathByIdentifier.removeAll(keepingCapacity: true)
        indexPathByIdentifier.reserveCapacity(totalItems)

        var origin: CGFloat = 0
        let width = collectionView.bounds.size.width

        for section in 0..<sectionCount {
            let itemCount = collectionView.numberOfItems(inSection: section)
            for itemIndex in 0..<itemCount {
                let indexPath = IndexPath(item: itemIndex, section: section)
                let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)

                let size = CGSize(width: width, height: getHeight(for: indexPath))
                attributes.frame = CGRect(origin: CGPoint(x: 0, y: origin), size: size)
                currentAttributes[indexPath] = attributes
                orderedAttributes.append(attributes)
                if let identifier = itemIdentifier(for: indexPath) {
                    itemIdentifiers[indexPath] = identifier
                    indexPathByIdentifier[identifier] = indexPath
                }

                origin += attributes.frame.size.height + minimumLineSpacing
            }
        }

        // scale for zoom
        let size = CGSize(width: width, height: origin)
        let transform = CGAffineTransform(scaleX: scale, y: scale)
        contentSize = size.applying(transform)

        if scale != 1, size.width > 0, origin > 0 {
            // adjust cells for zoom
            let xRatio = contentSize.width / size.width
            let yRatio = contentSize.height / origin
            for attributes in orderedAttributes {
                let origFrame = attributes.frame
                let frame = CGRect(
                    origin: CGPoint(
                        x: origFrame.origin.x * xRatio,
                        y: origFrame.origin.y * yRatio
                    ),
                    size: origFrame.size.applying(transform)
                )
                // setting frame without transform doesn't scale content,
                // and setting frame with transform messes up the scale
                attributes.transform = transform
                attributes.center = CGPoint(
                    x: frame.origin.x + frame.width / 2,
                    y: frame.origin.y + frame.height / 2
                )
            }
        }

        // Only movement of the anchor counts, not resizing of cells
        if
            let anchorIdentifier, let oldAnchorY,
            let newIndexPath = indexPathByIdentifier[anchorIdentifier],
            let newAnchorY = currentAttributes[newIndexPath]?.frame.minY
        {
            UIView.performWithoutAnimation {
                let offset = CGPoint(
                    x: collectionView.contentOffset.x,
                    y: collectionView.contentOffset.y + newAnchorY - oldAnchorY
                )
                collectionView.contentOffset = offset
                onOffsetPreserved?(offset)
            }
        }
    }

    func itemIdentifier(for indexPath: IndexPath) -> AnyHashable? {
        guard
            let collectionView = collectionView as? ASCollectionView,
            let node = collectionView.collectionNode?.nodeForItem(at: indexPath)
        else { return nil }
        return ObjectIdentifier(node)
    }

    func getHeight(for indexPath: IndexPath) -> CGFloat {
        guard
            let collectionView = collectionView as? ASCollectionView,
            let collectionNode = collectionView.collectionNode,
            let node = collectionNode.nodeForItem(at: indexPath) as? HeightQueryable
        else {
            return 0
        }
        return node.getHeight(for: collectionView.bounds.size)
    }

    func getHeightFor(section: Int, range: Range<Int>? = nil) -> CGFloat {
        var height: CGFloat = 0
        let range = range ?? 0..<(collectionView?.numberOfItems(inSection: section) ?? 0)
        for idx in range {
            let indexPath = IndexPath(item: idx, section: section)
            let attributes = currentAttributes[indexPath]
            height += attributes?.frame.height ?? 0
        }
        return height * scale
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        currentAttributes[indexPath]
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !orderedAttributes.isEmpty else { return [] }
        let startIndex = firstAttributeIndex(withMaxYAtLeast: rect.minY)
        var attributes: [UICollectionViewLayoutAttributes] = []
        var idx = startIndex
        while idx < orderedAttributes.count {
            let attr = orderedAttributes[idx]
            if attr.frame.minY > rect.maxY {
                break
            }
            if rect.intersects(attr.frame) {
                attributes.append(attr)
            }
            idx += 1
        }
        return attributes
    }

    override func targetContentOffset(forProposedContentOffset proposedContentOffset: CGPoint) -> CGPoint {
        preservedContentOffset() ?? proposedContentOffset
    }

    /// The content offset that puts the preserved anchor back at the center of the current bounds.
    func preservedContentOffset() -> CGPoint? {
        guard let collectionView, let anchor = preservedViewportAnchor else { return nil }

        let indexPath = if let identifier = anchor.identifier {
            indexPathByIdentifier[identifier]
        } else {
            anchor.indexPath
        }
        guard let indexPath, let attributes = layoutAttributesForItem(at: indexPath) else { return nil }

        let frame = attributes.frame
        let size = collectionView.bounds.size
        let inset = collectionView.adjustedContentInset
        let minimum = CGPoint(x: -inset.left, y: -inset.top)
        let maximum = CGPoint(
            x: max(minimum.x, collectionViewContentSize.width - size.width + inset.right),
            y: max(minimum.y, collectionViewContentSize.height - size.height + inset.bottom)
        )

        return CGPoint(
            x: min(max(frame.minX + frame.width * anchor.position.x - size.width / 2, minimum.x), maximum.x),
            y: min(max(frame.minY + frame.height * anchor.position.y - size.height / 2, minimum.y), maximum.y)
        )
    }
}

// MARK: - Zoom Support
extension VerticalContentOffsetPreservingLayout: @MainActor ZoomableLayoutProtocol {
    func getScale() -> CGFloat {
        scale
    }

    func setScale(_ scale: CGFloat) {
        self.scale = scale
    }
}
