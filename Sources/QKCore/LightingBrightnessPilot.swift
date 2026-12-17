import CryptoKit
import Foundation

package struct LightingBrightnessPilotResult: Encodable {
    let originalBrightness: UInt8
    let temporaryBrightness: UInt8
    let restoredBrightness: UInt8
    let verifiedReadbackBytes: Int
    let originalReadbackSHA256: String
    let temporaryReadbackSHA256: String
    let restoredReadbackSHA256: String
}

struct LightingBrightnessPilot: Sendable {
    private let step: ConfigurationWriteTransaction.Step
    private static let brightnessOffset = 9

    init(backupData: Data, targetBrightness: UInt8? = nil) throws {
        let backup = try ConfigurationBackup.validated(backupData)
        guard backup.formatVersion == 3,
              let original = backup.regions.first(where: { $0.name == "lightingProfile" }),
              original.bytes.count == 128 else {
            throw QKError("LED 亮度试验需要包含 128 字节灯效区的原厂 1.16 版本 3 备份")
        }
        let old = original.bytes
        guard old.suffix(64).allSatisfy({ $0 == 0xff }), old[14..<16] == Data([0xaa, 0x55]),
              LightingProfile.modes[old[0]]?.fields.contains(.brightness) == true,
              old[Self.brightnessOffset] <= 5 else {
            throw QKError("LED 亮度试验要求支持亮度的原厂灯效页、有效亮度和全 FF 的预取页")
        }
        var payload = Data(old.prefix(64))
        let brightness = payload[Self.brightnessOffset]
        let temporary = targetBrightness ?? (brightness == 0 ? 1 : brightness - 1)
        guard temporary <= 5 else { throw QKError("试验亮度须在 0 到 5 之间") }
        guard temporary != brightness else { throw QKError("试验亮度 \(temporary) 与原亮度相同") }
        payload[Self.brightnessOffset] = temporary
        step = try .init(original: original, selector: .lightingProfile,
                         write: .pages(command: 0x13, selection: 0), payload: payload)
    }

    func permitsWrite(_ bytes: Data, id: Int) -> Bool {
        if id == 0 { return bytes == step.payload || bytes == step.restorationPayload }
        return id == 4 && [FF13WriteReport.control(0x18), .control(0x13, pages: 1), .control(0x02)]
            .contains { $0.bytes == bytes }
    }

    func run(via channel: some MacroWriteChannel & Sendable,
             waitForIdle: @escaping @Sendable () async throws -> Void,
             observe: () async throws -> Void,
             log: @Sendable (String) -> Void) async throws -> LightingBrightnessPilotResult {
        let baseline = step.original.bytes
        guard try await read(via: channel, waitForIdle: waitForIdle) == baseline else {
            throw QKError("设备的 128 字节灯效区与提供的备份不一致")
        }
        try Task.checkCancellation()
        let original = baseline[Self.brightnessOffset]
        let temporary = step.payload[Self.brightnessOffset]
        do {
            try await step.transferAndVerify(step.payload, expecting: step.expected, via: channel, waitForIdle: waitForIdle)
            log("LED pilot applied original=\(original) temporary=\(temporary) verified_bytes=128")
            try await observe()
            try await restore(via: channel, waitForIdle: waitForIdle)
        } catch {
            let failure = error
            let recovery = Task {
                try await waitForIdle()
                try await restore(via: channel, waitForIdle: waitForIdle)
            }
            do {
                try await recovery.value
            } catch {
                throw QKError("LED 试验中止（\(failure)）。无法确认灯效恢复（\(error)）。请保留原备份")
            }
            throw QKError("LED 试验中止（\(failure)）。灯效区已核对恢复至原备份的 128 字节")
        }

        let originalHash = step.original.sha256
        log("LED pilot restored brightness=\(original) verified_bytes=128")
        return .init(originalBrightness: original, temporaryBrightness: temporary, restoredBrightness: original,
                     verifiedReadbackBytes: baseline.count, originalReadbackSHA256: originalHash,
                     temporaryReadbackSHA256: SHA256.hash(data: step.expected).hex, restoredReadbackSHA256: originalHash)
    }

    private func read(via channel: some ReadChannel, waitForIdle: () async throws -> Void) async throws -> Data {
        let observed = try await PagedRead.fetch(.lightingProfile, via: channel, includePrefetchedPage: true)
        try await waitForIdle()
        return observed.bytes
    }

    private func restore(via channel: some MacroWriteChannel, waitForIdle: () async throws -> Void) async throws {
        let observed = try await read(via: channel, waitForIdle: waitForIdle)
        if observed == step.original.bytes { return }
        guard try step.matchesProgress(observed) else { throw QKError("灯效区不符合试验值或已核对的中断状态") }
        try await step.transferAndVerify(step.restorationPayload, expecting: step.original.bytes,
                                         via: channel, waitForIdle: waitForIdle)
    }
}
