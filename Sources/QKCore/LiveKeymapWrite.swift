import CryptoKit
import Foundation

struct KeymapStorage: Sendable {
    let bytes: Data

    var writable: Data { Data(bytes.prefix(KeymapWritePlan.writableBytes)) }
    var restored: Data { KeymapWritePlan.readback(after: writable) }

    var restorationPayload: Data {
        payload(updating: Data(bytes.prefix(ReadSelector.keymap(.zero).pages * KeymapWritePlan.pageBytes)))
    }

    init(_ bytes: Data) throws {
        let page = KeymapWritePlan.pageBytes
        // The factory initializes unused layers to zero. Erasing that padding preserves their default assignments.
        guard bytes.count == KeymapWritePlan.writableBytes + page,
              bytes.suffix(page).allSatisfy({ $0 == 0xff }) || bytes.allSatisfy({ $0 == 0 }) else {
            throw QKError("该层有当前写法无法保留的键表尾页")
        }
        self.bytes = bytes
    }

    init(_ read: PagedRead) throws {
        guard read.bytes.count == KeymapWritePlan.writableBytes,
              let fill = PagedRead.prefetchedFill(accumulator: read.accumulator, for: read.bytes) else {
            throw QKError("无法核对该层的键表尾页")
        }
        try self.init(read.bytes + Data(repeating: fill, count: KeymapWritePlan.pageBytes))
    }

    func payload(updating logicalBank: Data) -> Data {
        let bytes = KeymapWritePlan.payload(original: writable, logical: logicalBank)
        let page = KeymapWritePlan.pageBytes
        let lastNonErased = bytes.lastIndex { $0 != 0xff } ?? 0
        let count = max(logicalBank.count / page, lastNonErased / page + 1)
        return Data(bytes.prefix(count * page))
    }

    static func programmed(_ payload: Data) -> Data {
        let padding = KeymapWritePlan.writableBytes + KeymapWritePlan.pageBytes - payload.count
        return payload + Data(repeating: 0xff, count: padding)
    }
}

struct LiveKeymapWrite: Sendable {
    private let bank: KeymapBank
    private let original: KeymapStorage
    private let payload: Data?
    var pageCount: Int { (payload?.count ?? 0) / KeymapWritePlan.pageBytes }

    init(layer: KeymapLayer, key: PhysicalKeyLayout.Key, code: UInt8, observed: PagedRead) throws {
        guard let bank = KeymapBank(rawValue: layer.selector), layer.firmware == .ansi116,
              key.bindingEvidence == .stockClient,
              layer.positions.contains(where: { $0.index == key.index && $0.scan == key.scan && $0.base == key.positionCode }),
              let assignment = layer.keys.first(where: { $0.index == key.index }),
              KeyAction(code).kind != .unknown else {
            throw QKError("所选键位或层未匹配原版键表")
        }
        let original = try KeymapStorage(observed)
        let nominal = Data(original.bytes.prefix(ReadSelector.keymap(bank).pages * KeymapWritePlan.pageBytes))
        guard SHA256.hash(data: nominal).hex == layer.sha256 else {
            throw QKError("板上键位已改变，请重新读取后再调整")
        }

        self.bank = bank
        self.original = original
        payload = assignment.layerCode == code ? nil
            : layer.applyingChanges([key.index: code], to: nominal).map(original.payload(updating:))
    }

    func apply(via channel: some ReadChannel & Sendable,
               send: @escaping @Sendable (Data, Int) async throws -> Void,
               waitForIdle: @escaping @Sendable () async throws -> Void) async throws -> KeymapLayer {
        guard let payload else { return try decode(original.bytes) }
        try Task.checkCancellation()
        var startedProgramming = false
        do {
            let readback = try await transfer(payload, via: channel, send: send, subsequentPageDelay: .zero) {
                startedProgramming = true
            }
            return try decode(readback)
        } catch {
            guard startedProgramming else { throw error }
            let failure = error
            let recovery = Task {
                try await waitForIdle()
                let current = try KeymapStorage(await PagedRead.fetch(.keymapStorage(bank), via: channel)).bytes
                if current == original.bytes || current == original.restored { return }
                let updated = KeymapStorage.programmed(payload)
                guard KeymapWritePlan.matchesProgrammedPrefix(current, of: updated) ||
                        KeymapWritePlan.matchesProgrammedPrefix(current, of: original.restored) else {
                    throw QKError("当前键表超出可核对的写入状态")
                }
                _ = try await transfer(original.restorationPayload, via: channel, send: send)
            }
            do {
                try await recovery.value
            } catch {
                throw QKError("改键中止（\(failure)），原键位恢复未确认（\(error)）。请重新读取键盘")
            }
            throw QKError("改键中止（\(failure)），已读回原键位")
        }
    }

    private func transfer(_ payload: Data, via channel: some ReadChannel,
                          send: (Data, Int) async throws -> Void, subsequentPageDelay: Duration = .milliseconds(30),
                          beforeData: () -> Void = {}) async throws -> Data {
        var pageDelay = Duration.milliseconds(30)
        for report in KeymapWritePlan.makeReports(for: payload, bank: bank) {
            if report.reportID == 0 { beforeData() }
            try await report.exchange(pageDelay: pageDelay, send: send, get: channel.get)
            if report.reportID == 0 { pageDelay = subsequentPageDelay }
        }
        let checked = try KeymapStorage(await PagedRead.fetch(.keymapStorage(bank), via: channel)).bytes
        guard checked == KeymapStorage.programmed(payload) else {
            throw QKError("键表读回与预期字节不一致")
        }
        return checked
    }

    private func decode(_ bytes: Data) throws -> KeymapLayer {
        let nominalBytes = ReadSelector.keymap(bank).pages * KeymapWritePlan.pageBytes
        return try KeymapLayer(bank: bank, data: Data(bytes.prefix(nominalBytes)),
                               accumulator: PagedRead.byteSum(bytes.prefix(nominalBytes + KeymapWritePlan.pageBytes)))
    }
}
