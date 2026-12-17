import CryptoKit
import Foundation

struct ConfigurationWriteTransaction: Sendable {
    enum Verification: Sendable { case wholeSectors, usbLayout }

    enum Recovery: String, Encodable, Sendable {
        case verified, missingSectorTail, nonErasedBytesOutsideWriteRange
    }

    struct Region: Encodable, Sendable {
        let name: String
        let flashAddress: UInt32
        let pagesToWrite: Int
        let eraseBytes: Int
        let readbackBytes: Int
        let expectedReadbackSHA256: String
        let knownNonErasedBytesOutsideWriteRange: Int
        let uncapturedTailBytes: Int
        let recovery: Recovery
    }

    struct Step: Sendable {
        enum Write: Sendable {
            case macros
            case pages(command: UInt8, selection: UInt8)
            case keymap(KeymapBank)
        }

        let original: BackedUpRegion
        let selector: ReadSelector
        let write: Write
        let payload: Data
        let expected: Data

        init(original: BackedUpRegion, selector: ReadSelector, write: Write, payload: Data) throws {
            self.original = original
            self.selector = selector
            self.write = write
            self.payload = payload
            switch write {
            case .macros: expected = try MacroWritePlan.expectedBank(afterWriting: payload, over: original.bytes)
            case .pages: expected = FF13WriteReport.readbackAfterEraseAndWrite(payload)
            case .keymap: expected = KeymapStorage.programmed(payload)
            }
        }

        private var writableBytes: Int { selector.pages * KeymapWritePlan.pageBytes }
        var restorationPayload: Data { Data(original.bytes.prefix(writableBytes)) }
        var restored: Data {
            if case .keymap = write { return KeymapStorage.programmed(restorationPayload) }
            return original.bytes
        }

        func summary() -> Region {
            let pageBytes = KeymapWritePlan.pageBytes
            let sector = KeymapWritePlan.sectorBytes
            let erased = (payload.count + sector - 1) / sector * sector
            let uncaptured = selector == .macros ? 0 : erased - original.byteCount
            let known = original.bytes.dropFirst(writableBytes).count { $0 != 0xff }
            let recovery: Recovery
            if known != 0 { recovery = .nonErasedBytesOutsideWriteRange }
            else if uncaptured != 0 { recovery = .missingSectorTail }
            else { recovery = .verified }
            return Region(name: original.name, flashAddress: original.flashAddress, pagesToWrite: payload.count / pageBytes,
                eraseBytes: erased, readbackBytes: expected.count, expectedReadbackSHA256: SHA256.hash(data: expected).hex,
                knownNonErasedBytesOutsideWriteRange: known, uncapturedTailBytes: uncaptured, recovery: recovery)
        }

        func transferAndVerify(_ bytes: Data, expecting reference: Data, via channel: some MacroWriteChannel,
                               waitForIdle: () async throws -> Void) async throws {
            switch write {
            case .macros:
                try await MacroWriteTransaction.transfer(bytes, via: channel)
            case .pages(let command, let selection):
                for report in FF13WriteReport.pagedWrite(bytes, command: command, selection: selection) {
                    try await report.exchange(send: channel.sendMacroReport, get: channel.get)
                }
            case .keymap(let bank):
                for report in KeymapWritePlan.makeReports(for: bytes, bank: bank) {
                    try await report.exchange(send: channel.sendMacroReport, get: channel.get)
                }
            }
            if case .keymap = write {
                let checked = try KeymapStorage(await PagedRead.fetch(selector, via: channel)).bytes
                guard checked == reference else { throw QKError("写入后 \(original.name) 的字节与预期不一致") }
                return
            }
            let readPrefetch = selector != .macros
            let checked = try await PagedRead.fetch(selector, via: channel, includePrefetchedPage: readPrefetch)
            if readPrefetch { try await waitForIdle() }
            guard checked.bytes == reference else { throw QKError("写入后 \(original.name) 的字节与预期不一致") }
        }

        func matchesProgress(_ observed: Data) throws -> Bool {
            if observed == original.bytes || observed == expected { return true }
            switch write {
            case .pages, .keymap:
                return [expected, restored].contains {
                    FF13WriteReport.matchesErasedPagePrefix(observed, of: $0, writableBytes: writableBytes)
                }
            case .macros:
                for (bytes, start) in [(payload, original.bytes), (original.bytes, expected)] {
                    let pageBytes = KeymapWritePlan.pageBytes
                    for size in stride(from: pageBytes, to: bytes.count, by: pageBytes) {
                        if try MacroWritePlan.expectedBank(afterWriting: bytes.prefix(size), over: start) == observed { return true }
                    }
                }
                return false
            }
        }
    }

    let label: String
    let regions: [Region]
    let wholeSectorRecoveryVerified: Bool
    private let backup: ConfigurationBackup
    private let steps: [Step]
    private let verification: Verification

    init(label: String, backup: ConfigurationBackup, steps: [Step],
         verification: Verification = .wholeSectors) {
        self.label = label
        self.backup = backup
        self.steps = steps
        self.verification = verification
        regions = steps.map { $0.summary() }
        wholeSectorRecoveryVerified = regions.allSatisfy { $0.recovery == .verified }
    }

    @discardableResult
    func applyAndVerify(via channel: some MacroWriteChannel & Sendable,
                        waitForIdle: @escaping @Sendable () async throws -> Void,
                        beforeWriting: () async throws -> Void = {}) async throws -> ConfigurationBackup {
        try requireRecoveryCoverage()
        let initial = try await readSnapshot(via: channel, phase: .normal, waitForIdle: waitForIdle)
        try verifySnapshot(initial)
        try await beforeWriting()
        guard !steps.isEmpty else { return initial }
        var attempted: [Step] = []
        do {
            for step in steps {
                try Task.checkCancellation()
                attempted.append(step) // A settings selector can erase before its ACK arrives.
                try await step.transferAndVerify(step.payload, expecting: step.expected, via: channel, waitForIdle: waitForIdle)
            }
            let verified = try await readSnapshot(via: channel, phase: .normal, waitForIdle: waitForIdle)
            try verifySnapshot(verified, expected: Dictionary(uniqueKeysWithValues: steps.map { ($0.original.name, $0.expected) }))
            return verified
        } catch {
            guard !attempted.isEmpty else { throw error }
            let failure = error
            let touched = attempted
            let recovery = Task { try await restore(touched, via: channel, waitForIdle: waitForIdle) }
            do {
                try await recovery.value
            } catch {
                throw QKError("\(label)写入中止（\(failure)）。九区恢复未能确认（\(error)）")
            }
            let restored = verification == .usbLayout ? "已读回原键位和宏配置" : "九区已逐字节恢复至原备份"
            throw QKError("\(label)写入中止（\(failure)）。\(restored)")
        }
    }

    func restore(via channel: some MacroWriteChannel,
                 waitForIdle: @escaping @Sendable () async throws -> Void) async throws {
        try requireRecoveryCoverage()
        try await restore(steps, via: channel, waitForIdle: waitForIdle)
    }

    private func requireRecoveryCoverage() throws {
        if verification == .usbLayout {
            for step in steps {
                switch step.write {
                case .keymap: _ = try KeymapStorage(step.original.bytes)
                case .macros: _ = try backup.checkedMacroPrefetch()
                case .pages: throw QKError("布局事务只能写入键位层及宏区")
                }
            }
            return
        }
        guard wholeSectorRecoveryVerified else { throw QKError("\(label)涉及的配置扇区尚无法完整恢复") }
    }

    private enum SnapshotPhase { case normal, recovery }

    private func readSnapshot(via channel: some ReadChannel, phase: SnapshotPhase,
                              waitForIdle: @escaping @Sendable () async throws -> Void) async throws -> ConfigurationBackup {
        let isolate = verification == .wholeSectors || phase == .recovery
        if isolate { try await waitForIdle() }
        let observed: ConfigurationBackup
        if verification == .usbLayout {
            observed = try await ConfigurationBackup.readResolvingPrefetch(via: channel,
                settleLastPrefetch: phase == .normal, waitAfterPrefetch: waitForIdle, log: { _ in })
        } else {
            observed = try await ConfigurationBackup.read(via: channel, waitAfterPrefetch: waitForIdle)
        }
        if isolate { try await waitForIdle() }
        return observed
    }

    private func verifySnapshot(_ observed: ConfigurationBackup, expected: [String: Data] = [:]) throws {
        let originals = Dictionary(uniqueKeysWithValues: backup.regions.map { ($0.name, $0) })
        for region in observed.regions {
            let matched = expected[region.name].map { $0 == region.bytes } ?? (originals[region.name] == region)
            guard matched else { throw QKError("\(label)复核时 \(region.name) 与预期不一致") }
        }
    }

    private func restore(_ attempted: [Step], via channel: some MacroWriteChannel,
                         waitForIdle: @escaping @Sendable () async throws -> Void) async throws {
        let observed = try await readSnapshot(via: channel, phase: .recovery, waitForIdle: waitForIdle)
        let byName = Dictionary(uniqueKeysWithValues: attempted.map { ($0.original.name, $0) })
        let originals = Dictionary(uniqueKeysWithValues: backup.regions.map { ($0.name, $0) })
        var changed: [String: Data] = [:]
        for region in observed.regions where region != originals[region.name] {
            guard let step = byName[region.name], try step.matchesProgress(region.bytes) else {
                throw QKError("\(label)恢复拒绝未知的 \(region.name) 内容")
            }
            changed[region.name] = region.bytes
        }
        for step in attempted.reversed() where changed[step.original.name] != nil && changed[step.original.name] != step.restored {
            try await step.transferAndVerify(step.restorationPayload, expecting: step.restored,
                                             via: channel, waitForIdle: waitForIdle)
        }
        guard !changed.isEmpty else { return }
        let expected = Dictionary(uniqueKeysWithValues: attempted.compactMap { step in
            changed[step.original.name].map { _ in (step.original.name, step.restored) }
        })
        try verifySnapshot(try await readSnapshot(via: channel, phase: .recovery, waitForIdle: waitForIdle), expected: expected)
    }
}
