import Foundation

struct SettingsPageWrite: Sendable {
    enum Target: String, Codable, Sendable {
        case lighting
        case screenFormats
        case keyboardSettings

        var region: (name: String, address: UInt32, selector: ReadSelector, command: UInt8) {
            switch self {
            case .lighting: ("lightingProfile", 0x9800, .lightingProfile, 0x13)
            case .screenFormats, .keyboardSettings: ("generalSettings", 0x9000, .generalSettings, 0x17)
            }
        }

        var selection: UInt8 { self == .keyboardSettings ? 1 : 0 }
    }

    private let target: Target
    private let step: ConfigurationWriteTransaction.Step

    init(_ target: Target, observed: PagedRead, replacement: Data) throws {
        let region = target.region
        let original = try Self.capture(observed, target: target)
        guard replacement.count == 64 else { throw QKError("设置写入需要一页 64 字节数据") }
        self.target = target
        step = try .init(original: original, selector: region.selector,
                         write: .pages(command: region.command, selection: target.selection), payload: replacement)
    }

    func apply(via channel: some ReadChannel & Sendable, device: USBInfo?, recoveryDirectory: URL? = nil,
               send: @escaping @Sendable (Data, Int) async throws -> Void,
               waitForIdle: @escaping @Sendable () async throws -> Void) async throws -> PagedRead {
        if step.payload == step.restorationPayload {
            return PagedRead(bytes: step.payload, accumulator: step.original.endAccumulator)
        }
        try Task.checkCancellation()
        let record: URL?
        if target == .lighting {
            record = nil
        } else {
            guard let device else { throw QKError("通用设置页记录缺少设备信息") }
            let settings = WriteRecoveryRecord.GeneralSettings(device: device, change: target,
                original: .init(step.restorationPayload), target: .init(step.payload))
            record = try WriteRecoveryRecord.save(settings, in: recoveryDirectory)
        }
        // Only 0413 and later can have changed the lighting sector.
        let reports = try await prepare(step.payload, via: channel, send: send)
        let result: Result<PagedRead, QKError>
        do {
            result = .success(try await transfer(reports, expecting: step.expected, via: channel, send: send))
        } catch {
            let failure = error
            let recovery = Task {
                try await waitForIdle()
                let original = step.original.bytes
                let observed = try Self.capture(await PagedRead.fetch(target.region.selector, via: channel), target: target)
                if observed.bytes == original { return }
                guard try step.matchesProgress(observed.bytes) else {
                    throw QKError("当前设置与原值、目标值及已知中断状态均不一致")
                }
                let restore = try await prepare(step.restorationPayload, via: channel, send: send)
                _ = try await transfer(restore, expecting: original, via: channel, send: send)
            }
            do {
                try await recovery.value
            } catch {
                throw QKError("设置写入中止（\(failure)），无法确认恢复（\(error)）。请重新读取键盘")
            }
            result = .failure(QKError("设置写入中止（\(failure)），已读回原设置"))
        }
        if let record { try FileManager.default.removeItem(at: record) }
        return try result.get()
    }

    private static func capture(_ page: PagedRead, target: Target) throws -> BackedUpRegion {
        // The maximum sum proves that the extra page is all FF without leaving a pending GET.
        guard page.bytes.count == 64, PagedRead.prefetchedFill(accumulator: page.accumulator, for: page.bytes) == 0xff else {
            throw QKError("设置区的下一页含有无法随此操作恢复的数据")
        }
        let full = PagedRead(bytes: FF13WriteReport.readbackAfterEraseAndWrite(page.bytes), accumulator: page.accumulator)
        return BackedUpRegion(name: target.region.name, flashAddress: target.region.address, page: full)
    }

    private func prepare(_ page: Data, via channel: some ReadChannel,
                         send: (Data, Int) async throws -> Void) async throws -> ArraySlice<FF13WriteReport> {
        var reports = FF13WriteReport.pagedWrite(page, command: target.region.command, selection: target.selection)[...]
        if target == .lighting {
            try await reports.removeFirst().prepareLighting(send: send, get: channel.get)
        }
        return reports
    }

    private func transfer(_ reports: ArraySlice<FF13WriteReport>, expecting expected: Data, via channel: some ReadChannel,
                          send: (Data, Int) async throws -> Void) async throws -> PagedRead {
        for report in reports {
            try await report.exchange(send: send, get: channel.get)
        }
        let checked = try await PagedRead.fetch(target.region.selector, via: channel,
                                                expectedLightingPage: target == .lighting ? Data(expected.prefix(64)) : nil)
        guard try Self.capture(checked, target: target).bytes == expected else { throw QKError("设置读回与写入值不一致") }
        return checked
    }
}
