//
//  DownsampleProcessor.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/17/22.
//

import Nuke
import UIKit

struct DownsampleProcessor: ImageProcessing, Hashable {
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    /// Display scale cached once (initialized on launch from MainActor), avoiding MainActor hops from background queues.
    static let displayScale: CGFloat = {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { UIScreen.main.scale }
        }
        let traitScale = UITraitCollection.current.displayScale
        return traitScale > 0 ? traitScale : 2
    }()

    private let width: CGFloat
    private let height: CGFloat
    let scaleFactor: CGFloat

    init(size: CGSize, scaleFactor: CGFloat = DownsampleProcessor.displayScale) {
        self.width = size.width
        self.height = size.height
        self.scaleFactor = scaleFactor
    }

    init(width: CGFloat, scaleFactor: CGFloat = DownsampleProcessor.displayScale) {
        self.width = width
        self.height = .infinity
        self.scaleFactor = scaleFactor
    }

    var identifier: String {
        "com.github.Aidoku/Aidoku/downsample?s=(\(width),\(height))&f=\(scaleFactor)"
    }

    var hashableIdentifier: AnyHashable {
        AnyHashable(self)
    }

    func process(_ image: PlatformImage) -> PlatformImage? {
        guard width > 0, height > 0 else { return image }
        guard let cgImage = image.cgImage else { return image }

        let pixelWidth = CGFloat(cgImage.width)
        let pixelHeight = CGFloat(cgImage.height)
        guard pixelWidth > 0, pixelHeight > 0 else { return image }

        // Align target pixel axes with raw CGImage pixel axes when rotated 90 degrees.
        let isRotated90: Bool = switch image.imageOrientation {
            case .left, .right, .leftMirrored, .rightMirrored: true
            default: false
        }
        let targetPixelWidth = (isRotated90 ? height : width) * scaleFactor
        let targetPixelHeight = (isRotated90 ? width : height) * scaleFactor

        let scaleHor = targetPixelWidth / pixelWidth
        let scaleVert = targetPixelHeight / pixelHeight
        let scale = min(scaleHor, scaleVert)

        if !scale.isFinite || scale >= 1 {
            return image // already fits target pixel dimensions; no need to scale or upscale
        }

        let outWidth = max(1, Int(round(pixelWidth * scale)))
        let outHeight = max(1, Int(round(pixelHeight * scale)))

        let alphaInfo = cgImage.alphaInfo
        let hasAlpha = alphaInfo != .none && alphaInfo != .noneSkipFirst && alphaInfo != .noneSkipLast
        let bitmapInfo: UInt32 = (hasAlpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)
            | CGBitmapInfo.byteOrder32Big.rawValue

        let colorSpace = cgImage.colorSpace.flatMap { ($0.model == .rgb && $0.supportsOutput) ? $0 : nil } ?? Self.colorSpace
        guard let context = CGContext(
            data: nil,
            width: outWidth,
            height: outHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: outWidth, height: outHeight))

        guard let output = context.makeImage() else {
            return nil
        }

        return PlatformImage(cgImage: output, scale: scaleFactor, orientation: image.imageOrientation)
    }
}
