//
//  ZoomableCollectionView.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 12/21/22.
//

import AsyncDisplayKit
import Gifu
import SwiftUI
import UIKit
import VisionKit

class ZoomableCollectionView: ASDisplayNode {
    let collectionNode: ASCollectionNode
    let scrollNode = ASScrollNode()
    let layout: UICollectionViewLayout
    private let dummyZoomView: UIView

    var onZoomScaleChanged: ((CGFloat) -> Void)?
    var doubleTapEnabled: Bool {
        get { zoomingTap.isEnabled }
        set { zoomingTap.isEnabled = newValue }
    }

    private lazy var zoomingTap: UITapGestureRecognizer = {
        let zoomingTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        zoomingTap.numberOfTapsRequired = 2
        return zoomingTap
    }()

    private var tempGestures: [(parent: UIView, gesture: UIGestureRecognizer)] = []
    private var lastHit = Date.distantPast

    private final class DisplayLinkProxy: NSObject {
        weak var target: ZoomableCollectionView?

        init(target: ZoomableCollectionView) {
            self.target = target
        }

        @MainActor
        @objc func tick(_ displayLink: CADisplayLink) {
            if let target {
                target.handleZoomDisplayLink(displayLink)
            } else {
                displayLink.invalidate()
            }
        }
    }

    private struct ZoomAnimationState {
        let startTime: CFTimeInterval
        let duration: CFTimeInterval
        let fromScale: CGFloat
        let toScale: CGFloat
        let zoomOut: Bool
        let startX: CGFloat
        let startY: CGFloat
        let xLoc: CGFloat
        let yLoc: CGFloat
        let boundsWidth: CGFloat
        let boundsHeight: CGFloat
    }

    private var zoomDisplayLink: CADisplayLink?
    private var zoomAnimationState: ZoomAnimationState?

    deinit {
        zoomDisplayLink?.invalidate()
    }

    @MainActor
    init(layout: UICollectionViewLayout) {
        self.layout = layout
        collectionNode = ASCollectionNode(collectionViewLayout: layout)
        dummyZoomView = UIView(frame: .zero)
        super.init()

        automaticallyManagesSubnodes = true
        collectionNode.backgroundColor = .clear

        if let layout = layout as? VerticalContentOffsetPreservingLayout {
            layout.onOffsetPreserved = { [weak self] offset in
                guard let self else { return }
                self.adjustContentSize()
                self.scrollNode.view.contentOffset = offset
            }
        }

        // remove gesture recognizers from the collection view (in order to use scroll view's)
//        collectionNode.view.gestureRecognizers?.forEach {
//            collectionNode.view.removeGestureRecognizer($0)
//        }

        scrollNode.view.delegate = self

        // bounce not supported since it doesn't call scrollViewDidZoom
        scrollNode.view.bouncesZoom = false
        scrollNode.view.addSubview(dummyZoomView)

        dummyZoomView.addGestureRecognizer(zoomingTap)
        dummyZoomView.isUserInteractionEnabled = true
    }

    override func layoutSpecThatFits(_ constrainedSize: ASSizeRange) -> ASLayoutSpec {
        ASOverlayLayoutSpec(child: collectionNode, overlay: scrollNode)
    }

    override func layoutDidFinish() {
        super.layoutDidFinish()
        Task { @MainActor in
            adjustContentSize()
        }
    }

    @MainActor
    func adjustContentSize() {
        let size = layout.collectionViewContentSize
        scrollNode.view.contentSize = size
        dummyZoomView.frame = CGRect(origin: .zero, size: size)
    }

    private var allowNextTouchPassThrough = false

    // move force touch gestures on cell nodes to scroll node and then remove on next hit
    // if the gestures aren't removed, new ones wont work
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let orig = collectionNode.hitTest(convert(point, to: collectionNode), with: event)
        if let orig {
            if allowNextTouchPassThrough {
                allowNextTouchPassThrough = false
                return orig
            }
            lazy var origType = String(describing: type(of: orig))
            if orig is DictionaryOverlayButton {
                return orig
            } else if orig is _ASDisplayView || orig is GIFImageView {
                if lastHit.timeIntervalSinceNow <= -0.1 {
                    if !tempGestures.isEmpty {
                        tempGestures.forEach {
                            scrollNode.view.removeGestureRecognizer($0.gesture)
                            $0.parent.addGestureRecognizer($0.gesture)
                        }
                        tempGestures = []
                    }
                }
                lastHit = Date()

                orig.gestureRecognizers?.forEach {
                    if gestureRecognizerShouldBegin($0) {
                        tempGestures.append((orig, $0))
                        orig.removeGestureRecognizer($0)
                        scrollNode.view.addGestureRecognizer($0)
                    }
                }
            } else if origType == "CGDrawingView" {
                allowNextTouchPassThrough = true
            } else if origType == "VKImageAnalysisButton" || origType == "VKCActionInfoButton" {
                return orig
            } else if origType == "VKCImageTextSelectionView_iOS" {
                // only allow text selection to avoid conflicting with zoom double tap gesture
                if let range = orig.value(forKey: "documentRange") as? UITextRange {
                    let selector = NSSelectorFromString("selectionRectsForRange:")
                    typealias Method = @convention(c) (AnyObject, Selector, UITextRange) -> [UITextSelectionRect]
                    guard let method = orig.method(for: selector) else { return orig }
                    let function = unsafeBitCast(method, to: Method.self)
                    let rects = function(orig, selector, range)

                    let point = view.convert(point, to: orig)
                    if rects.contains(where: { $0.rect.contains(point) }) {
                        return orig
                    }
                }
            }
        }
        return super.hitTest(point, with: event)
    }

//    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
//        let orig = collectionNode.hitTest(convert(point, to: collectionNode), with: event)
//        print(orig as Any)
//        return super.point(inside: point, with: event)
//    }
}

// MARK: - Scroll View Delegate
extension ZoomableCollectionView: UIScrollViewDelegate {

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        collectionNode.contentOffset = scrollView.contentOffset
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // cancel double tap zoom if user starts scrolling mid zoom
        stopZoomAnimation()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard
            let layout = layout as? ZoomableLayoutProtocol,
            layout.getScale() != scrollView.zoomScale
        else { return }
        layout.setScale(scrollView.zoomScale)
        self.layout.invalidateLayout()
        onZoomScaleChanged?(scrollView.zoomScale)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        dummyZoomView
    }
}

// MARK: - Double Tap Gesture
extension ZoomableCollectionView {
    private func stopZoomAnimation() {
        zoomDisplayLink?.invalidate()
        zoomDisplayLink = nil
        zoomAnimationState = nil
    }

    // simulates an animated zoom
    // necessary since zoom toRect doesn't call scrollViewDidZoom
    @MainActor
    @objc func handleDoubleTap(_ sender: UITapGestureRecognizer) {
        stopZoomAnimation()

        let location = sender.location(in: sender.view)
        let scrollView = scrollNode.view
        let boundsWidth = scrollView.bounds.width
        let boundsHeight = scrollView.bounds.height
        guard boundsWidth > 0, boundsHeight > 0 else { return }

        let xLoc = (location.x - scrollView.contentOffset.x) / boundsWidth
        let yLoc = (location.y - scrollView.contentOffset.y) / boundsHeight
        let startY = scrollView.contentOffset.y
        let startX = scrollView.contentOffset.x

        let out = scrollView.zoomScale > 1
        let from = scrollView.zoomScale
        let to: CGFloat = out ? scrollView.zoomScale : 2

        zoomAnimationState = ZoomAnimationState(
            startTime: CACurrentMediaTime(),
            duration: 0.3,
            fromScale: from,
            toScale: to,
            zoomOut: out,
            startX: startX,
            startY: startY,
            xLoc: xLoc,
            yLoc: yLoc,
            boundsWidth: boundsWidth,
            boundsHeight: boundsHeight
        )

        let displayLink = CADisplayLink(target: DisplayLinkProxy(target: self), selector: #selector(DisplayLinkProxy.tick(_:)))
        displayLink.add(to: .main, forMode: .common)
        zoomDisplayLink = displayLink
    }

    @MainActor
    private func handleZoomDisplayLink(_ displayLink: CADisplayLink) {
        guard let state = zoomAnimationState else {
            stopZoomAnimation()
            return
        }

        let elapsed = CACurrentMediaTime() - state.startTime
        let progress = min(max(elapsed / state.duration, 0), 1)
        let u = CGFloat(progress)
        let scaleRange = state.toScale - 1

        let scale: CGFloat
        if (state.zoomOut && u >= 0.5) || (!state.zoomOut && u < 0.5) {
            let t = state.zoomOut ? (1 - u) * 2 : u * 2
            scale = 1 + (t * t / 2) * scaleRange
        } else {
            let t = state.zoomOut ? u * 2 : (1 - u) * 2
            scale = state.toScale - (t * t / 2) * scaleRange
        }

        let scrollView = scrollNode.view
        scrollView.zoomScale = scale
        scrollViewDidZoom(scrollView)

        if state.zoomOut {
            let denom = state.fromScale - 1
            let newX = denom > 0 ? state.startX - (1 - (scale - 1) / denom) * state.startX : 0
            scrollView.setContentOffset(
                CGPoint(x: newX, y: scrollView.contentOffset.y),
                animated: false
            )
        } else {
            let xStep = (scale - 1) * state.boundsWidth
            let yStep = (scale - 1) * state.boundsHeight
            let newX = min(max(0, 2 * xStep * state.xLoc - xStep / 2), xStep)
            let newY = state.startY + min(max(0, 2 * yStep * state.yLoc - yStep / 2), yStep) + (scale - 1) * state.startY
            scrollView.setContentOffset(CGPoint(x: newX, y: newY), animated: false)
        }

        if progress >= 1 {
            stopZoomAnimation()
        }
    }
}
