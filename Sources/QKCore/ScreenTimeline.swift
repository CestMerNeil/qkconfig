import CoreGraphics
import Foundation
import ImageIO

package enum ScreenTimelineInput {
    case gif(Data)
    case packed(Data)
    case blank
}

package struct ScreenTimelineEdit {
    package struct Summary: Encodable {
        enum Timing: String, Encodable { case fixed, typingSpeed }

        let asset: ScreenAssetSummary
        let timing: Timing
        let steadyFrameMilliseconds: [Int]?
    }

    package let bytes: Data
    package let summary: Summary

    private struct Step: Decodable {
        enum Operation: String, Decodable {
            case delay, insert, duplicate, delete, undo, reset, text, draw, erase
            case delayAll = "delay-all"
            case moveText = "move-text"
            case resizeText = "resize-text"
        }

        let op: Operation
        let frame: Int?
        let before: Int?
        let file: String?
        let milliseconds: Int?
        let id: String?
        let content: String?
        let origin: ScreenCanvas.Point?
        let fontSize: Int?
        let wheelSteps: Int?
        let color: String?
        let points: [ScreenCanvas.Point]?
        let brush: ScreenCanvas.Brush?
    }

    private struct Frame {
        enum Pixels {
            case rgb565(Data)
            case gif(ScreenGIF, index: Int)

            func render() throws -> Data {
                switch self {
                case .rgb565(let bytes): return bytes
                case .gif(let source, let index): return try source.pixels(at: index)
                }
            }
        }

        enum Delay {
            case code(UInt8)
            case gifMilliseconds(Int)

            var encoded: UInt8? {
                switch self {
                case .code(let code): return code
                case .gifMilliseconds(let duration): return ScreenAsset.gifDelayCode(for: duration)
                }
            }
        }

        let pixels: Pixels
        var delay: Delay
        var canvas = ScreenCanvas()

        func render() throws -> Data { try canvas.render(over: pixels.render()) }
    }

    package static func prepare(input: ScreenTimelineInput, edits: Data, relativeTo directory: URL,
                                slot: ScreenSlot? = nil) throws -> Self {
        let recipe: [Step]
        do { recipe = try JSONDecoder().decode([Step].self, from: edits) }
        catch { throw QKError("无法解析屏幕编辑 JSON，预期是带 op 字段的操作数组") }
        let original: Data?
        var frames: [Frame]
        switch input {
        case .packed(let data):
            let packed = Data(data)
            let info = try ScreenAsset.inspect(packed)
            original = packed
            let delays = ScreenAsset.playbackOrder(of: info.storedDelayCodes)
            frames = delays.enumerated().map { index, code in
                let offset = ScreenAsset.headerSize + index * ScreenAsset.frameBytes
                let pixels = packed[offset..<(offset + ScreenAsset.frameBytes)]
                return Frame(pixels: .rgb565(pixels), delay: .code(code))
            }
        case .gif(let bytes):
            original = nil
            let gif = try ScreenGIF(bytes)
            frames = try (0..<gif.frameCount).map { index in
                Frame(pixels: .gif(gif, index: index), delay: .gifMilliseconds(try gif.delayMilliseconds(at: index)))
            }
        case .blank:
            original = nil
            frames = [Frame(pixels: .rgb565(Data(count: ScreenAsset.frameBytes)), delay: .code(50))]
        }

        let initial = frames
        var history: [[Frame]] = []
        for (index, step) in recipe.enumerated() {
            do {
                switch step.op {
                case .undo:
                    guard let previous = history.popLast() else { throw QKError("没有可撤销的编辑") }
                    frames = previous
                case .reset:
                    frames = initial
                    history.removeAll()
                default:
                    history.append(frames)
                    try apply(step, to: &frames, relativeTo: directory)
                }
            } catch {
                throw QKError("屏幕编辑第 \(index + 1) 步（\(step.op.rawValue)）失败，\(error)")
            }
        }
        return try render(frames, retaining: original, slot: slot)
    }

    private static func apply(_ step: Step, to frames: inout [Frame], relativeTo directory: URL) throws {
        func position(_ number: Int?, maximum: Int) throws -> Int {
            guard let number, number >= 1, number <= maximum else { throw QKError("帧编号须在 1 到 \(maximum) 之间") }
            return number - 1
        }

        func requestedDelay() throws -> Frame.Delay {
            guard let delay = step.milliseconds, (32...510).contains(delay), delay.isMultiple(of: 2) else {
                throw QKError("设备固定延时需要 32 到 510 之间的偶数毫秒值")
            }
            return .code(UInt8(delay / 2))
        }

        switch step.op {
        case .delay:
            let index = try position(step.frame, maximum: frames.count)
            frames[index].delay = try requestedDelay()
        case .delayAll:
            let delay = try requestedDelay()
            for index in frames.indices { frames[index].delay = delay }
        case .insert:
            guard let file = step.file, !file.isEmpty else { throw QKError("插入图片需要 file 路径") }
            let index = try position(step.before, maximum: frames.count + 1)
            let delay = try requestedDelay()
            let url = URL(fileURLWithPath: file, relativeTo: directory)
            frames.insert(Frame(pixels: .rgb565(try readPicture(url)), delay: delay), at: index)
        case .duplicate:
            let index = try position(step.frame, maximum: frames.count)
            let frame = frames[index]
            frames.insert(frame, at: index + 1)
        case .delete:
            let index = try position(step.frame, maximum: frames.count)
            guard frames.count > 1 else { throw QKError("动画至少需要一帧") }
            frames.remove(at: index)
        case .text:
            let index = try position(step.frame, maximum: frames.count)
            guard let id = step.id, let content = step.content, let size = step.fontSize, let color = step.color else {
                throw QKError("插入文字需要 id、content、fontSize 和 color")
            }
            try frames[index].canvas.addText(id: id, content: content, origin: step.origin, size: size, color: .init(hex: color))
        case .moveText:
            let index = try position(step.frame, maximum: frames.count)
            guard let id = step.id, let point = step.origin else { throw QKError("移动文字需要 id 和 origin") }
            try frames[index].canvas.moveText(id: id, to: point)
        case .resizeText:
            let index = try position(step.frame, maximum: frames.count)
            guard let id = step.id else { throw QKError("调整文字需要 id") }
            try frames[index].canvas.resizeText(id: id, size: step.fontSize, wheelSteps: step.wheelSteps)
        case .draw:
            let index = try position(step.frame, maximum: frames.count)
            guard let points = step.points, let color = step.color else { throw QKError("绘图需要 points 和 color") }
            try frames[index].canvas.draw(points, brush: step.brush ?? .fine, color: .init(hex: color))
        case .erase:
            let index = try position(step.frame, maximum: frames.count)
            guard let points = step.points else { throw QKError("橡皮需要 points") }
            let base = try frames[index].pixels.render()
            try frames[index].canvas.erase(points, brush: step.brush ?? .fine, over: base)
        case .undo, .reset:
            throw QKError("撤销操作需要编辑记录")
        }
    }

    private static func readPicture(_ url: URL) throws -> Data {
        let options = ScreenAsset.imageOptions
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        if bytes.starts(with: "GIF87a".utf8) || bytes.starts(with: "GIF89a".utf8) {
            return try ScreenGIF(bytes).pixels(at: 0)
        }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options), CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatus(source) == .statusComplete else { throw QKError("无法读取插入的图片") }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any]
        let orientation = properties?[kCGImagePropertyOrientation as String] as? Int ?? 1
        let image: CGImage?
        if orientation != 1, let width = properties?[kCGImagePropertyPixelWidth as String] as? Int,
           let height = properties?[kCGImagePropertyPixelHeight as String] as? Int {
            let transform: [String: Any] = [kCGImageSourceCreateThumbnailFromImageAlways as String: true,
                                            kCGImageSourceCreateThumbnailWithTransform as String: true,
                                            kCGImageSourceThumbnailMaxPixelSize as String: max(width, height)]
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, transform as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, 0, options)
        }
        guard let image else { throw QKError("无法解码插入的图片") }
        return try ScreenRaster.rgb565(image, side: ScreenAsset.side)
    }

    private static func render(_ frames: [Frame], retaining original: Data?, slot: ScreenSlot?) throws -> Self {
        let layout = try ScreenAsset.Layout(frameCount: frames.count, slot: slot)
        let delays = try frames.enumerated().map { index, frame in
            guard let code = frame.delay.encoded else { throw QKError("第 \(index + 1) 帧的源延时超出设备范围，请为它设定新延时") }
            return code
        }
        var bytes = original.map { Data($0.prefix(ScreenAsset.headerSize)) } ?? Data(repeating: 0xff, count: ScreenAsset.headerSize)
        let oldFrameCount = original.map { Int($0[0]) }
        if let oldFrameCount, oldFrameCount > frames.count {
            bytes.replaceSubrange((frames.count + 1)...oldFrameCount, with: repeatElement(0xff, count: oldFrameCount - frames.count))
        }
        bytes[0] = UInt8(frames.count)
        bytes.replaceSubrange(1...frames.count, with: ScreenAsset.storedDelayOrder(for: delays))
        bytes.reserveCapacity(layout.paddedBytes)
        for frame in frames { bytes.append(try frame.render()) }
        if let original, oldFrameCount == frames.count {
            bytes.append(original.dropFirst(layout.logicalBytes))
        } else {
            bytes.append(Data(repeating: 0xff, count: layout.paddedBytes - layout.logicalBytes))
        }
        let asset = try ScreenAsset.inspect(bytes, slot: slot)
        let steady = slot == .one ? nil : asset.nominalFixedPlaybackMilliseconds
        return Self(bytes: bytes, summary: Summary(asset: asset, timing: slot == .one ? .typingSpeed : .fixed,
                                                  steadyFrameMilliseconds: steady))
    }
}
