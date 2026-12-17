import Foundation

package struct MacroSaveResult: Encodable {
    let editedSlots: [UInt8]?
    let previousMacroSHA256: String
    let verifiedMacroSHA256: String
    let writtenPages: Int
    let verifiedOtherRegions: Int
}

// Bind writes and recovery to the same snapshot checked against the device in an exclusive session.
struct MacroDeviceBank {
    let backup: ConfigurationBackup
    let original: BackedUpRegion

    init(backupData: Data) throws {
        try self.init(backup: ConfigurationBackup.validated(backupData))
    }

    init(backup: ConfigurationBackup) throws {
        guard backup.formatVersion == 2 else { throw QKError("宏写入需要 backup read 生成的版本 2 九区备份") }
        self.backup = backup
        original = try backup.checkedMacroPrefetch()
    }

    func verifyBaseline(via channel: some MacroWriteChannel) async throws -> BackedUpRegion {
        let before = try await capture(via: channel)
        guard before == original else { throw QKError("当前宏区与提供的备份不一致") }
        return before
    }

    func replace(_ payload: Data, restoreAfter: Bool = false, via channel: some MacroWriteChannel & Sendable,
                 waitForIdle: @escaping @Sendable () async throws -> Void) async throws -> (saved: BackedUpRegion, restored: BackedUpRegion?) {
        let before = try await verifyBaseline(via: channel)
        if payload.isEmpty { return (before, restoreAfter ? before : nil) }
        let step = try ConfigurationWriteTransaction.Step(original: before, selector: .macros, write: .macros, payload: payload)
        let expected = step.expected
        if expected == before.bytes { return (before, restoreAfter ? before : nil) }

        var attempted = false
        do {
            try await MacroWriteTransaction.transfer(payload, via: channel) { attempted = true }
            let saved = try await capture(via: channel)
            guard saved.bytes == expected else { throw QKError("宏区的逐字节读回与预计不符") }
            try Task.checkCancellation()
            if restoreAfter { return (saved, try await recover(from: saved, via: channel)) }
            return (saved, nil)
        } catch {
            guard attempted else { throw error }
            let failure = error
            // Wait for recovery before the caller closes the exclusive session. An
            // unstructured task lets the watchdog wait and I/O run after cancellation.
            let recovery = Task {
                try await waitForIdle()
                let partial = try await capture(via: channel, compareOtherRegions: false)
                guard try step.matchesProgress(partial.bytes) else { throw QKError("宏区状态超出可核对的写入范围") }
                _ = try await recover(from: partial, via: channel, compareOtherRegions: false)
            }
            do {
                try await recovery.value
            } catch {
                throw QKError("宏写入中止（\(failure)）。自动恢复未能确认（\(error)），请保留原备份并使用 macro restore")
            }
            throw QKError("宏写入中止（\(failure)）。宏区已逐字节恢复至原备份")
        }
    }

    func restore(via channel: some MacroWriteChannel) async throws -> (before: BackedUpRegion, after: BackedUpRegion) {
        let before = try await capture(via: channel)
        return (before, try await recover(from: before, via: channel))
    }

    private func capture(via channel: some MacroWriteChannel, compareOtherRegions: Bool = true) async throws -> BackedUpRegion {
        let snapshot = try await ConfigurationBackup.read(via: channel)
        if compareOtherRegions {
            let otherRegions = snapshot.regions.filter { $0.name != "macros" }
            guard otherRegions.count == backup.regions.count - 1,
                  otherRegions.allSatisfy({ backup.regions.contains($0) }) else {
                throw QKError("宏区之外的八个可读区与备份不一致")
            }
        }
        return try snapshot.checkedMacroPrefetch()
    }

    private func recover(from current: BackedUpRegion, via channel: some MacroWriteChannel,
                         compareOtherRegions: Bool = true) async throws -> BackedUpRegion {
        if current.bytes == original.bytes { return current }
        try await MacroWriteTransaction.transfer(original.bytes, via: channel)
        let after = try await capture(via: channel, compareOtherRegions: compareOtherRegions)
        guard after.bytes == original.bytes else { throw QKError("恢复后的宏区与原备份不一致") }
        return after
    }
}
