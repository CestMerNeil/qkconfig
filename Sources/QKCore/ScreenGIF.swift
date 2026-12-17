import CoreGraphics
import Foundation
import ImageIO

final class ScreenGIF {
    let frameCount: Int
    private let source: CGImageSource
    private let compositor: GIFCompositor?

    init(_ data: Data) throws {
        let source = try ScreenAsset.gifSource(CGImageSourceCreateWithData(data as CFData, ScreenAsset.imageOptions))
        let count = CGImageSourceGetCount(source)
        guard count > 0, CGImageSourceGetStatus(source) == .statusComplete else {
            throw QKError("需要完整的源 GIF")
        }
        self.source = source
        frameCount = count
        let bytes = Data(data)
        if let layout = GIFLayout(bytes), layout.frames.count == count, layout.requiresComposition {
            compositor = GIFCompositor(bytes: bytes, layout: layout)
        } else {
            compositor = nil
        }
    }

    func delayMilliseconds(at index: Int) throws -> Int { try ScreenAsset.delayMilliseconds(source, at: index) }

    func pixels(at index: Int) throws -> Data {
        guard (0..<frameCount).contains(index) else { throw QKError("GIF 帧编号超出范围") }
        if let compositor { return try compositor.pixels(at: index) }
        guard let image = CGImageSourceCreateImageAtIndex(source, index, ScreenAsset.imageOptions) else {
            throw QKError("无法解码 GIF 第 \(index + 1) 帧")
        }
        return try ScreenRaster.rgb565(image, side: ScreenAsset.side)
    }
}

private struct GIFLayout {
    struct Frame {
        let left: Int
        let top: Int
        let width: Int
        let height: Int
        let localPalette: Range<Int>?
        let imageBlock: Range<Int>
        let disposal: UInt8
        let transparency: UInt8?

        func rectangle(canvasHeight: Int) -> CGRect {
            CGRect(x: left, y: canvasHeight - top - height, width: width, height: height)
        }
    }

    let width: Int
    let height: Int
    let globalPalette: Range<Int>?
    let backgroundIndex: Int
    let frames: [Frame]

    var rectangle: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }

    var startsWithGlobalBackground: Bool {
        guard let first = frames.first else { return false }
        return globalPalette != nil && first.localPalette == nil && first.transparency == nil &&
            first.rectangle(canvasHeight: height) != rectangle
    }

    var requiresComposition: Bool { startsWithGlobalBackground || frames.dropLast().contains { $0.disposal == 2 } }

    init?(_ bytes: Data) {
        guard bytes.count >= 13 else { return nil }
        func word(_ offset: Int) -> Int { Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 }
        let width = word(6), height = word(8)
        guard width > 0, height > 0 else { return nil }
        self.width = width
        self.height = height
        backgroundIndex = Int(bytes[11])

        var reader = GIFBlocks(bytes: bytes, offset: 13)
        if bytes[10] & 0x80 != 0 {
            guard let palette = reader.palette(flags: bytes[10]) else { return nil }
            globalPalette = palette
        } else {
            globalPalette = nil
        }
        var frames: [Frame] = []
        var disposal: UInt8 = 0
        var transparency: UInt8?
        while let tag = reader.byte() {
            switch tag {
            case 0x3b:
                self.frames = frames
                return
            case 0x21:
                guard let label = reader.byte() else { return nil }
                if label == 0xf9 {
                    guard reader.byte() == 4, let control = reader.take(4), reader.byte() == 0 else { return nil }
                    let flags = bytes[control.lowerBound]
                    disposal = (flags >> 2) & 7
                    transparency = flags & 1 != 0 ? bytes[control.lowerBound + 3] : nil
                } else {
                    guard reader.skipSubBlocks() else { return nil }
                    if label == 0x01 {
                        disposal = 0
                        transparency = nil
                    }
                }
            case 0x2c:
                let start = reader.offset - 1
                guard let descriptor = reader.take(9) else { return nil }
                let offset = descriptor.lowerBound
                let left = word(offset), top = word(offset + 2)
                let frameWidth = word(offset + 4), frameHeight = word(offset + 6)
                guard frameWidth > 0, frameHeight > 0, left + frameWidth <= width, top + frameHeight <= height else { return nil }
                let flags = bytes[offset + 8]
                var localPalette: Range<Int>?
                if flags & 0x80 != 0 {
                    guard let palette = reader.palette(flags: flags) else { return nil }
                    localPalette = palette
                }
                guard localPalette != nil || globalPalette != nil, reader.byte() != nil, reader.skipSubBlocks() else { return nil }
                frames.append(.init(left: left, top: top, width: frameWidth, height: frameHeight, localPalette: localPalette,
                    imageBlock: start..<reader.offset, disposal: disposal, transparency: transparency))
                disposal = 0
                transparency = nil
            default:
                return nil
            }
        }
        return nil
    }
}

private struct GIFBlocks {
    let bytes: Data
    var offset: Int

    mutating func take(_ count: Int) -> Range<Int>? {
        guard count <= bytes.count - offset else { return nil }
        let start = offset
        offset += count
        return start..<offset
    }

    mutating func byte() -> UInt8? { take(1).map { bytes[$0.lowerBound] } }
    mutating func palette(flags: UInt8) -> Range<Int>? { take(3 * (2 << Int(flags & 7))) }

    mutating func skipSubBlocks() -> Bool {
        while let count = byte() {
            if count == 0 { return true }
            guard take(Int(count)) != nil else { return false }
        }
        return false
    }
}

private final class GIFCompositor {
    private let bytes: Data
    private let layout: GIFLayout
    private let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private var context: CGContext?
    private var next = 0
    private var cachedPixels: [Int: Data] = [:]

    init(bytes: Data, layout: GIFLayout) {
        self.bytes = bytes
        self.layout = layout
    }

    func pixels(at index: Int) throws -> Data {
        if let cached = cachedPixels[index] { return cached }
        if context == nil || index < next {
            context = try makeCanvas()
            next = 0
        }
        guard let context else { throw QKError("无法创建 GIF 合成画布") }
        while next <= index {
            let frame = layout.frames[next]
            let patch = try decodePatch(frame, index: next)
            let rectangle = frame.rectangle(canvasHeight: layout.height)
            let previous = frame.disposal == 3 ? try image(of: context) : nil
            context.setBlendMode(.normal)
            context.draw(patch, in: rectangle)
            if next == index {
                cachedPixels[index] = try ScreenRaster.rgb565(image(of: context), side: ScreenAsset.side)
            }
            if frame.disposal == 2 {
                restoreBackground(of: frame, rectangle: rectangle, on: context)
            } else if let previous {
                context.setBlendMode(.copy)
                context.draw(previous, in: layout.rectangle)
            }
            next += 1
        }
        guard let pixels = cachedPixels[index] else { throw QKError("无法合成 GIF 第 \(index + 1) 帧") }
        return pixels
    }

    private func makeCanvas() throws -> CGContext {
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: nil, width: layout.width, height: layout.height, bitsPerComponent: 8,
                                      bytesPerRow: layout.width * 4, space: space, bitmapInfo: format) else {
            throw QKError("无法创建 GIF 合成画布")
        }
        context.interpolationQuality = .none
        context.clear(layout.rectangle)
        if layout.startsWithGlobalBackground, let color = backgroundColor(in: layout.globalPalette) {
            fill(layout.rectangle, with: color, on: context)
        }
        return context
    }

    private func image(of context: CGContext) throws -> CGImage {
        guard let image = context.makeImage() else { throw QKError("无法读取 GIF 合成画布") }
        return image
    }

    private func decodePatch(_ frame: GIFLayout.Frame, index: Int) throws -> CGImage {
        // Decode the unchanged LZW payload as an origin-aligned single-frame GIF.
        var patch = Data(bytes.prefix(layout.globalPalette?.upperBound ?? 13))
        patch.replaceSubrange(6..<10, with: [UInt8(truncatingIfNeeded: frame.width), UInt8(frame.width >> 8),
            UInt8(truncatingIfNeeded: frame.height), UInt8(frame.height >> 8)])
        if let transparency = frame.transparency {
            patch.replaceSubrange(3..<6, with: "89a".utf8)
            patch.append(contentsOf: [0x21, 0xf9, 4, 1, 0, 0, transparency, 0])
        }
        let descriptor = patch.count
        patch.append(bytes[frame.imageBlock])
        patch.replaceSubrange((descriptor + 1)..<(descriptor + 5), with: [0, 0, 0, 0])
        patch.append(0x3b)
        guard let source = CGImageSourceCreateWithData(patch as CFData, ScreenAsset.imageOptions),
              let image = CGImageSourceCreateImageAtIndex(source, 0, ScreenAsset.imageOptions),
              image.width == frame.width, image.height == frame.height else {
            throw QKError("无法解码 GIF 第 \(index + 1) 帧的局部图像")
        }
        return image
    }

    private func restoreBackground(of frame: GIFLayout.Frame, rectangle: CGRect, on context: CGContext) {
        if frame.transparency != nil {
            // The reference retains the first frame's canvas format. An opaque canvas shows the clear color as white.
            if layout.frames[0].transparency == nil { fill(rectangle, with: [255, 255, 255], on: context) }
            else { context.clear(rectangle) }
        } else if let color = backgroundColor(in: frame.localPalette ?? layout.globalPalette), layout.globalPalette != nil {
            fill(rectangle, with: color, on: context)
        } else if layout.globalPalette == nil, let topLeft = context.data?.assumingMemoryBound(to: UInt8.self), topLeft[3] != 0 {
            fill(rectangle, with: [topLeft[0], topLeft[1], topLeft[2]], on: context)
        } else {
            context.clear(rectangle)
        }
    }

    private func backgroundColor(in palette: Range<Int>?) -> [UInt8]? {
        guard let palette, layout.backgroundIndex < palette.count / 3 else { return nil }
        let offset = palette.lowerBound + layout.backgroundIndex * 3
        return Array(bytes[offset..<(offset + 3)])
    }

    private func fill(_ rectangle: CGRect, with rgb: [UInt8], on context: CGContext) {
        if let color = CGColor(colorSpace: space, components: rgb.map { CGFloat($0) / 255 } + [1]) {
            context.setBlendMode(.copy)
            context.setFillColor(color)
            context.fill(rectangle)
        }
    }
}
