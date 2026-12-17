import CoreGraphics
import CoreText
import Foundation

struct ScreenCanvas {
    struct Point: Decodable {
        let x: Int
        let y: Int

        var isOnCanvas: Bool {
            (0..<ScreenAsset.side).contains(x) && (0..<ScreenAsset.side).contains(y)
        }

        var pixelCenter: CGPoint {
            CGPoint(x: Double(x) + 0.5, y: Double(ScreenAsset.side - y) - 0.5)
        }
    }

    enum Brush: String, Decodable {
        case fine, medium, thick

        var width: CGFloat {
            switch self {
            case .fine: 2
            case .medium: 5
            case .thick: 8
            }
        }
    }

    struct Color {
        let red: UInt8
        let green: UInt8
        let blue: UInt8

        init(hex string: String) throws {
            let hex = string.hasPrefix("#") ? string.dropFirst() : string[...]
            guard hex.utf8.count == 6, hex.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }), let value = UInt32(hex, radix: 16) else { throw QKError("画布颜色须为六位十六进制 RGB") }
            red = UInt8(truncatingIfNeeded: value >> 16)
            green = UInt8(truncatingIfNeeded: value >> 8)
            blue = UInt8(truncatingIfNeeded: value)
        }

        init(red: UInt8, green: UInt8, blue: UInt8) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        var cgColor: CGColor {
            CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
        }
    }

    private struct TextLayer {
        let id: String
        let content: String
        var origin: Point
        var size: Int
        let color: Color
    }

    private enum Layer {
        case text(TextLayer)
        case stroke([Point], Brush, Color)
    }

    private var layers: [Layer] = []

    mutating func addText(id: String, content: String, origin: Point?, size: Int, color: Color) throws {
        guard !id.isEmpty, !content.isEmpty else { throw QKError("文字需要非空 id 和内容") }
        guard textLayerIndex(for: id) == nil else { throw QKError("当前帧已存在该文字 id") }
        let position = origin ?? Point(x: ScreenAsset.side / 2, y: ScreenAsset.side / 2)
        guard position.isOnCanvas else { throw QKError("文字坐标超出画布") }
        try Self.checkFontSize(size)
        layers.append(.text(TextLayer(id: id, content: content, origin: position, size: size, color: color)))
    }

    mutating func moveText(id: String, to point: Point) throws {
        guard point.isOnCanvas else { throw QKError("文字坐标超出画布") }
        guard let index = textLayerIndex(for: id), case .text(var text) = layers[index] else {
            throw QKError("当前帧找不到该文字 id")
        }
        text.origin = point
        layers[index] = .text(text)
    }

    mutating func resizeText(id: String, size: Int?, wheelSteps: Int?) throws {
        guard let index = textLayerIndex(for: id), case .text(var text) = layers[index] else {
            throw QKError("当前帧找不到该文字 id")
        }
        switch (size, wheelSteps) {
        case (let size?, nil):
            try Self.checkFontSize(size)
            text.size = size
        case (nil, let steps?) where steps != 0:
            let delta = steps > 0 ? 2 : -2
            let first = min(60, max(2, text.size + delta))
            let additional = Int(min(29, steps.magnitude - 1))
            text.size = min(60, max(2, first + delta * additional))
        case (nil, .some(0)):
            return
        default:
            throw QKError("调整文字需要 fontSize 或 wheelSteps 中的一项")
        }
        layers[index] = .text(text)
    }

    mutating func draw(_ points: [Point], brush: Brush, color: Color) throws {
        try Self.checkStroke(points)
        layers.append(.stroke(points, brush, color))
    }

    mutating func erase(_ points: [Point], brush: Brush, over base: Data) throws {
        try Self.checkStroke(points)
        let context = try bitmap(over: base)
        let first = points[0]
        let offset = first.y * context.bytesPerRow + first.x * 4
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { throw QKError("无法读取画布取色点") }
        let sampled = withExtendedLifetime(context) {
            Color(red: bytes[offset], green: bytes[offset + 1], blue: bytes[offset + 2])
        }
        layers.append(.stroke(points, brush, sampled))
    }

    func render(over base: Data) throws -> Data {
        guard !layers.isEmpty else { return base }
        guard let image = try bitmap(over: base).makeImage() else { throw QKError("无法导出画布") }
        return try ScreenRaster.rgb565(image, side: ScreenAsset.side)
    }

    private func bitmap(over base: Data) throws -> CGContext {
        let side = ScreenAsset.side
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: space, bitmapInfo: info) else {
            throw QKError("无法创建屏幕编辑画布")
        }
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        context.interpolationQuality = .none
        context.draw(try ScreenAsset.imageFromRGB565(base, at: 0), in: bounds)
        context.clip(to: bounds)
        context.setShouldSmoothFonts(false)
        for layer in layers {
            switch layer {
            case .text(let text):
                Self.draw(text, in: context)
            case .stroke(let points, let brush, let color):
                context.setStrokeColor(color.cgColor)
                context.setLineWidth(brush.width)
                context.setLineCap(.butt)
                context.setLineJoin(.miter)
                context.beginPath()
                context.addLines(between: points.map(\.pixelCenter))
                context.strokePath()
            }
        }
        return context
    }

    private static func draw(_ text: TextLayer, in context: CGContext) {
        let font = CTFontCreateUIFontForLanguage(.system, CGFloat(text.size), nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, CGFloat(text.size), nil)
        let ascent = CTFontGetAscent(font)
        let lineHeight = (ascent + CTFontGetDescent(font) + CTFontGetLeading(font)).rounded(.up)
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorAttributeName as String): text.color.cgColor
        ]
        let lines = text.content.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, content) in lines.enumerated() {
            let baseline = CGFloat(ScreenAsset.side - text.origin.y) - ascent - CGFloat(index) * lineHeight
            guard baseline + ascent > 0 else { break }
            let attributed = NSAttributedString(string: String(content), attributes: attributes)
            let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
            context.saveGState()
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: CGFloat(text.origin.x), y: baseline)
            CTLineDraw(line, context)
            context.restoreGState()
        }
    }

    private func textLayerIndex(for id: String) -> Int? {
        layers.firstIndex { layer in
            if case .text(let text) = layer { return text.id == id }
            return false
        }
    }

    private static func checkStroke(_ points: [Point]) throws {
        guard (2...500).contains(points.count), points.allSatisfy(\.isOnCanvas) else {
            throw QKError("笔划需要 2 到 500 个画布内的点")
        }
    }

    private static func checkFontSize(_ size: Int) throws {
        guard size > 0, Int32(exactly: size) != nil else { throw QKError("画布字号须为 32 位正整数") }
    }
}
