import Foundation

enum ReadSelector: Equatable, Sendable {
    case firmwareHeader
    case keymap(KeymapBank)
    case keymapStorage(KeymapBank)
    case lightingProfile
    case generalSettings
    case macros
    case keyLighting
    case matrixLighting
    case bankAC00

    var pages: Int {
        switch self {
        case .keymap: 3
        case .firmwareHeader, .lightingProfile, .generalSettings: 1
        case .macros: 48
        case .matrixLighting: 8
        case .keymapStorage, .keyLighting, .bankAC00: 9
        }
    }

    var includesFlashPrefetch: Bool {
        self != .firmwareHeader && self != .matrixLighting
    }

    var diagnosticName: String {
        switch self {
        case .keymap(let bank): "keymap\(bank.rawValue)"
        case .keymapStorage(let bank): "keymap\(bank.rawValue) 存储区"
        default: String(describing: self)
        }
    }
}

enum ReadFrame: Equatable {
    case select(ReadSelector)
    case finishRead

    var bytes: Data {
        var frame = Data(repeating: 0, count: 64)
        frame[0] = 4
        switch self {
        case .select(let selector):
            frame[8] = selector == .firmwareHeader ? 0 : UInt8(selector.pages)
            switch selector {
            case .firmwareHeader: frame[1] = 0x05
            case .keymap(let bank), .keymapStorage(let bank):
                frame[1] = 0x10
                frame[2] = bank.rawValue
            case .lightingProfile: frame[1] = 0x12
            case .generalSettings: frame[1] = 0x16
            case .macros: frame[1] = 0x14
            case .keyLighting: frame[1] = 0x22
            case .matrixLighting: frame[1] = 0xf5
            case .bankAC00: frame[1] = 0x26
            }
        case .finishRead: frame[1] = 2
        }
        return frame
    }

    func validateAck(_ data: Data) throws {
        guard data.count == 64 else { throw QKError("读取 ACK 长度为 \(data.count)，预期 64") }
        var expected = bytes
        expected[3] = 1
        if self == .finishRead { expected.replaceSubrange(4..<8, with: data.dropFirst(4).prefix(4)) }
        guard data == expected else {
            let request = bytes.prefix(3).hex
            if isRejection(data) { throw QKError("固件拒绝读取请求 \(request)（ACK FF）") }
            // A stale data page could contain key mappings or macros. Report offsets only.
            let offsets = zip(expected, data).enumerated().compactMap { index, pair in
                pair.0 == pair.1 ? nil : index
            }
            throw QKError("读取 ACK 不匹配，请求 \(request)，差异 \(offsets.count) 字节，首批偏移 \(Array(offsets.prefix(4)))")
        }
    }

    func isRejection(_ data: Data) -> Bool {
        var rejected = bytes
        rejected[3] = 0xff
        return data == rejected
    }
}

protocol ReadChannel {
    func send(_ frame: ReadFrame) async throws
    func get(id: Int) async throws -> Data
    /// Returns true after restoring idle. A channel may allow one recovery per session.
    func recoverRejectedSelection(_ selector: ReadSelector) async throws -> Bool
}

extension ReadChannel {
    func recoverRejectedSelection(_ selector: ReadSelector) async throws -> Bool { false }
}

package struct PagedRead {
    let bytes: Data
    let accumulator: UInt32

    static func byteSum(_ bytes: Data) -> UInt32 {
        bytes.reduce(UInt32(0)) { $0 + UInt32($1) }
    }

    static func acceptsAccumulator(_ sum: UInt32, for bytes: Data, includesPrefetch: Bool = true) -> Bool {
        // Configuration reads include a prefetched 64-byte page in their final sum.
        let visible = byteSum(bytes)
        let unobserved: UInt32 = includesPrefetch ? 64 * 255 : 0
        return (visible...visible + unobserved).contains(sum)
    }

    static func prefetchedFill(accumulator: UInt32, for bytes: Data) -> UInt8? {
        let visible = byteSum(bytes)
        // The sum uniquely determines an unseen page only at the two extremes.
        if accumulator == visible { return 0x00 }
        if accumulator == visible + 64 * 255 { return 0xff }
        return nil
    }

    private static func select(_ request: ReadFrame, via channel: some ReadChannel) async throws -> Data {
        try await Task.sleep(for: .milliseconds(3))
        try await channel.send(request)
        try await Task.sleep(for: .milliseconds(10))
        return try await channel.get(id: 4)
    }

    static func fetch(_ selector: ReadSelector, via channel: some ReadChannel,
                      includePrefetchedPage: Bool = false, expectedLightingPage: Data? = nil) async throws -> PagedRead {
        guard !includePrefetchedPage || selector.includesFlashPrefetch else {
            throw QKError("该读取命令没有可获取的 Flash 预取页")
        }
        let start = ContinuousClock.now
        var stage = "选择区域"
        do {
            return try await read(selector, via: channel, includePrefetchedPage: includePrefetchedPage,
                                  expectedLightingPage: expectedLightingPage, stage: &stage)
        } catch let error as QKError {
            let elapsed = start.duration(to: .now).components
            let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            throw QKError("\(selector.diagnosticName) · \(stage) · 已耗时 \(ms) ms · \(error)")
        }
    }

    private static func read(_ selector: ReadSelector, via channel: some ReadChannel,
                             includePrefetchedPage: Bool, expectedLightingPage: Data?, stage: inout String) async throws -> PagedRead {
        let request = ReadFrame.select(selector)
        let ack = try await select(request, via: channel)
        var bytes = Data()
        // ANSI 1.16 can deliver the page in place of the ACK after a firmware header read.
        // Accept only the exact write target and still verify the closing accumulator.
        if selector == .lightingProfile, let expectedLightingPage, ack.count == 64,
           ack == expectedLightingPage, LightingProfile(page: ack) != nil {
            bytes = ack
        } else if request.isRejection(ack), try await channel.recoverRejectedSelection(selector) {
            stage = "重新选择区域"
            try request.validateAck(await select(request, via: channel))
        } else {
            try request.validateAck(ack)
        }

        let pagesToRead = selector.pages + (includePrefetchedPage ? 1 : 0)
        for pageIndex in (bytes.count / 64)..<pagesToRead {
            stage = pageIndex == selector.pages ? "预取页" : "数据页 \(pageIndex + 1)/\(selector.pages)"
            let delay = pageIndex == selector.pages ? 10 : 3
            try await Task.sleep(for: .milliseconds(delay))
            let page = try await channel.get(id: 0)
            guard page.count == 64 else { throw QKError("数据页长度为 \(page.count)，预期 64") }
            if selector == .matrixLighting {
                let ordered = (0..<16).allSatisfy { item in
                    page[page.startIndex + 4 * item] == UInt8(pageIndex * 16 + item)
                }
                guard ordered else { throw QKError("逐键灯光 RAM 第 \(pageIndex + 1) 页的位置编号错误") }
            }
            bytes.append(page)
        }
        stage = "发送收尾请求"
        try await Task.sleep(for: .milliseconds(8))
        try await channel.send(.finishRead)
        stage = "收尾回执"
        try await Task.sleep(for: .milliseconds(8))
        let end = Data(try await channel.get(id: 4))
        try ReadFrame.finishRead.validateAck(end)
        stage = "收尾累计和"
        let sum = UInt32(end[4]) | UInt32(end[5]) << 8 | UInt32(end[6]) << 16 | UInt32(end[7]) << 24
        // The matrix path copies four-byte records from RAM without accumulating a sum.
        if selector == .matrixLighting {
            guard sum == 0 else { throw QKError("逐键灯光 RAM 的收尾累计字段应为零") }
        } else if !acceptsAccumulator(sum, for: bytes, includesPrefetch: selector.includesFlashPrefetch && !includePrefetchedPage) {
            throw QKError("收尾累计和与已知分页范围不符")
        }
        return PagedRead(bytes: bytes, accumulator: sum)
    }
}
