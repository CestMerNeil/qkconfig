import CryptoKit
import Foundation

package enum MacroWriteVerificationMode: String, Encodable {
    case preflight, exercise, recover
}

package struct MacroWriteVerificationResult: Encodable {
    let mode: MacroWriteVerificationMode
    let testedSlot: Int
    let comparedOtherRegions: Int
    let originalMacroSHA256: String
    let plannedMacroSHA256: String
    let temporaryMacroSHA256: String?
    let restoredMacroSHA256: String?
    let flashWriteAttempted: Bool
}

// A one-slot experiment on a demonstrably empty bank. Regular macro editing uses MacroWritePlan.
struct MacroWriteVerification {
    private static let slot: UInt8 = 16
    private static let slotKeyCode: UInt8 = 0x83

    private let bank: MacroDeviceBank
    private let candidate: Data
    private let expected: Data

    init(backupData: Data) throws {
        let bank = try MacroDeviceBank(backupData: backupData)
        let original = bank.original
        guard original.bytes.allSatisfy({ $0 == 0 }) else {
            throw QKError("本次固定实验要求完整宏区为空")
        }
        for layer in KeymapBank.allCases {
            guard let region = bank.backup.regions.first(where: { $0.name == "keymap\(layer.rawValue)" }) else {
                throw QKError("备份缺少第 \(layer.rawValue) 层")
            }
            let bytes = Data(region.bytes.prefix(192))
            let mapping = try KeymapLayer(bank: layer, data: bytes, accumulator: PagedRead.byteSum(bytes))
            guard !mapping.keys.contains(where: { $0.layerCode == Self.slotKeyCode }),
                  !(mapping.storedBankSelected && bytes.prefix(191).contains(Self.slotKeyCode)) else {
                throw QKError("第 \(layer.rawValue) 层包含第 16 槽宏键码")
            }
        }
        let candidate = try MacroWritePlan.encode([.init(id: Self.slot, records: [
            .init(description: "A down", type: 2, value: 4),
            .init(description: "A up", type: 3, value: 4)
        ])])
        self.bank = bank
        self.candidate = candidate
        expected = try MacroWritePlan.expectedBank(afterWriting: candidate, over: original.bytes)
    }

    func run(_ mode: MacroWriteVerificationMode, via channel: some MacroWriteChannel & Sendable,
             waitForIdle: @escaping @Sendable () async throws -> Void) async throws -> MacroWriteVerificationResult {
        switch mode {
        case .preflight:
            _ = try await bank.verifyBaseline(via: channel)
            return result(mode)
        case .exercise:
            let transfer = try await bank.replace(candidate, restoreAfter: true, via: channel, waitForIdle: waitForIdle)
            return result(mode, temporary: transfer.saved, restored: transfer.restored, attempted: true)
        case .recover:
            let recovery = try await bank.restore(via: channel)
            return result(mode, restored: recovery.after, attempted: recovery.before.bytes != recovery.after.bytes)
        }
    }

    private func result(_ mode: MacroWriteVerificationMode, temporary: BackedUpRegion? = nil,
                        restored: BackedUpRegion? = nil, attempted: Bool = false) -> MacroWriteVerificationResult {
        MacroWriteVerificationResult(mode: mode, testedSlot: Int(Self.slot),
            comparedOtherRegions: bank.backup.regions.count - 1, originalMacroSHA256: bank.original.sha256,
            plannedMacroSHA256: SHA256.hash(data: expected).hex, temporaryMacroSHA256: temporary?.sha256,
            restoredMacroSHA256: restored?.sha256, flashWriteAttempted: attempted)
    }
}
