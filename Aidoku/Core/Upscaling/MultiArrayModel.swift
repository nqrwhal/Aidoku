//
//  MultiArrayModel.swift
//  Aidoku
//
//  Created by Skitty on 6/25/25.
//

// wrapper for coreml multiarray (float buffer) models
// references:
// - https://github.com/nagadomi/nunif/tree/master/waifu2x
// - https://github.com/imxieyi/waifu2x-ios

import Accelerate
import CoreML
import MetalKit

class MultiArrayModel: ImageProcessingModel {
    private let mlmodel: MLModel
    private let inputName: String
    private let outputName: String
    private let shape: [NSNumber]
    private let blockSize: Int
    private let shrinkSize: Int
    private let scale: Int
    private let tileOverlap: Int
    private let preserveGrayscale: Bool

    private var configuredTileOverlap: Int {
        AppSettings.reader.upscaleQuality.get() == .best ? tileOverlap : 0
    }

    required init(model: MLModel, config: [String: Any]) {
        self.mlmodel = model
        self.inputName = (config["inputName"] as? String) ?? "input"
        self.outputName = (config["outputName"] as? String) ?? "output"
        self.blockSize = (config["blockSize"] as? Int) ?? 256
        self.shrinkSize = (config["shrinkSize"] as? Int) ?? 0
        self.scale = (config["scale"] as? Int) ?? 2
        self.preserveGrayscale = (config["preserveGrayscale"] as? Bool) ?? true
        let tileOverlap = (config["tileOverlap"] as? Int) ?? 0
        // prevent more than two tiles from overlapping at once
        self.tileOverlap = min(max(0, tileOverlap), max(0, self.blockSize / 2))
        if let customShape = config["shape"] as? [Int] {
            self.shape = customShape.map { NSNumber(value: $0) }
        } else {
            self.shape = [1, 3, NSNumber(value: blockSize), NSNumber(value: blockSize)]
        }
    }
}

extension MultiArrayModel {
    func process(_ image: CGImage) async -> CGImage? {
        let overlap = configuredTileOverlap
        if overlap > 0 && shrinkSize == 0 {
            return await processOverlapping(image, overlap: overlap)
        }

        let width = image.width
        let height = image.height
        let channels = 4
        let blockSize = self.blockSize - shrinkSize * 2
        let outScale = scale
        let outWidth = width * outScale
        let outHeight = height * outScale
        let outBlockSize = blockSize * outScale

        // set up pool of buffers
        let poolSize = ProcessInfo.processInfo.activeProcessorCount
        let blockAndShrink = blockSize + 2 * shrinkSize
        let channelStride = blockAndShrink * blockAndShrink
        var bufferPool: [MLMultiArray] = (0..<poolSize).compactMap { _ in
            try? MLMultiArray(shape: shape, dataType: .float32)
        }
        guard !bufferPool.isEmpty else { return nil }
        let bufferSemaphore = DispatchSemaphore(value: bufferPool.count)
        let bufferPoolLock = NSLock()

        func getBuffer() -> MLMultiArray {
            bufferSemaphore.wait()
            bufferPoolLock.lock()
            let buffer = bufferPool.removeLast()
            bufferPoolLock.unlock()
            return buffer
        }

        func returnBuffer(_ buffer: MLMultiArray) {
            bufferPoolLock.lock()
            bufferPool.append(buffer)
            bufferPoolLock.unlock()
            bufferSemaphore.signal()
        }

        // expand image by the shrink size
        let expwidth = Int(image.width) + 2 * shrinkSize
        let expheight = Int(image.height) + 2 * shrinkSize
        let expPlane = expwidth * expheight
        let expandedImage = image.expand(
            shrinkSize: shrinkSize,
            preserveGrayscale: preserveGrayscale
        )
        let expanded = expandedImage.pixels

        // calculate image block rects
        let rects = calculateRects(width: width, height: height, blockSize: blockSize)

        // feed expanded image data into blocks of MLMultiArrays
        let multiArrayStream = AsyncStream<(Int, MLMultiArray)> { continuation in
            Task.detached {
                expanded.withUnsafeBufferPointer { expBuf in
                    guard let expBase = expBuf.baseAddress else { return }
                    for (i, rect) in rects.enumerated() {
                        let x = Int(rect.origin.x)
                        let y = Int(rect.origin.y)
                        let multi = getBuffer()
                        let floatPtr = multi.dataPointer.assumingMemoryBound(to: Float32.self)
                        let yStart = max(0, y)
                        let yEnd = min(expheight, y + blockAndShrink)
                        let xStart = max(0, x)
                        let xEnd = min(expwidth, x + blockAndShrink)
                        let copyWidth = xEnd - xStart
                        if copyWidth > 0 && yStart < yEnd {
                            let dstXOffset = xStart - x
                            for channel in 0..<3 {
                                let srcChannelBase = expBase.advanced(by: channel * expPlane)
                                let dstChannelBase = floatPtr.advanced(by: channel * channelStride)
                                for yExp in yStart..<yEnd {
                                    let srcRow = srcChannelBase.advanced(by: yExp * expwidth + xStart)
                                    let dstRow = dstChannelBase.advanced(by: (yExp - y) * blockAndShrink + dstXOffset)
                                    dstRow.update(from: srcRow, count: copyWidth)
                                }
                            }
                        }
                        continuation.yield((i, multi))
                    }
                }
                continuation.finish()
            }
        }

        // feed image block arrays into the model
        let predictionStream = AsyncStream<(Int, MLMultiArray)> { [inputName, outputName] continuation in
            Task.detached {
                let inputProvider = MLInput(name: inputName)
                for await (i, multi) in multiArrayStream {
                    var buffer = multi
                    inputProvider.input = buffer
                    if let outFeatures = try? self.mlmodel.prediction(from: inputProvider),
                       let prediction = outFeatures.featureValue(for: outputName)?.multiArrayValue {
                        buffer = prediction
                    } else {
                        LogManager.logger.error("Failed to get output from multiarray model")
                    }
                    continuation.yield((i, buffer))
                    returnBuffer(multi)
                }
                continuation.finish()
            }
        }

        // allocate zero-copy output buffer directly in CFMutableData
        let byteCount = outWidth * outHeight * channels
        guard
            let cfbuffer = CFDataCreateMutable(nil, byteCount),
            let outBase = { () -> UnsafeMutablePointer<UInt8>? in
                CFDataSetLength(cfbuffer, byteCount)
                return CFDataGetMutableBytePtr(cfbuffer)
            }()
        else {
            return nil
        }
        outBase.initialize(repeating: 0, count: byteCount)

        // reuse single scratch buffers across all tiles and channels (saves ~400MB/page)
        let blockCount = outBlockSize * outBlockSize
        var tempFloat = [Float32](repeating: 0, count: blockCount)
        var tempBlock = [UInt8](repeating: 0, count: blockCount)

        for await (i, prediction) in predictionStream {
            let rect = rects[i]
            let originX = Int(rect.origin.x) * outScale
            let originY = Int(rect.origin.y) * outScale
            let dataPointer = prediction.dataPointer.assumingMemoryBound(to: Float32.self)
            let yStart = max(0, -originY)
            let yEnd = min(outBlockSize, outHeight - originY)
            let xStart = max(0, -originX)
            let xEnd = min(outBlockSize, outWidth - originX)
            guard yStart < yEnd, xStart < xEnd else { continue }

            for channel in 0..<3 {
                let src = dataPointer.advanced(by: blockCount * channel)
                normalizeAccelerate(src, &tempBlock, count: blockCount, scratch: &tempFloat)
                tempBlock.withUnsafeBufferPointer { blockBuf in
                    guard let blockPtr = blockBuf.baseAddress else { return }
                    for srcY in yStart..<yEnd {
                        let destRowBase = ((originY + srcY) * outWidth + originX) * channels + channel
                        let srcRowBase = srcY * outBlockSize
                        for srcX in xStart..<xEnd {
                            outBase[destRowBase + srcX * channels] = blockPtr[srcRowBase + srcX]
                        }
                    }
                }
            }
        }

        applyGrayscaleMask(
            expandedImage.grayscaleMask,
            to: outBase,
            width: outWidth,
            height: outHeight,
            sourceWidth: width,
            sourceHeight: height
        )

        guard let dataProvider = CGDataProvider(data: cfbuffer) else {
            return nil
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue // skip alpha
        return CGImage(
            width: outWidth,
            height: outHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 8 * channels,
            bytesPerRow: outWidth * channels,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: dataProvider,
            decode: nil,
            shouldInterpolate: true,
            intent: CGColorRenderingIntent.defaultIntent
        )
    }

    // calculate the rects for the image blocks
    private func calculateRects(width: Int, height: Int, blockSize: Int) -> [CGRect] {
        var rects: [CGRect] = []
        let numW = width / blockSize
        let numH = height / blockSize
        let remW = width % blockSize
        let remH = height % blockSize

        // regular tiles
        for i in 0..<numW {
            for j in 0..<numH {
                rects.append(CGRect(x: i * blockSize, y: j * blockSize, width: blockSize, height: blockSize))
            }
        }
        // right edge
        if remW > 0 {
            for j in 0..<numH {
                rects.append(CGRect(x: width - blockSize, y: j * blockSize, width: blockSize, height: blockSize))
            }
        }
        // bottom edge
        if remH > 0 {
            for i in 0..<numW {
                rects.append(CGRect(x: i * blockSize, y: height - blockSize, width: blockSize, height: blockSize))
            }
        }
        // bottom right corner
        if remW > 0 && remH > 0 {
            rects.append(CGRect(x: width - blockSize, y: height - blockSize, width: blockSize, height: blockSize))
        }
        return rects
    }
}

extension MultiArrayModel {
    // process overlapping tiles one row at a time to bound intermediate memory
    private func processOverlapping(_ image: CGImage, overlap: Int) async -> CGImage? {
        let width = image.width
        let height = image.height
        let channels = 4
        let outWidth = width * scale
        let outHeight = height * scale
        let outTileSize = blockSize * scale
        let outOverlap = overlap * scale
        let xStarts = tileStarts(for: width, overlap: overlap)
        let yStarts = tileStarts(for: height, overlap: overlap)

        let expandedImage = image.expand(
            shrinkSize: 0,
            preserveGrayscale: preserveGrayscale
        )
        let source = expandedImage.pixels
        let sourceChannelStride = width * height
        let inputChannelStride = blockSize * blockSize
        guard let input = try? MLMultiArray(shape: shape, dataType: .float32) else {
            LogManager.logger.error("Failed to allocate input for multiarray model")
            return nil
        }

        let inputProvider = MLInput(name: inputName, input: input)
        let inputPointer = input.dataPointer.assumingMemoryBound(to: Float32.self)
        let ramp = cosineRamp(length: outOverlap)

        // allocate zero-copy output buffer directly in CFMutableData
        let byteCount = outWidth * outHeight * channels
        guard
            let cfbuffer = CFDataCreateMutable(nil, byteCount),
            let outBase = { () -> UnsafeMutablePointer<UInt8>? in
                CFDataSetLength(cfbuffer, byteCount)
                return CFDataGetMutableBytePtr(cfbuffer)
            }()
        else {
            return nil
        }
        outBase.initialize(repeating: 0, count: byteCount)

        let predictionChannelStride = outTileSize * outTileSize
        var channelData = [UInt8](repeating: 0, count: predictionChannelStride)
        var scratchFloat = [Float32](repeating: 0, count: predictionChannelStride)
        let rowBytes = outWidth * channels
        var rowData = [UInt8](repeating: 0, count: rowBytes * outTileSize)

        for (rowIndex, originY) in yStarts.enumerated() {
            if Task.isCancelled { return nil }

            let inputHeight = min(blockSize, height - originY)
            let outputHeight = inputHeight * scale

            for (columnIndex, originX) in xStarts.enumerated() {
                if Task.isCancelled { return nil }

                let copyWidth = min(blockSize, width - originX)
                source.withUnsafeBufferPointer { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else { return }
                    for channel in 0..<3 {
                        let srcChannel = srcBase.advanced(by: channel * sourceChannelStride)
                        let dstChannel = inputPointer.advanced(by: channel * inputChannelStride)
                        for inputY in 0..<blockSize {
                            let sourceY = min(originY + inputY, height - 1)
                            let srcRow = srcChannel.advanced(by: sourceY * width + originX)
                            let dstRow = dstChannel.advanced(by: inputY * blockSize)
                            dstRow.update(from: srcRow, count: copyWidth)
                            if copyWidth < blockSize {
                                let padValue = srcRow[copyWidth - 1]
                                for inputX in copyWidth..<blockSize {
                                    dstRow[inputX] = padValue
                                }
                            }
                        }
                    }
                }

                let prediction: MLMultiArray
                do {
                    let outFeatures = try mlmodel.prediction(from: inputProvider)
                    guard let output = outFeatures.featureValue(for: outputName)?.multiArrayValue else {
                        LogManager.logger.error("Multiarray model returned no output")
                        return nil
                    }
                    prediction = output
                } catch {
                    LogManager.logger.error("Failed to get output from multiarray model: \(error)")
                    return nil
                }

                let outputWidth = copyWidth * scale
                guard prediction.count >= predictionChannelStride * 3 else {
                    LogManager.logger.error("Multiarray model returned an unexpected output shape")
                    return nil
                }
                let predictionPointer = prediction.dataPointer.assumingMemoryBound(to: Float32.self)
                let blendWidth = columnIndex > 0 ? min(outOverlap, outputWidth) : 0
                let destOriginX = originX * scale

                for channel in 0..<3 {
                    normalizeAccelerate(
                        predictionPointer.advanced(by: channel * predictionChannelStride),
                        &channelData,
                        count: predictionChannelStride,
                        scratch: &scratchFloat
                    )

                    rowData.withUnsafeMutableBufferPointer { rowBuf in
                        channelData.withUnsafeBufferPointer { chanBuf in
                            guard let rowPtr = rowBuf.baseAddress, let chanPtr = chanBuf.baseAddress else { return }
                            for outputY in 0..<outputHeight {
                                let sourceRow = outputY * outTileSize
                                let destRowBase = (outputY * outWidth + destOriginX) * channels + channel
                                for outputX in 0..<blendWidth {
                                    let destinationIndex = destRowBase + outputX * channels
                                    let weight = ramp[outputX]
                                    let previous = Float(rowPtr[destinationIndex])
                                    let value = Float(chanPtr[sourceRow + outputX])
                                    rowPtr[destinationIndex] = UInt8((previous * (1 - weight) + value * weight).rounded())
                                }
                                for outputX in blendWidth..<outputWidth {
                                    rowPtr[destRowBase + outputX * channels] = chanPtr[sourceRow + outputX]
                                }
                            }
                        }
                    }
                }
            }

            let destinationOriginY = originY * scale
            rowData.withUnsafeBufferPointer { rowBuf in
                guard let rowPtr = rowBuf.baseAddress else { return }
                for outputY in 0..<outputHeight {
                    let destinationY = destinationOriginY + outputY
                    let rowSourceOffset = outputY * rowBytes
                    let imageDestinationOffset = destinationY * rowBytes
                    if rowIndex > 0 && outputY < outOverlap {
                        let weight = ramp[outputY]
                        let invWeight = 1 - weight
                        let dstRow = outBase.advanced(by: imageDestinationOffset)
                        let srcRow = rowPtr.advanced(by: rowSourceOffset)
                        var offset = 0
                        while offset < rowBytes {
                            dstRow[offset] = UInt8((Float(dstRow[offset]) * invWeight + Float(srcRow[offset]) * weight).rounded())
                            dstRow[offset + 1] = UInt8((Float(dstRow[offset + 1]) * invWeight + Float(srcRow[offset + 1]) * weight).rounded())
                            dstRow[offset + 2] = UInt8((Float(dstRow[offset + 2]) * invWeight + Float(srcRow[offset + 2]) * weight).rounded())
                            offset += 4
                        }
                    } else {
                        outBase.advanced(by: imageDestinationOffset)
                            .update(from: rowPtr.advanced(by: rowSourceOffset), count: rowBytes)
                    }
                }
            }
        }

        applyGrayscaleMask(
            expandedImage.grayscaleMask,
            to: outBase,
            width: outWidth,
            height: outHeight,
            sourceWidth: width,
            sourceHeight: height
        )

        guard let dataProvider = CGDataProvider(data: cfbuffer) else {
            return nil
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        return CGImage(
            width: outWidth,
            height: outHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 8 * channels,
            bytesPerRow: outWidth * channels,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: dataProvider,
            decode: nil,
            shouldInterpolate: true,
            intent: CGColorRenderingIntent.defaultIntent
        )
    }

    private func normalizeAccelerate(
        _ source: UnsafePointer<Float32>,
        _ destination: UnsafeMutablePointer<UInt8>,
        count: Int,
        scratch: inout [Float32]
    ) {
        var scale: Float32 = 255
        var minimum: Float32 = 0
        var maximum: Float32 = 255
        let length = vDSP_Length(count)
        scratch.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_vsmul(source, 1, &scale, ptr, 1, length)
            vDSP_vclip(ptr, 1, &minimum, &maximum, ptr, 1, length)
            vDSP_vfixu8(ptr, 1, destination, 1, length)
        }
    }

    private func tileStarts(for length: Int, overlap: Int) -> [Int] {
        let stride = blockSize - overlap
        var result = [0]
        while let last = result.last, last + blockSize < length {
            result.append(last + stride)
        }
        return result
    }

    private func cosineRamp(length: Int) -> [Float] {
        guard length > 0 else { return [] }

        return (0..<length).map { index in
            let position = Double(index * 2 + 1) / Double(length * 2)
            return Float(0.5 - 0.5 * cos(.pi * position))
        }
    }

    private func applyGrayscaleMask(
        _ mask: [UInt8]?,
        to outBase: UnsafeMutablePointer<UInt8>,
        width: Int,
        height: Int,
        sourceWidth: Int,
        sourceHeight: Int
    ) {
        guard let mask, scale > 0 else { return }

        let channels = 4
        let blockScale = scale
        mask.withUnsafeBufferPointer { maskBuf in
            guard let maskPtr = maskBuf.baseAddress else { return }
            for sourceY in 0..<sourceHeight {
                let maskRow = sourceY * sourceWidth
                let outYStart = sourceY * blockScale
                let outYEnd = min(outYStart + blockScale, height)
                for sourceX in 0..<sourceWidth {
                    guard maskPtr[maskRow + sourceX] != 0 else { continue }
                    let outXStart = sourceX * blockScale
                    let outXEnd = min(outXStart + blockScale, width)
                    for y in outYStart..<outYEnd {
                        let rowBase = y * width * channels
                        for x in outXStart..<outXEnd {
                            let index = rowBase + x * channels
                            let red = Int(outBase[index])
                            let green = Int(outBase[index + 1])
                            let blue = Int(outBase[index + 2])
                            let luminance = UInt8((54 * red + 183 * green + 19 * blue + 128) >> 8)
                            outBase[index] = luminance
                            outBase[index + 1] = luminance
                            outBase[index + 2] = luminance
                        }
                    }
                }
            }
        }
    }
}

private class MLInput: MLFeatureProvider {
    var input: MLMultiArray?
    var featureNames: Set<String>

    func featureValue(for featureName: String) -> MLFeatureValue? {
        input.map { MLFeatureValue(multiArray: $0) }
    }

    init(name: String, input: MLMultiArray? = nil) {
        self.input = input
        self.featureNames = [name]
    }
}

private extension CGImage {
    // expands image by shrinkSize and optionally returns a grayscale mask
    func expand(shrinkSize: Int, preserveGrayscale: Bool) -> (pixels: [Float], grayscaleMask: [UInt8]?) {
        let clipEta8: Float = 0.00196078411

        let mainW = width
        let mainH = height
        let pixelCount = mainW * mainH
        let exwidth = mainW + 2 * shrinkSize
        let exheight = mainH + 2 * shrinkSize
        let exPlane = exwidth * exheight

        // extract rgba pixel data
        var u8Array = [UInt8](repeating: 0, count: pixelCount * 4)
        u8Array.withUnsafeMutableBytes { u8Pointer in
            let context = CGContext(
                data: u8Pointer.baseAddress,
                width: mainW,
                height: mainH,
                bitsPerComponent: 8,
                bytesPerRow: 4 * mainW,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            context?.draw(
                self,
                in: CGRect(
                    x: 0,
                    y: 0,
                    width: mainW,
                    height: mainH
                )
            )
        }

        let grayscaleMask: [UInt8]? = preserveGrayscale ? createGrayscaleMask(pixelData: u8Array) : nil
        var arr = [Float](repeating: 0, count: 3 * exPlane)
        guard pixelCount > 0 else {
            return (pixels: arr, grayscaleMask: grayscaleMask)
        }

        var scaleFactor: Float = 1 / 255
        var eta = clipEta8
        let vLen = vDSP_Length(pixelCount)

        if shrinkSize == 0 {
            // Fast path: convert RGBA directly into planar `arr` in-place (zero intermediate float buffers)
            u8Array.withUnsafeBufferPointer { u8Buf in
                arr.withUnsafeMutableBufferPointer { arrBuf in
                    guard let src = u8Buf.baseAddress, let dst = arrBuf.baseAddress else { return }
                    for channel in 0..<3 {
                        let planeDst = dst.advanced(by: channel * exPlane)
                        vDSP_vfltu8(src.advanced(by: channel), 4, planeDst, 1, vLen)
                        vDSP_vsmsa(planeDst, 1, &scaleFactor, &eta, planeDst, 1, vLen)
                    }
                }
            }
            return (pixels: arr, grayscaleMask: grayscaleMask)
        }

        // With shrinkSize > 0, reuse a single channel scratch buffer and fill borders via direct pointer writes
        var channelScratch = [Float](repeating: 0, count: pixelCount)
        u8Array.withUnsafeBufferPointer { u8Buf in
            channelScratch.withUnsafeMutableBufferPointer { scratchBuf in
                arr.withUnsafeMutableBufferPointer { arrBuf in
                    guard
                        let src = u8Buf.baseAddress,
                        let scratch = scratchBuf.baseAddress,
                        let dst = arrBuf.baseAddress
                    else { return }

                    let rightStart = mainW + shrinkSize
                    let bottomStart = mainH + shrinkSize

                    for channel in 0..<3 {
                        vDSP_vfltu8(src.advanced(by: channel), 4, scratch, 1, vLen)
                        vDSP_vsmsa(scratch, 1, &scaleFactor, &eta, scratch, 1, vLen)

                        let plane = dst.advanced(by: channel * exPlane)

                        // Copy main interior rows and fill left/right borders per row
                        for y in 0..<mainH {
                            let srcRow = scratch.advanced(by: y * mainW)
                            let dstRow = plane.advanced(by: (shrinkSize + y) * exwidth)
                            dstRow.advanced(by: shrinkSize).update(from: srcRow, count: mainW)

                            let leftVal = srcRow[0] - clipEta8
                            for x in 0..<shrinkSize {
                                dstRow[x] = leftVal
                            }
                            let rightVal = srcRow[mainW - 1] - clipEta8
                            for x in rightStart..<exwidth {
                                dstRow[x] = rightVal
                            }
                        }

                        // Build first top border row (including TL and TR corners) and memcpy to remaining top rows
                        let topRow0 = plane
                        let tlVal = scratch[0] - clipEta8
                        let trVal = scratch[mainW - 1] - clipEta8
                        for x in 0..<shrinkSize {
                            topRow0[x] = tlVal
                        }
                        for x in 0..<mainW {
                            topRow0[shrinkSize + x] = scratch[x] - clipEta8
                        }
                        for x in rightStart..<exwidth {
                            topRow0[x] = trVal
                        }
                        for y in 1..<shrinkSize {
                            plane.advanced(by: y * exwidth).update(from: topRow0, count: exwidth)
                        }

                        // Build first bottom border row (including BL and BR corners) and memcpy to remaining bottom rows
                        let bottomSrcRow = scratch.advanced(by: (mainH - 1) * mainW)
                        let botRow0 = plane.advanced(by: bottomStart * exwidth)
                        let blVal = bottomSrcRow[0] - clipEta8
                        let brVal = bottomSrcRow[mainW - 1] - clipEta8
                        for x in 0..<shrinkSize {
                            botRow0[x] = blVal
                        }
                        for x in 0..<mainW {
                            botRow0[shrinkSize + x] = bottomSrcRow[x] - clipEta8
                        }
                        for x in rightStart..<exwidth {
                            botRow0[x] = brVal
                        }
                        for y in (bottomStart + 1)..<exheight {
                            plane.advanced(by: y * exwidth).update(from: botRow0, count: exwidth)
                        }
                    }
                }
            }
        }

        return (pixels: arr, grayscaleMask: grayscaleMask)
    }

    private func createGrayscaleMask(pixelData: [UInt8]) -> [UInt8] {
        let count = width * height
        var mask = [UInt8](repeating: 0, count: count)
        pixelData.withUnsafeBufferPointer { srcBuf in
            mask.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                for index in 0..<count {
                    let offset = index * 4
                    let red = Int(src[offset])
                    let green = Int(src[offset + 1])
                    let blue = Int(src[offset + 2])
                    let maximum = max(red, max(green, blue))
                    let minimum = min(red, min(green, blue))
                    dst[index] = maximum - minimum <= 2 ? 1 : 0
                }
            }
        }
        return mask
    }
}
