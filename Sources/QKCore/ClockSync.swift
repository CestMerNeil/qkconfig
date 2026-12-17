import Foundation

package struct ClockSyncDraft: Encodable, Sendable {
    let localDateTime: String
    let weekday: Int
    let showsClockAfterSync = true
    let reports: [FF13WriteReport]

    package static func prepare(localDateTime: String? = nil, uploadSlot: ScreenSlot? = nil) throws -> Self {
        if let localDateTime {
            let format = Self.format(in: .gmt)
            guard let date = format.date(from: localDateTime), format.string(from: date) == localDateTime else {
                throw QKError("时间需为 YYYY-MM-DDTHH:mm:ss")
            }
            return try Self(date: date, timeZone: .gmt, uploadSlot: uploadSlot)
        }
        return try Self(date: Date(), timeZone: .current, uploadSlot: uploadSlot)
    }

    init(date: Date, timeZone: TimeZone, uploadSlot: ScreenSlot? = nil) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let time = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
        guard let year = time.year, (2000...2099).contains(year), let month = time.month, let day = time.day,
              let hour = time.hour, let minute = time.minute, let second = time.second, let weekday = time.weekday else {
            throw QKError("原厂屏幕时钟的年份须在 2000 到 2099 之间")
        }
        localDateTime = Self.format(in: timeZone).string(from: date)
        self.weekday = weekday == 1 ? 7 : weekday - 1 // Match Qt's Monday = 1 convention.
        let stagedSlot = uploadSlot.map { UInt8($0.rawValue - 1) } ?? 0
        var payload = Data(count: 64)
        payload.replaceSubrange(0..<11, with: [
            uploadSlot == nil ? 2 : 0x5a, stagedSlot, 0x5a, UInt8(year - 2000), UInt8(month), UInt8(day),
            UInt8(hour), UInt8(minute), UInt8(second), 0, UInt8(self.weekday)
        ])
        payload.replaceSubrange(62..<64, with: [0xaa, 0x55])
        // The clock path returns a zero sum. No ordinary Flash page is sent here.
        reports = [.control(0x18), .control(0x28, pages: 1), .page(payload), .control(2)]
    }

    private static func format(in timeZone: TimeZone) -> DateFormatter {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = timeZone
        format.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return format
    }
}

package enum ScreenClockIntent: Equatable, Sendable {
    case syncOnly
    case syncAndApply(hours: UInt8, dateOrder: String)
}

package struct ScreenClockReceipt: Sendable {
    package let localDateTime: String
    package let displayFormats: DisplayFormats
    package let verifiedSettings: PagedRead
}

struct ScreenClockWrite: Sendable {
    private let clock: ClockSyncDraft
    private let original: PagedRead
    private let formatsWrite: SettingsPageWrite?

    init(clock: ClockSyncDraft, intent: ScreenClockIntent, expectedFormats: DisplayFormats, observed: PagedRead) throws {
        guard expectedFormats.isKnown, DisplayFormats(settingsPage: observed.bytes) == expectedFormats else {
            throw QKError("时钟格式未知或已变化，请重新读取键盘")
        }
        self.clock = clock
        original = observed
        switch intent {
        case .syncOnly:
            formatsWrite = nil
        case .syncAndApply(let hours, let dateOrder):
            guard let order = SettingsEditDraft.Edit.Keyboard.DateOrder(rawValue: dateOrder) else {
                throw QKError("无法识别日期顺序")
            }
            let requested = try SettingsEditDraft.editKeyboard(.init(clockHours: hours, dateOrder: order), over: observed.bytes)
            formatsWrite = requested == observed.bytes ? nil
                : try SettingsPageWrite(.screenFormats, observed: observed, replacement: requested)
        }
    }

    func apply(via channel: some ReadChannel & Sendable, device: USBInfo, recoveryDirectory: URL?,
               send: @escaping @Sendable (Data, Int) async throws -> Void,
               waitForIdle: @escaping @Sendable () async throws -> Void) async throws -> ScreenClockReceipt {
        var attemptedClockPage = false
        do {
            for report in clock.reports {
                if report.reportID == 0 { attemptedClockPage = true }
                try await report.exchange(send: send, get: channel.get)
            }
        } catch {
            guard attemptedClockPage else { throw error }
            throw QKError("校时命令未确认，请查看键盘上的时间（\(error)）")
        }

        do {
            let current = try await PagedRead.fetch(.generalSettings, via: channel)
            guard current.bytes == original.bytes, current.accumulator == original.accumulator else {
                throw QKError("校时期间通用设置已变化，请重新读取键盘")
            }
            let page: PagedRead
            if let formatsWrite {
                page = try await formatsWrite.apply(via: channel, device: device, recoveryDirectory: recoveryDirectory,
                                                    send: send, waitForIdle: waitForIdle)
            } else {
                page = current
            }
            guard let formats = DisplayFormats(settingsPage: page.bytes) else { throw QKError("时钟格式读回无效") }
            return ScreenClockReceipt(localDateTime: clock.localDateTime, displayFormats: formats, verifiedSettings: page)
        } catch {
            throw QKError("已发出校时，时钟格式未能确认（\(error)）")
        }
    }
}
