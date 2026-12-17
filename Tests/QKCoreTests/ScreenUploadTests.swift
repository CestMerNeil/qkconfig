import Foundation
import Testing
@testable import QKCore

private func screenFixture(frames: Int = 1) -> Data {
    let logicalSize = 256 + 30_752 * frames
    let blocks = (logicalSize + 4095) / 4096
    var bytes = Data(repeating: 0xff, count: blocks * 4096)
    bytes[0] = UInt8(frames)
    bytes[1] = 25
    bytes[4096] = 0
    return bytes
}

private actor UploadScript: ScreenUploadChannel {
    enum Fault { case clockCloseAck, prepareAck, timeout, invalidLength, invalidPrefix, cancelled, finishAck }

    let fault: Fault?
    private(set) var features: [Data] = []
    private(set) var ids: [Int] = []
    private(set) var blocks: [Data] = []
    private(set) var progress: [ScreenUploadProgress] = []

    init(fault: Fault? = nil) { self.fault = fault }

    func recordProgress(_ event: ScreenUploadProgress) { progress.append(event) }

    func sendFeature(_ bytes: Data, id: Int) async throws {
        features.append(bytes)
        ids.append(id)
    }

    func getFeature(id: Int) async throws -> Data {
        #expect(id == 4)
        var ack = try #require(features.last)
        ack[3] = 1
        if (fault == .clockCloseAck && features.count == 4) ||
            (fault == .prepareAck && features.count == 6) || (fault == .finishAck && features.count == 7) {
            ack[63] = 1
        }
        return ack
    }

    func sendBlockAndWaitForProgress(_ bytes: Data, timeout: Duration) async throws -> Data {
        #expect(timeout == .seconds(1))
        blocks.append(bytes)
        var progress = Data(count: 64)
        progress.replaceSubrange(0..<3, with: [1, 0x5a, 2])
        if blocks.count == 2 {
            switch fault {
            case .timeout: throw QKError("simulated timeout")
            case .invalidLength: progress.removeLast()
            case .invalidPrefix: progress[1] = 0
            case .cancelled: throw CancellationError()
            default: progress[63] = 0x72 // Firmware assigns only the first three bytes.
            }
        }
        return progress
    }
}

@Test func uploadPlanUsesA16BitBlockCountAndStagesTheSlotWithoutClockSync() throws {
    let plan = try ScreenUploadPlan.prepare(screenFixture(frames: 68), slot: .one)
    #expect(plan.asset.blockCount == 511)
    #expect(plan.asset.destination?.endAddressExclusive == 0x4df000)
    let open = try #require(plan.preparation.last)
    #expect(Array(open.bytes.prefix(3)) == [4, 0x72, 0])
    #expect(Array(open.bytes[8..<10]) == [0xff, 0x01])
    #expect(open.expectedAck?.subdata(in: 8..<10) == Data([0xff, 1]))
    let planSlotFour = try ScreenUploadPlan.prepare(screenFixture(), slot: .four)
    #expect(planSlotFour.asset.destination?.chipSelect == 1)
    #expect(planSlotFour.asset.destination?.nextKnownSlotStart == nil)
    #expect(planSlotFour.preparation[2].bytes == Data([0x5a, 3] + Array(repeating: 0, count: 62)))
    #expect(planSlotFour.preparation[2].reportID == 0)
    #expect(planSlotFour.preparation[5].bytes[2] == 3)
    let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(planSlotFour)) as? [String: Any])
    #expect(object["bytes"] == nil && object["clockLocalDateTime"] == nil)
    #expect(throws: QKError.self) { try ScreenUploadPlan.prepare(screenFixture(frames: 69), slot: .one) }
}

@Test func uploadCanStageTheSelectedSlotAndSyncTheClockInTheSameTransaction() async throws {
    let bytes = screenFixture()
    let time = "2028-02-29T23:58:59"
    let plan = try ScreenUploadPlan.prepare(bytes, slot: .four, clockLocalDateTime: time)
    let withoutClock = try ScreenUploadPlan.prepare(bytes, slot: .four)
    var expected = Data(count: 64)
    expected.replaceSubrange(0..<11, with: [0x5a, 3, 0x5a, 28, 2, 29, 23, 58, 59, 0, 2])
    expected.replaceSubrange(62..<64, with: [0xaa, 0x55])
    #expect(plan.preparation.prefix(2) == withoutClock.preparation.prefix(2))
    #expect(plan.preparation[2] == .page(expected))
    #expect(plan.preparation.suffix(3) == withoutClock.preparation.suffix(3))
    #expect(plan.finish == withoutClock.finish)
    let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
    #expect(json["clockLocalDateTime"] as? String == time)

    let channel = UploadScript()
    let receipt = try await plan.replay(via: channel) { await channel.recordProgress($0) }
    #expect(await channel.ids == [4, 4, 0, 4, 4, 4, 4])
    #expect(await channel.features == (plan.preparation + [plan.finish]).map(\.bytes))
    #expect(receipt.progressReports == 8)
    #expect(await channel.progress == [.syncingClock] + (0...8).map { .sending(completed: $0, total: 8) } + [.finishing])
    #expect(throws: QKError.self) {
        try ScreenUploadPlan.prepare(bytes, slot: .four, clockLocalDateTime: "2027-02-29T23:58:59")
    }

    let invalidClockAck = UploadScript(fault: .clockCloseAck)
    await #expect(throws: QKError.self) {
        try await plan.replay(via: invalidClockAck) { await invalidClockAck.recordProgress($0) }
    }
    #expect(await invalidClockAck.features == plan.preparation.prefix(4).map(\.bytes))
    #expect(await invalidClockAck.blocks.isEmpty)
    #expect(await invalidClockAck.progress == [.syncingClock])
}

@Test(arguments: [ScreenSlot.one, .two, .three, .four])
func nativeUploadAlwaysStagesAndSynchronizesTheSelectedSlot(_ slot: ScreenSlot) throws {
    let plan = try ScreenUploadPlan.prepareForDevice(screenFixture(), slot: slot)
    let code = UInt8(slot.rawValue - 1)
    #expect(plan.clockLocalDateTime != nil)
    #expect(plan.preparation.map(\.reportID) == [4, 4, 0, 4, 4, 4])
    #expect(plan.preparation[2].bytes.prefix(3) == Data([0x5a, code, 0x5a]))
    #expect(plan.preparation[5].bytes.prefix(3) == Data([4, 0x72, code]))
    #expect(plan.preparation[5].bytes[8..<10] == Data([8, 0]))
}

@Test func uploadSendsUnmodifiedBlocksAndTakesOneProgressReportPerBlock() async throws {
    let bytes = screenFixture()
    let channel = UploadScript()
    let plan = try ScreenUploadPlan.prepare(bytes, slot: .three)
    let receipt = try await plan.replay(via: channel)
    let blocks = await channel.blocks
    #expect(receipt.progressReports == 8 && !receipt.storageVerified)
    #expect(blocks.count == 8 && blocks.allSatisfy { $0.count == 4096 })
    #expect(blocks[1].first == 0)
    #expect(blocks.reduce(into: Data()) { $0.append($1) } == bytes)
    #expect(await channel.ids == [4, 4, 0, 4, 4, 4, 4])
    #expect(await channel.features == (plan.preparation + [plan.finish]).map(\.bytes))
}

@Test(arguments: [UploadScript.Fault.timeout, .invalidLength, .invalidPrefix, .cancelled])
private func uploadStopsAfterMissingOrInvalidProgress(_ fault: UploadScript.Fault) async throws {
    let channel = UploadScript(fault: fault)
    let plan = try ScreenUploadPlan.prepare(screenFixture(), slot: .one)
    let progress: @Sendable (ScreenUploadProgress) async -> Void = { await channel.recordProgress($0) }
    if fault == .cancelled {
        await #expect(throws: CancellationError.self) { try await plan.replay(via: channel, progress: progress) }
    } else {
        await #expect(throws: QKError.self) { try await plan.replay(via: channel, progress: progress) }
    }
    #expect(await channel.blocks.count == 2)
    #expect(await channel.features == plan.preparation.map(\.bytes))
    #expect(await channel.progress == [.sending(completed: 0, total: 8), .sending(completed: 1, total: 8)])
}

@Test func uploadAbortsOnMalformedStartOrFinishAck() async throws {
    let plan = try ScreenUploadPlan.prepare(screenFixture(), slot: .two)
    let start = UploadScript(fault: .prepareAck)
    await #expect(throws: QKError.self) { try await plan.replay(via: start) }
    #expect(await start.blocks.isEmpty)
    #expect(await start.features.count == 6)
    let finish = UploadScript(fault: .finishAck)
    await #expect(throws: QKError.self) { try await plan.replay(via: finish) }
    #expect(await finish.blocks.count == 8)
    #expect(await finish.features.count == 7)
}
