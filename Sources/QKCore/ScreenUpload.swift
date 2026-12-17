import Foundation

protocol ScreenUploadChannel: Sendable {
    func sendFeature(_ bytes: Data, id: Int) async throws
    func getFeature(id: Int) async throws -> Data

    // Arm the FF68 interrupt IN wait before transmitting this unnumbered FF68 Output.
    func sendBlockAndWaitForProgress(_ bytes: Data, timeout: Duration) async throws -> Data
}

package enum ScreenUploadProgress: Equatable, Sendable {
    case syncingClock
    case sending(completed: Int, total: Int)
    case finishing
}

package struct ScreenUploadReceipt: Sendable {
    package let progressReports: Int
    let storageVerified = false
}

package struct ScreenUploadFailure: Error, CustomStringConvertible, Sendable {
    package let description: String
    package let requiresPowerCycle: Bool
}

struct ScreenTransfer: Encodable {
    let preparation: [FF13WriteReport]
    let finish: FF13WriteReport
    let progressTimeoutMilliseconds = 1000

    private let bytes: Data
    private let blockCount: Int
    private enum CodingKeys: String, CodingKey { case preparation, finish, progressTimeoutMilliseconds }

    static func matchesProgress(_ report: Data) -> Bool {
        report.count == 64 && report.starts(with: [1, 0x5a, 2])
    }

    init(validatedBytes bytes: Data, slot: ScreenSlot, clock: ClockSyncDraft? = nil) {
        let blocks = bytes.count / ScreenAsset.blockSize
        let slotCode = UInt8(slot.rawValue - 1)
        var stageSlot = Data(count: 64)
        stageSlot[0] = 0x5a
        stageSlot[1] = slotCode
        // A zero at byte 2 stages the slot without updating the RTC.
        let stage = clock?.reports ?? [.control(0x18), .control(0x28, pages: 1), .page(stageSlot), .control(2)]
        self.init(bytes: bytes, preparation: stage + [
            .control(0x18), .control(0x72, selector: slotCode, pages: UInt16(blocks))
        ])
    }

    init(clockViewSector bytes: Data) {
        self.init(bytes: bytes, preparation: [.control(0x18), .control(0x38, pages: 1)])
    }

    private init(bytes: Data, preparation: [FF13WriteReport]) {
        self.bytes = Data(bytes)
        self.preparation = preparation
        blockCount = bytes.count / ScreenAsset.blockSize
        finish = .control(2)
    }

    // The caller owns both interfaces for the whole transaction. An interrupted block can persist in the device.
    func replay(via channel: some ScreenUploadChannel,
                progress: @Sendable (ScreenUploadProgress) async -> Void = { _ in }) async throws -> ScreenUploadReceipt {
        for report in preparation {
            try await report.exchange(send: channel.sendFeature, get: channel.getFeature)
        }

        await progress(.sending(completed: 0, total: blockCount))
        for block in 0..<blockCount {
            try Task.checkCancellation()
            let start = block * ScreenAsset.blockSize
            let payload = bytes.subdata(in: start..<(start + ScreenAsset.blockSize))
            do {
                let progress = try await channel.sendBlockAndWaitForProgress(payload,
                    timeout: .milliseconds(progressTimeoutMilliseconds))
                guard Self.matchesProgress(progress) else {
                    throw QKError("FF68 进度报文的长度或前缀不匹配")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw QKError("屏幕素材第 \(block + 1)/\(blockCount) 块停止，已收到 \(block) 个进度回执，实际存储状态未知。\(error)")
            }
            await progress(.sending(completed: block + 1, total: blockCount))
        }

        await progress(.finishing)
        try await finish.exchange(send: channel.sendFeature, get: channel.getFeature)
        return ScreenUploadReceipt(progressReports: blockCount)
    }
}

package struct ScreenUploadPlan: Encodable {
    let asset: ScreenAssetSummary
    let clockLocalDateTime: String?
    private let transfer: ScreenTransfer
    private enum CodingKeys: String, CodingKey { case asset, clockLocalDateTime, preparation, finish, progressTimeoutMilliseconds }

    var preparation: [FF13WriteReport] { transfer.preparation }
    var finish: FF13WriteReport { transfer.finish }

    package static func prepare(_ bytes: Data, slot: ScreenSlot, clockLocalDateTime: String? = nil) throws -> Self {
        let clock = try clockLocalDateTime.map { try ClockSyncDraft.prepare(localDateTime: $0, uploadSlot: slot) }
        return try prepare(bytes, slot: slot, clock: clock)
    }

    static func prepareForDevice(_ bytes: Data, slot: ScreenSlot) throws -> Self {
        try prepare(bytes, slot: slot, clock: ClockSyncDraft.prepare(uploadSlot: slot))
    }

    private static func prepare(_ bytes: Data, slot: ScreenSlot, clock: ClockSyncDraft?) throws -> Self {
        let asset = try ScreenAsset.inspect(bytes, slot: slot)
        return Self(asset: asset, clockLocalDateTime: clock?.localDateTime,
                    transfer: ScreenTransfer(validatedBytes: bytes, slot: slot, clock: clock))
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(asset, forKey: .asset)
        try fields.encodeIfPresent(clockLocalDateTime, forKey: .clockLocalDateTime)
        try fields.encode(preparation, forKey: .preparation)
        try fields.encode(finish, forKey: .finish)
        try fields.encode(transfer.progressTimeoutMilliseconds, forKey: .progressTimeoutMilliseconds)
    }

    func replay(via channel: some ScreenUploadChannel,
                progress: @Sendable (ScreenUploadProgress) async -> Void = { _ in }) async throws -> ScreenUploadReceipt {
        if clockLocalDateTime != nil { await progress(.syncingClock) }
        return try await transfer.replay(via: channel, progress: progress)
    }
}
