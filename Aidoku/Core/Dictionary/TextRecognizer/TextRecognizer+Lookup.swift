//
//  TextRecognizer+Lookup.swift
//  Aidoku (iOS)
//
//  Created by GameFuzzy on 7/11/26.
//

import UIKit

@available(iOS 18.0, *)
extension TextRecognizer {
    private struct ImageViewTransform {
        let scaledWidth: CGFloat
        let scaledHeight: CGFloat
        let offsetX: CGFloat
        let offsetY: CGFloat
        let imageRect: CGRect

        init?(viewSize: CGSize, imageSize: CGSize) {
            guard viewSize.width > 0, viewSize.height > 0, imageSize.width > 0, imageSize.height > 0 else {
                return nil
            }
            let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
            self.scaledWidth = imageSize.width * scale
            self.scaledHeight = imageSize.height * scale
            self.offsetX = (viewSize.width - scaledWidth) / 2
            self.offsetY = (viewSize.height - scaledHeight) / 2
            self.imageRect = CGRect(x: offsetX, y: offsetY, width: scaledWidth, height: scaledHeight)
        }

        @inline(__always)
        func normalizedPoint(from viewPoint: CGPoint) -> CGPoint? {
            guard imageRect.contains(viewPoint) else { return nil }
            return CGPoint(
                x: (viewPoint.x - offsetX) / scaledWidth,
                y: 1 - (viewPoint.y - offsetY) / scaledHeight
            )
        }

        @inline(__always)
        func viewRect(from normalizedRect: CGRect) -> CGRect {
            CGRect(
                x: offsetX + normalizedRect.origin.x * scaledWidth,
                y: offsetY + (1 - normalizedRect.origin.y - normalizedRect.height) * scaledHeight,
                width: normalizedRect.width * scaledWidth,
                height: normalizedRect.height * scaledHeight
            )
        }
    }

    func findText(at viewPoint: CGPoint, in imageView: UIView, imageSize: CGSize) -> Result? {
        guard
            !observations.isEmpty,
            let transform = ImageViewTransform(viewSize: imageView.bounds.size, imageSize: imageSize),
            let normalizedPoint = transform.normalizedPoint(from: viewPoint)
        else {
            return nil
        }

        var bestIndex: Int?
        var bestArea = CGFloat.greatestFiniteMagnitude
        var bestConfidence: Float = -Float.greatestFiniteMagnitude

        for index in observations.indices {
            let obs = observations[index]
            let rect = obs.boundingRect
            guard rect.contains(normalizedPoint) else { continue }
            let area = rect.width * rect.height
            if area < bestArea || (area == bestArea && obs.confidence > bestConfidence) {
                bestIndex = index
                bestArea = area
                bestConfidence = obs.confidence
            }
        }

        guard let primaryIndex = bestIndex else { return nil }
        let primaryObservation = observations[primaryIndex]
        let primaryCharacters = primaryObservation.characters
        guard
            !primaryCharacters.isEmpty,
            let bestOffset = primaryCharacters.firstIndex(where: { $0.boundingRect.contains(normalizedPoint) })
        else {
            return nil
        }

        let anchorRect = transform.viewRect(from: primaryObservation.boundingRect)
        let orderedCluster = orderedClusterForObservation(primaryIndex) ?? [primaryIndex]

        var lookupSlice = ""
        var charRects: [CGRect] = []
        var contextText = ""
        var includeFromCurrent = false

        for clusterIndex in orderedCluster {
            let clusterObservation = observations[clusterIndex]
            let text = clusterObservation.text
            contextText.append(text)
            guard !text.isEmpty else { continue }

            let startOffset: Int
            if clusterIndex == primaryIndex {
                includeFromCurrent = true
                startOffset = bestOffset
            } else if includeFromCurrent {
                startOffset = 0
            } else {
                continue
            }

            guard startOffset < clusterObservation.characters.count else { continue }

            let startIndex = text.index(text.startIndex, offsetBy: startOffset)
            lookupSlice.append(contentsOf: text[startIndex...])

            charRects.reserveCapacity(charRects.count + (clusterObservation.characters.count - startOffset))
            for character in clusterObservation.characters[startOffset...] {
                charRects.append(transform.viewRect(from: character.boundingRect))
            }
        }

        let trimmedContext = contextText.trimmingCharacters(in: .whitespacesAndNewlines)

        return Result(
            text: lookupSlice,
            fullText: trimmedContext.isEmpty ? primaryObservation.text : trimmedContext,
            charRect: anchorRect,
            charRects: charRects
        )
    }

    func paragraphOverlays(in imageView: UIView, imageSize: CGSize) -> [ParagraphOverlay] {
        guard
            !cachedOrderedClusters.isEmpty,
            let transform = ImageViewTransform(viewSize: imageView.bounds.size, imageSize: imageSize)
        else {
            return []
        }

        struct SegmentBuild {
            let text: String
            let rect: CGRect
            let charRects: [CGRect]
        }

        return cachedOrderedClusters.compactMap { indices -> ParagraphOverlay? in
            var mergedRect: CGRect = .null
            for index in indices {
                mergedRect = mergedRect.union(observations[index].boundingRect)
            }

            guard !mergedRect.isNull, !mergedRect.isEmpty else { return nil }
            let overlayRect = transform.viewRect(from: mergedRect)
            guard overlayRect.width > 12, overlayRect.height > 8 else { return nil }

            var segmentBuilds: [SegmentBuild] = []
            segmentBuilds.reserveCapacity(indices.count)
            var rawMergedText = ""

            for index in indices {
                let observation = observations[index]
                let text = observation.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let rect = transform.viewRect(from: observation.boundingRect)
                guard !rect.isNull, !rect.isEmpty else { continue }
                let chars = observation.characters
                guard !chars.isEmpty else { continue }
                var charRects: [CGRect] = []
                charRects.reserveCapacity(chars.count)
                for char in chars {
                    charRects.append(transform.viewRect(from: char.boundingRect))
                }
                segmentBuilds.append(.init(text: text, rect: rect, charRects: charRects))
                rawMergedText.append(text)
            }

            let mergedText = rawMergedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !mergedText.isEmpty else { return nil }

            // Precompute character indices once per paragraph (O(L) instead of O(L^2))
            let textIndices = Array(mergedText.indices)
            let textCount = textIndices.count

            var currentOffset = 0
            var segments: [ParagraphOverlay.Segment] = []
            segments.reserveCapacity(segmentBuilds.count)

            for segment in segmentBuilds {
                let startOffset = currentOffset
                currentOffset += segment.text.count

                var charHits: [ParagraphOverlay.CharHit] = []
                charHits.reserveCapacity(segment.charRects.count)
                for (idx, rect) in segment.charRects.enumerated() {
                    let globalOffset = startOffset + idx
                    guard globalOffset < textCount else { break }
                    let slice = String(mergedText[textIndices[globalOffset]...])
                    guard !slice.isEmpty else { continue }
                    charHits.append(.init(text: slice, rect: rect))
                }

                segments.append(.init(text: segment.text, rect: segment.rect, charHits: charHits))
            }

            return ParagraphOverlay(
                text: mergedText,
                rect: overlayRect.insetBy(dx: -2, dy: -1),
                segments: segments
            )
        }
    }
}
