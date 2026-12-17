import Foundation

package struct LayoutWritePlan: Encodable, Sendable {
    let layoutValue: String?
    let changedMacroSlots: [UInt8]
    let regions: [ConfigurationWriteTransaction.Region]
    let wholeSectorRecoveryVerified: Bool

    private let transaction: ConfigurationWriteTransaction

    private enum CodingKeys: String, CodingKey {
        case layoutValue, changedMacroSlots, regions, wholeSectorRecoveryVerified
    }

    package static func prepare(layout: Data, backup data: Data) throws -> Self {
        let backup = try ConfigurationBackup.validated(data)
        guard backup.formatVersion == 3 else {
            throw QKError("布局写入计划需要 backup read --prefetch 生成的版本 3 备份")
        }
        return try prepare(layout: layout, backup: backup, verification: .wholeSectors)
    }

    static func prepareForDevice(layout: Data, backup: ConfigurationBackup) throws -> Self {
        guard backup.formatVersion == 3, backup.usbRelease == StockWiredFirmware.ansi116.rawValue else {
            throw QKError("应用布局需要原版 ANSI 1.16 的有线板端备份")
        }
        return try prepare(layout: layout, backup: backup, verification: .usbLayout)
    }

    private static func prepare(layout: Data, backup: ConfigurationBackup,
                                verification: ConfigurationWriteTransaction.Verification) throws -> Self {
        let draft = try LayoutRestoreDraft.prepare(layout: layout, backup: backup,
                                                    preservingPlaceholders: verification != .usbLayout)
        let originals = Dictionary(uniqueKeysWithValues: backup.regions.map { ($0.name, $0) })
        var steps: [ConfigurationWriteTransaction.Step] = []
        if let macro = draft.macroPlan, macro.changed {
            let original = try backup.checkedMacroPrefetch()
            steps.append(try .init(original: original, selector: .macros, write: .macros, payload: macro.writePayload))
        }
        for layer in draft.layers {
            guard let logical = layer.logicalBank else { continue }
            guard let bank = KeymapBank(rawValue: layer.layer), let original = originals["keymap\(layer.layer)"] else {
                throw QKError("备份缺少第 \(layer.layer) 层")
            }
            let write: ConfigurationWriteTransaction.Step.Write
            let payload: Data
            if verification == .usbLayout {
                if let change = layer.changes.first(where: { KeyAction($0.proposedCode).kind == .unknown }) {
                    throw QKError("第 \(layer.layer) 层键位 \(change.keyValue) 的键码 \(change.proposedCode) 未识别")
                }
                write = .keymap(bank)
                payload = try KeymapStorage(original.bytes).payload(updating: logical)
            } else {
                write = .pages(command: 0x11, selection: bank.rawValue)
                payload = KeymapWritePlan.payload(original: original.bytes, logical: logical)
            }
            steps.append(try .init(original: original, selector: .keymapStorage(bank), write: write, payload: payload))
        }
        let transaction = ConfigurationWriteTransaction(label: "布局", backup: backup, steps: steps,
                                                        verification: verification)
        return Self(layoutValue: draft.layoutValue, changedMacroSlots: draft.macroPlan?.editedSlots ?? [],
            regions: transaction.regions, wholeSectorRecoveryVerified: transaction.wholeSectorRecoveryVerified, transaction: transaction)
    }

    @discardableResult
    func applyAndVerify(via channel: some MacroWriteChannel & Sendable,
                        waitForIdle: @escaping @Sendable () async throws -> Void) async throws -> ConfigurationBackup {
        try await transaction.applyAndVerify(via: channel, waitForIdle: waitForIdle)
    }

    func restore(via channel: some MacroWriteChannel,
                 waitForIdle: @escaping @Sendable () async throws -> Void) async throws {
        try await transaction.restore(via: channel, waitForIdle: waitForIdle)
    }
}
