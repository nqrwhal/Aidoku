//
//  CropBordersProcessor.swift
//  Aidoku (iOS)
//
//  Created by Axel Lopez on 20/06/2023.
//

import Foundation
import Nuke
import UIKit

struct CropBordersProcessor: ImageProcessing, Hashable {
    var identifier: String {
        "com.github.Aidoku/Aidoku/cropBorders"
    }

    var hashableIdentifier: AnyHashable {
        AnyHashable(self)
    }

    private static let whiteThreshold: UInt8 = 0xAA
    private static let blackThreshold: UInt8 = 0x05
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private static let downscale: CGFloat = 0.4

    func process(_ image: PlatformImage) -> PlatformImage? {
        guard let cgImage = image.cgImage else { return image }

        return autoreleasepool {
            let newRect = createCropRect(cgImage, scale: Self.downscale)
            guard !newRect.isEmpty else { return image }

            if let croppedImage = cgImage.cropping(to: newRect) {
                return PlatformImage(cgImage: croppedImage, scale: image.scale, orientation: image.imageOrientation)
            } else {
                return image
            }
        }
    }

    func createCropRect(_ cgImage: CGImage, scale: CGFloat = 1) -> CGRect {
        let origWidth = cgImage.width
        let origHeight = cgImage.height
        guard origWidth > 1, origHeight > 1 else { return .zero }

        let width = scale < 1 ? max(1, Int(round(CGFloat(origWidth) * scale))) : origWidth
        let height = scale < 1 ? max(1, Int(round(CGFloat(origHeight) * scale))) : origHeight

        guard
            let context = createARGBBitmapContext(width: width, height: height),
            let data = context.data?.assumingMemoryBound(to: UInt8.self)
        else {
            return .zero
        }

        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let bytesPerRow = context.bytesPerRow

        @inline(__always)
        func isContentPixel(at offset: Int) -> Bool {
            if data[offset] == 0 { return false }
            let r = data[offset + 1]
            let g = data[offset + 2]
            let b = data[offset + 3]
            if r > Self.whiteThreshold && g > Self.whiteThreshold && b > Self.whiteThreshold {
                return false
            }
            if r < Self.blackThreshold && g < Self.blackThreshold && b < Self.blackThreshold {
                return false
            }
            return true
        }

        // 1. Scan top-down for first content row (lowY)
        var lowY = height
        topLoop: for y in 0..<height {
            let rowStart = y * bytesPerRow
            for x in 0..<width {
                if isContentPixel(at: rowStart + x * 4) {
                    lowY = y
                    break topLoop
                }
            }
        }
        guard lowY < height else { return .zero }

        // 2. Scan bottom-up for last content row (highY)
        var highY = lowY
        bottomLoop: for y in stride(from: height - 1, through: lowY, by: -1) {
            let rowStart = y * bytesPerRow
            for x in 0..<width {
                if isContentPixel(at: rowStart + x * 4) {
                    highY = y
                    break bottomLoop
                }
            }
        }
        guard highY > lowY else { return .zero }

        // 3. Scan left-to-right inward for leftmost content column (lowX)
        var lowX = width
        for y in lowY...highY {
            let rowStart = y * bytesPerRow
            for x in 0..<lowX {
                if isContentPixel(at: rowStart + x * 4) {
                    lowX = x
                    break
                }
            }
            if lowX == 0 { break }
        }

        // 4. Scan right-to-left inward for rightmost content column (highX)
        var highX = lowX
        for y in lowY...highY {
            let rowStart = y * bytesPerRow
            if width - 1 > highX {
                for x in stride(from: width - 1, through: highX + 1, by: -1) {
                    if isContentPixel(at: rowStart + x * 4) {
                        highX = x
                        break
                    }
                }
            }
            if highX == width - 1 { break }
        }
        guard highX > lowX else { return .zero }

        let scaleX = CGFloat(width) / CGFloat(origWidth)
        let scaleY = CGFloat(height) / CGFloat(origHeight)
        return CGRect(
            x: CGFloat(lowX) / scaleX,
            y: CGFloat(lowY) / scaleY,
            width: CGFloat(highX - lowX) / scaleX,
            height: CGFloat(highY - lowY) / scaleY
        )
    }

    func createARGBBitmapContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: Self.colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        )
    }
}
