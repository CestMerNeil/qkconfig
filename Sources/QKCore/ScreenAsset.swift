import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

package enum ScreenSlot: Int, CaseIterable {
    case one = 1, two, three, four

    package var frameLimit: Int {
        guard let nextKnownSlotStart else { return ScreenAsset.maxFrames }
        return ScreenAsset.Layout.maximumFrames(in: nextKnownSlotStart - startAddress)
    }

    package func accepts(frames: Int) -> Bool { (1...frameLimit).contains(frames) }

    package func preferred(forFrames count: Int) -> Self {
        if accepts(frames: count) { return self }
        return Self.allCases.first { $0.accepts(frames: count) } ?? self
    }

    var chipSelect: Int { rawValue <= 2 ? 0 : 1 }

    var startAddress: Int {
        switch self {
        case .one: 0x2e0000
        case .two: 0x4e0000
        case .three: 0
        case .four: 0x800000
        }
    }

    var nextKnownSlotStart: Int? {
        switch self {
        case .one: Self.two.startAddress
        case .three: Self.four.startAddress
        case .two, .four: nil
        }
    }
}

struct ScreenStorageRange: Encodable {
    let displaySlot: Int
    let chipSelect: Int
    let startAddress: Int
    let endAddressExclusive: Int
    let nextKnownSlotStart: Int?
    let usesTypingSpeed: Bool
}

package struct ScreenAssetSummary: Encodable {
    let width: Int
    let height: Int
    let frames: Int
    let frameBytes: Int
    let logicalBytes: Int
    let paddedBytes: Int
    let blockCount: Int
    let sourceDelayMilliseconds: [Int]?
    let storedDelayCodes: [UInt8]
    let firmwareCounterPresets: [UInt8]
    let sha256: String
    let destination: ScreenStorageRange?

    var nominalFixedPlaybackMilliseconds: [Int] {
        ScreenAsset.playbackOrder(of: firmwareCounterPresets).map { Int($0) * 2 }
    }
}

package struct ScreenGIFExport {
    package let bytes: Data
    package let summary: ScreenGIFExportSummary
}

package struct ScreenGIFExportSummary: Encodable {
    let input: ScreenAssetSummary
    let simulatedPressesPerSecond: UInt8?
    let nominalPlaybackDelayMilliseconds: [Int]
    let gifDelayMilliseconds: [Int]
    let gifSHA256: String
}

package struct ScreenAsset {
    package let bytes: Data
    package let summary: ScreenAssetSummary

    package static func validateFrameCount(_ frames: Int, slot: ScreenSlot) throws {
        _ = try Layout(frameCount: frames, slot: slot)
    }

    static let side = 124
    static let frameBytes = side * side * 2
    static let headerSize = 256
    static let spiProgramPageBytes = 256
    static let blockSize = 4096
    static let maxFrames = 128 // Host encoder limit, independent of the destination slot.

    struct Layout {
        let frameCount: Int
        let logicalBytes: Int
        let blockCount: Int
        let destination: ScreenStorageRange?

        var paddedBytes: Int { blockCount * ScreenAsset.blockSize }

        static func maximumFrames(in byteCount: Int) -> Int {
            let fullSectors = max(0, byteCount) / ScreenAsset.blockSize * ScreenAsset.blockSize
            let pixelBytes = max(0, fullSectors - ScreenAsset.headerSize)
            return min(ScreenAsset.maxFrames, pixelBytes / ScreenAsset.frameBytes)
        }

        init(frameCount: Int, slot: ScreenSlot?) throws {
            guard (1...ScreenAsset.maxFrames).contains(frameCount) else {
                throw QKError("设备格式的帧数须在 1 到 \(ScreenAsset.maxFrames) 之间")
            }
            self.frameCount = frameCount
            let logicalBytes = ScreenAsset.headerSize + ScreenAsset.frameBytes * frameCount
            let blockCount = (logicalBytes + ScreenAsset.blockSize - 1) / ScreenAsset.blockSize
            self.logicalBytes = logicalBytes
            self.blockCount = blockCount
            destination = try slot.map { slot in
                let end = slot.startAddress + blockCount * ScreenAsset.blockSize
                if let next = slot.nextKnownSlotStart, end > next {
                    let limit = slot.frameLimit
                    throw QKError("第 \(slot.rawValue) 槽到下一槽之间最多放入 \(limit) 帧，\(frameCount) 帧会越过该边界")
                }
                return ScreenStorageRange(displaySlot: slot.rawValue, chipSelect: slot.chipSelect,
                    startAddress: slot.startAddress, endAddressExclusive: end, nextKnownSlotStart: slot.nextKnownSlotStart,
                    usesTypingSpeed: slot == .one)
            }
        }
    }

    package static func inspect(_ bytes: Data, slot: ScreenSlot? = nil) throws -> ScreenAssetSummary {
        guard let count = bytes.first, (1...maxFrames).contains(Int(count)) else {
            throw QKError("屏幕素材头的帧数须在 1 到 \(maxFrames) 之间")
        }
        let layout = try Layout(frameCount: Int(count), slot: slot)
        guard bytes.count == layout.paddedBytes else {
            throw QKError("屏幕素材声明 \(count) 帧，按块补齐应为 \(layout.paddedBytes) 字节，实际为 \(bytes.count)")
        }
        return summarize(bytes, layout: layout, sourceDelays: nil)
    }

    static var imageOptions: CFDictionary { [kCGImageSourceShouldCache: false] as CFDictionary }

    package static func packGIF(at url: URL, slot: ScreenSlot? = nil) throws -> ScreenAsset {
        try packGIF(Data(contentsOf: url, options: .mappedIfSafe), slot: slot)
    }

    static func gifSource(_ candidate: CGImageSource?) throws -> CGImageSource {
        guard let candidate, CGImageSourceGetType(candidate) as String? == UTType.gif.identifier else {
            throw QKError("无法读取 GIF 文件")
        }
        return candidate
    }

    static func localGIFInfo(_ bytes: Data) throws -> (width: Int, height: Int, frames: Int) {
        let source = try gifSource(CGImageSourceCreateWithData(bytes as CFData, imageOptions))
        let frames = CGImageSourceGetCount(source)
        guard bytes.count >= 13, frames > 0, CGImageSourceGetStatus(source) == .statusComplete else {
            throw QKError("需要完整且尺寸有效的 GIF 文件")
        }
        // The logical screen descriptor follows the six-byte GIF version header.
        let offset = bytes.startIndex + 6
        let width = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        let height = Int(bytes[offset + 2]) | Int(bytes[offset + 3]) << 8
        guard width > 0, height > 0 else { throw QKError("需要完整且尺寸有效的 GIF 文件") }
        return (width, height, frames)
    }

    package static func packGIF(_ input: Data, slot: ScreenSlot? = nil) throws -> ScreenAsset {
        let gif = try ScreenGIF(input)
        let frameCount = gif.frameCount
        let layout = try Layout(frameCount: frameCount, slot: slot)
        var bytes = Data(repeating: 0xff, count: headerSize)
        bytes.reserveCapacity(layout.paddedBytes)
        bytes[0] = UInt8(frameCount)

        var delays: [Int] = []
        var delayCodes: [UInt8] = []
        for index in 0..<frameCount {
            let delay = try gif.delayMilliseconds(at: index)
            guard let code = gifDelayCode(for: delay) else {
                throw QKError("GIF 第 \(index + 1) 帧的延迟超出单字节可表示范围")
            }
            delays.append(delay)
            delayCodes.append(code)
            bytes.append(try gif.pixels(at: index))
        }
        bytes.replaceSubrange(1...frameCount, with: storedDelayOrder(for: delayCodes))
        bytes.append(Data(repeating: 0xff, count: layout.paddedBytes - layout.logicalBytes))
        return ScreenAsset(bytes: bytes, summary: summarize(bytes, layout: layout, sourceDelays: delays))
    }

    package static func exportGIF(_ bytes: Data, slot: ScreenSlot? = nil,
                                  simulatedPressesPerSecond: UInt8? = nil) throws -> ScreenGIFExport {
        let asset = try inspect(bytes, slot: slot)
        let nominalDelays: [Int]
        if let simulatedPressesPerSecond {
            guard slot == .one else { throw QKError("打字速度预览只适用于第 1 槽") }
            let ticks = switch simulatedPressesPerSecond {
            case 0: 250
            case 1...3: 83
            case 4...6: 41
            case 7...9: 31
            default: 25
            }
            nominalDelays = Array(repeating: ticks * 2, count: asset.frames)
        } else {
            nominalDelays = asset.nominalFixedPlaybackMilliseconds
        }
        let gifDelays = nominalDelays.map { ($0 + 5) / 10 * 10 }
        let output = NSMutableData()
        let gifKey = kCGImagePropertyGIFDictionary as String
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData,
                                        UTType.gif.identifier as CFString, asset.frames, nil) else {
            throw QKError("无法创建 GIF 输出")
        }
        CGImageDestinationSetProperties(destination, [gifKey: [kCGImagePropertyGIFLoopCount as String: 0]] as CFDictionary)
        for (index, delay) in gifDelays.enumerated() {
            let frame = try imageFromRGB565(bytes, at: headerSize + index * frameBytes)
            let timing = [kCGImagePropertyGIFUnclampedDelayTime as String: Double(delay) / 1000]
            CGImageDestinationAddImage(destination, frame, [gifKey: timing] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw QKError("无法编码屏幕 GIF") }
        var gif = output as Data
        // ImageIO can emit an 87a header even when it writes 89a timing extensions.
        if gif.starts(with: "GIF87a".utf8) {
            gif.replaceSubrange(0..<6, with: "GIF89a".utf8)
        }
        return ScreenGIFExport(bytes: gif, summary: ScreenGIFExportSummary(input: asset,
            simulatedPressesPerSecond: simulatedPressesPerSecond,
            nominalPlaybackDelayMilliseconds: nominalDelays, gifDelayMilliseconds: gifDelays,
            gifSHA256: SHA256.hash(data: gif).hex))
    }

    static func imageFromRGB565(_ bytes: Data, at offset: Int) throws -> CGImage {
        var rgb = Data(count: side * side * 4)
        rgb.withUnsafeMutableBytes { destination in
            bytes.withUnsafeBytes { buffer in
                let source = buffer.bindMemory(to: UInt8.self)
                let pixels = destination.bindMemory(to: UInt8.self)
                for index in 0..<(side * side) {
                    let value = UInt16(source[offset + 2 * index]) | UInt16(source[offset + 2 * index + 1]) << 8
                    let red = UInt8(value >> 11)
                    let green = UInt8((value >> 5) & 63)
                    let blue = UInt8(value & 31)
                    pixels[4 * index] = (red << 3) | (red >> 2)
                    pixels[4 * index + 1] = (green << 2) | (green >> 4)
                    pixels[4 * index + 2] = (blue << 3) | (blue >> 2)
                    pixels[4 * index + 3] = 0xff
                }
            }
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let provider = CGDataProvider(data: rgb as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                                  space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw QKError("无法解码屏幕素材的 RGB565 像素")
        }
        return image
    }

    private static func summarize(_ bytes: Data, layout: Layout, sourceDelays: [Int]?) -> ScreenAssetSummary {
        let codes = Array(bytes.dropFirst().prefix(layout.frameCount))
        return ScreenAssetSummary(width: side, height: side, frames: layout.frameCount, frameBytes: frameBytes,
            logicalBytes: layout.logicalBytes, paddedBytes: bytes.count, blockCount: layout.blockCount, sourceDelayMilliseconds: sourceDelays,
            storedDelayCodes: codes, firmwareCounterPresets: codes.map { $0 < 16 ? 25 : $0 },
            sha256: SHA256.hash(data: bytes).hex, destination: layout.destination)
    }

    static func gifDelayCode(for milliseconds: Int) -> UInt8? {
        guard (0...511).contains(milliseconds) else { return nil }
        return UInt8(max(1, milliseconds / 2))
    }

    // The firmware loads this frame's stored code before queuing the next frame.
    static func storedDelayOrder(for playbackCodes: [UInt8]) -> [UInt8] {
        Array(playbackCodes.dropFirst() + playbackCodes.prefix(1))
    }

    static func playbackOrder(of storedCodes: [UInt8]) -> [UInt8] {
        Array(storedCodes.suffix(1) + storedCodes.dropLast())
    }

    static func delayMilliseconds(_ source: CGImageSource, at index: Int) throws -> Int {
        let frame = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
        let gif = frame?[kCGImagePropertyGIFDictionary as String] as? [String: Any]
        let unclamped = gif?[kCGImagePropertyGIFUnclampedDelayTime as String] as? NSNumber
        let clamped = gif?[kCGImagePropertyGIFDelayTime as String] as? NSNumber
        let milliseconds = ((unclamped ?? clamped)?.doubleValue ?? 0.1) * 1000
        guard let rounded = Int(exactly: milliseconds.rounded()), rounded >= 0 else {
            throw QKError("GIF 第 \(index + 1) 帧的延迟无效")
        }
        return rounded
    }
}
