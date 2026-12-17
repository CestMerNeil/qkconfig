import CoreGraphics
import Foundation

enum ScreenRaster {
    private typealias RGB = SIMD3<UInt32>

    static func rgb565(_ frame: CGImage, side: Int) throws -> Data {
        let original = Dimensions(width: frame.width, height: frame.height)
        let bounds = Dimensions(width: side, height: side)
        // The reference measures an aspect fit, then fits the original into that integer size again.
        let size = original.fitted(inside: original.fitted(inside: bounds))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8,
                                      bytesPerRow: frame.width * 4, space: space, bitmapInfo: info),
              let rgba = context.data?.assumingMemoryBound(to: UInt8.self) else {
            throw QKError("无法分配 GIF 帧的栅格画布")
        }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))

        return withExtendedLifetime(context) {
            func sourcePixel(_ x: Int, _ y: Int) -> RGB {
                // Premultiplied RGB already gives the channels composited over black.
                let offset = y * context.bytesPerRow + x * 4
                return RGB(UInt32(rgba[offset]), UInt32(rgba[offset + 1]), UInt32(rgba[offset + 2]))
            }
            if size == original {
                return centered(side: side, size: size, pixel: sourcePixel)
            }
            if size.width < original.width || size.height < original.height {
                let columns = (0..<size.width).map { Coverage(index: $0, from: original.width, to: size.width) }
                let rows = (0..<size.height).map { Coverage(index: $0, from: original.height, to: size.height) }
                return centered(side: side, size: size) { x, y in
                    // The horizontal sum retains ten fractional bits until the vertical pass.
                    let color = rows[y].sum { row in columns[x].sum { sourcePixel($0, row) } &>> 4 }
                    return color &>> 24
                }
            }
            let columns = (0..<size.width).map { Interpolation(index: $0, from: original.width, to: size.width) }
            let rows = (0..<size.height).map { Interpolation(index: $0, from: original.height, to: size.height) }
            return centered(side: side, size: size) { x, y in
                columns[x].mix { column in rows[y].mix { sourcePixel(column, $0) } }
            }
        }
    }

    private static func centered(side: Int, size: Dimensions, pixel: (Int, Int) -> RGB) -> Data {
        let left = (side - size.width) / 2
        let top = (side - size.height) / 2
        var output = Data(count: side * side * 2)
        output.withUnsafeMutableBytes { buffer in
            let bytes = buffer.bindMemory(to: UInt8.self)
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let color = pixel(x, y)
                    let packed = ((color.x >> 3) << 11) | ((color.y >> 2) << 5) | (color.z >> 3)
                    let offset = ((top + y) * side + left + x) * 2
                    bytes[offset] = UInt8(truncatingIfNeeded: packed)
                    bytes[offset + 1] = UInt8(packed >> 8)
                }
            }
        }
        return output
    }

    private struct Dimensions: Equatable {
        let width: Int
        let height: Int

        func fitted(inside bounds: Self) -> Self {
            let widthAtFullHeight = bounds.height * width / height
            if widthAtFullHeight <= bounds.width {
                return Self(width: max(1, widthAtFullHeight), height: bounds.height)
            }
            return Self(width: bounds.width, height: max(1, bounds.width * height / width))
        }
    }

    private struct Interpolation {
        let first: Int
        let fraction: UInt32

        init(index: Int, from source: Int, to destination: Int) {
            // Sample at pixel centers on a 16.16 grid. The reference uses the high eight fractional bits.
            let step = (source << 16) / destination
            let center = (source << 15) / destination - (1 << 15) + index * step
            let floor = center >> 16
            first = min(source - 1, max(0, floor))
            fraction = floor == first && first < source - 1 ? UInt32((center >> 8) & 255) : 0
        }

        func mix(_ sample: (Int) -> RGB) -> RGB {
            let left = sample(first)
            guard fraction != 0 else { return left }
            return ((left &* (256 - fraction)) &+ (sample(first + 1) &* fraction)) &>> 8
        }
    }

    private struct Coverage {
        private static let scale: UInt32 = 1 << 14
        let start: Int
        let lastSourceIndex: Int
        let fullWeight: UInt32
        let leadingWeight: UInt32

        init(index: Int, from source: Int, to destination: Int) {
            let edge = index * ((source << 16) / destination)
            start = edge >> 16
            lastSourceIndex = source - 1
            let total = Int(Self.scale)
            fullWeight = UInt32((destination * total + source - 1) / source)
            let firstPixelArea = 65536 - (edge & 65535)
            leadingWeight = (UInt32(firstPixelArea) * fullWeight) >> 16
        }

        func sum(_ sample: (Int) -> RGB) -> RGB {
            var color = sample(start) &* leadingWeight
            var remaining = Self.scale - leadingWeight
            var index = start
            while remaining > 0 {
                index = min(index + 1, lastSourceIndex)
                let weight = min(remaining, fullWeight)
                color = color &+ (sample(index) &* weight)
                remaining -= weight
            }
            return color
        }
    }
}
