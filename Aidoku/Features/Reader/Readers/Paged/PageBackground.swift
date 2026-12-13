//
//  PageBackground.swift
//  Aidoku
//
//  Created by Skitty on 11/22/25.
//

import UIKit

enum PageBackground {
    case color(UIColor)
    case gradient(CAGradientLayer)

    enum Spec: Sendable {
        case color(UIColor)
        case verticalGradient(top: UIColor, bottom: UIColor)

        @MainActor
        func makeBackground() -> PageBackground {
            switch self {
                case .color(let color):
                    return .color(color)
                case .verticalGradient(let top, let bottom):
                    let gradient = CAGradientLayer()
                    gradient.colors = [top.cgColor, top.cgColor, bottom.cgColor, bottom.cgColor]
                    gradient.startPoint = CGPoint(x: 0.5, y: 0)
                    gradient.endPoint = CGPoint(x: 0.5, y: 1)
                    return .gradient(gradient)
            }
        }
    }

    private struct RGBAPixel {
        let r: Int
        let g: Int
        let b: Int
        let a: Int

        static let white = RGBAPixel(r: 255, g: 255, b: 255, a: 255)

        @inline(__always)
        var isDark: Bool {
            r < 40 && g < 40 && b < 40 && a > 200
        }

        @inline(__always)
        var isWhite: Bool {
            r + g + b > 740
        }

        @inline(__always)
        func isCloseTo(_ other: RGBAPixel) -> Bool {
            abs(r - other.r) < 30 && abs(g - other.g) < 30 && abs(b - other.b) < 30
        }

        var uiColor: UIColor {
            UIColor(
                red: CGFloat(r) / 255,
                green: CGFloat(g) / 255,
                blue: CGFloat(b) / 255,
                alpha: CGFloat(a) / 255
            )
        }
    }

    @MainActor
    static func choose(for image: UIImage, isLandscape: Bool) -> PageBackground {
        chooseSpec(for: image, isLandscape: isLandscape).makeBackground()
    }

    // https://github.com/mihonapp/mihon/blob/fc2c8c06a940392161cf5110e222edbedf9b7e47/core/common/src/main/kotlin/tachiyomi/core/common/util/system/ImageUtil.kt#L333
    // swiftlint:disable:next cyclomatic_complexity
    static func chooseSpec(for image: UIImage, isLandscape: Bool) -> Spec {
        guard
            let cgImage = image.cgImage,
            let data = cgImage.dataProvider?.data,
            let ptr = CFDataGetBytePtr(data)
        else {
            return .color(.white)
        }

        let bytesPerPixel = cgImage.bitsPerPixel / 8
        guard bytesPerPixel >= 4 else {
            return .color(.white)
        }
        let bytesPerRow = cgImage.bytesPerRow
        let dataLength = CFDataGetLength(data)

        @inline(__always)
        func pixelAt(x: Int, y: Int) -> RGBAPixel {
            let offset = y * bytesPerRow + x * bytesPerPixel
            guard offset >= 0, offset + 3 < dataLength else { return .white }
            return RGBAPixel(
                r: Int(ptr[offset]),
                g: Int(ptr[offset + 1]),
                b: Int(ptr[offset + 2]),
                a: Int(ptr[offset + 3])
            )
        }

        let width = min(Int(image.size.width), cgImage.width)
        let height = min(Int(image.size.height), cgImage.height)
        guard width >= 50, height >= 50 else {
            return .color(.white)
        }

        let top = 5
        let bot = height - 5
        let left = Int(Double(width) * 0.0275)
        let right = width - left
        let midX = width / 2
        let midY = height / 2
        let offsetX = Int(Double(width) * 0.01)
        let leftOffsetX = left - offsetX
        let rightOffsetX = right + offsetX

        let topLeftPixel = pixelAt(x: left, y: top)
        let topRightPixel = pixelAt(x: right, y: top)
        let midLeftPixel = pixelAt(x: left, y: midY)
        let midRightPixel = pixelAt(x: right, y: midY)
        let topCenterPixel = pixelAt(x: midX, y: top)
        let botLeftPixel = pixelAt(x: left, y: bot)
        let bottomCenterPixel = pixelAt(x: midX, y: bot)
        let botRightPixel = pixelAt(x: right, y: bot)

        let topLeftIsDark = topLeftPixel.isDark
        let topRightIsDark = topRightPixel.isDark
        let midLeftIsDark = midLeftPixel.isDark
        let midRightIsDark = midRightPixel.isDark
        let topMidIsDark = topCenterPixel.isDark
        let botLeftIsDark = botLeftPixel.isDark
        let botRightIsDark = botRightPixel.isDark

        var darkBG =
            (topLeftIsDark && (botLeftIsDark || botRightIsDark || topRightIsDark || midLeftIsDark || topMidIsDark)) ||
            (topRightIsDark && (botRightIsDark || botLeftIsDark || midRightIsDark || topMidIsDark))

        if
            !topLeftPixel.isWhite && topLeftPixel.isCloseTo(topCenterPixel)
            && !topCenterPixel.isWhite && topCenterPixel.isCloseTo(topRightPixel)
            && !topRightPixel.isWhite && topRightPixel.isCloseTo(botRightPixel)
            && !botRightPixel.isWhite && botRightPixel.isCloseTo(bottomCenterPixel)
            && !bottomCenterPixel.isWhite && bottomCenterPixel.isCloseTo(botLeftPixel)
            && !botLeftPixel.isWhite && botLeftPixel.isCloseTo(topLeftPixel)
        {
            return .color(topLeftPixel.uiColor)
        }

        let numberOfWhiteCorners =
            (topLeftPixel.isWhite ? 1 : 0) +
            (topRightPixel.isWhite ? 1 : 0) +
            (botLeftPixel.isWhite ? 1 : 0) +
            (botRightPixel.isWhite ? 1 : 0)
        if numberOfWhiteCorners > 2 { darkBG = false }

        var blackPixel: RGBAPixel = if topLeftIsDark {
            topLeftPixel
        } else if topRightIsDark {
            topRightPixel
        } else if botLeftIsDark {
            botLeftPixel
        } else if botRightIsDark {
            botRightPixel
        } else {
            .white
        }

        var overallWhitePixels = 0
        var overallBlackPixels = 0
        var topBlackStreak = 0
        var topWhiteStreak = 0
        var botBlackStreak = 0
        var botWhiteStreak = 0

        let scanXs = [left, right, leftOffsetX, rightOffsetX]
        let step = max(1, height / 25)
        for x in scanXs {
            var whitePixelsStreak = 0
            var whitePixels = 0
            var blackPixelsStreak = 0
            var blackPixels = 0
            var blackStreak = false
            var whiteStreak = false
            let notOffset = x == left || x == right
            let xOff = x + (x < width / 2 ? -offsetX : offsetX)
            var index = 0
            var y = 0
            while y < height {
                let pixel = pixelAt(x: x, y: y)
                let pixelOff = pixelAt(x: xOff, y: y)
                if pixel.isWhite {
                    whitePixelsStreak += 1
                    whitePixels += 1
                    if notOffset { overallWhitePixels += 1 }
                    if whitePixelsStreak > 14 { whiteStreak = true }
                    if whitePixelsStreak > 6 && whitePixelsStreak >= index - 1 {
                        topWhiteStreak = whitePixelsStreak
                    }
                } else {
                    whitePixelsStreak = 0
                    if pixel.isDark && pixelOff.isDark {
                        blackPixels += 1
                        if notOffset { overallBlackPixels += 1 }
                        blackPixelsStreak += 1
                        if blackPixelsStreak >= 14 { blackStreak = true }
                        index += 1
                        y += step
                        continue
                    }
                }
                if blackPixelsStreak > 6 && blackPixelsStreak >= index - 1 {
                    topBlackStreak = blackPixelsStreak
                }
                blackPixelsStreak = 0
                index += 1
                y += step
            }
            if blackPixelsStreak > 6 {
                botBlackStreak = blackPixelsStreak
            } else if whitePixelsStreak > 6 {
                botWhiteStreak = whitePixelsStreak
            }
            if blackPixels > 22 {
                if x == right || x == rightOffsetX {
                    blackPixel = if topRightIsDark {
                        topRightPixel
                    } else if botRightIsDark {
                        botRightPixel
                    } else {
                        blackPixel
                    }
                }
                darkBG = true
                overallWhitePixels = 0
                break
            } else if blackStreak {
                darkBG = true
                if x == right || x == rightOffsetX {
                    blackPixel = if topRightIsDark {
                        topRightPixel
                    } else if botRightIsDark {
                        botRightPixel
                    } else {
                        blackPixel
                    }
                }
                if blackPixels > 18 {
                    overallWhitePixels = 0
                    break
                }
            } else if whiteStreak || whitePixels > 22 {
                darkBG = false
            }
        }

        let topIsBlackStreak = topBlackStreak > topWhiteStreak
        let bottomIsBlackStreak = botBlackStreak > botWhiteStreak
        if overallWhitePixels > 9 && overallWhitePixels > overallBlackPixels {
            darkBG = false
        }
        if topIsBlackStreak && bottomIsBlackStreak {
            darkBG = true
        }

        let blackColor = blackPixel.uiColor

        // if the device is in landscape then we can't use gradients
        if isLandscape {
            return .color(darkBG ? blackColor : .white)
        }

        let botCornersIsWhite = botLeftPixel.isWhite && botRightPixel.isWhite
        let topCornersIsWhite = topLeftPixel.isWhite && topRightPixel.isWhite
        let topCornersIsDark = topLeftIsDark && topRightIsDark
        let botCornersIsDark = botLeftIsDark && botRightIsDark
        let topOffsetCornersIsDark = pixelAt(x: leftOffsetX, y: top).isDark && pixelAt(x: rightOffsetX, y: top).isDark
        let botOffsetCornersIsDark = pixelAt(x: leftOffsetX, y: bot).isDark && pixelAt(x: rightOffsetX, y: bot).isDark

        if darkBG && botCornersIsWhite {
            return .verticalGradient(top: blackColor, bottom: .white)
        } else if darkBG && topCornersIsWhite {
            return .verticalGradient(top: .white, bottom: blackColor)
        } else if darkBG {
            return .color(blackColor)
        } else if topIsBlackStreak || (topCornersIsDark && topOffsetCornersIsDark && (topMidIsDark || overallBlackPixels > 9)) {
            return .verticalGradient(top: blackColor, bottom: .white)
        } else if bottomIsBlackStreak || (botCornersIsDark && botOffsetCornersIsDark && (bottomCenterPixel.isDark || overallBlackPixels > 9)) {
            return .verticalGradient(top: .white, bottom: blackColor)
        } else {
            return .color(.white)
        }
    }
}
