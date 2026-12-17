import Foundation
import Testing
@testable import QKCore

private let settingsMarker: [UInt8] = [0xaa, 0x55]

private func settingsBackup(general: Data, lighting: Data = Data(count: 64)) -> ConfigurationBackup {
    ConfigurationBackup(formatVersion: 2, product: "QK65V2", usbRelease: 0x0116,
        descriptorFingerprint: HIDTransport.ansi116DescriptorFingerprint, complete: false, regions: [
            .init(name: "generalSettings", flashAddress: 0x9000, page: .init(bytes: general, accumulator: PagedRead.byteSum(general))),
            .init(name: "lightingProfile", flashAddress: 0x9800, page: .init(bytes: lighting, accumulator: PagedRead.byteSum(lighting)))
        ])
}

@Test func settingsDraftRetainsUneditedFormatLockAndOtherBytes() throws {
    var marked = Data(count: 64)
    marked[0] = 1
    marked[4] = 1
    marked[6] = 2
    marked[8] = 3
    marked[9] = 1
    marked[10] = 1
    marked[12] = 1 // Preserve the stock Mac punctuation setting during unrelated edits.
    marked[28] = 0x36
    marked.replaceSubrange(62..<64, with: settingsMarker)
    let backup = settingsBackup(general: marked)
    let debounce = try SettingsEditDraft.prepare(backup: backup, edit: .init(keyboard: .init(debounce: 4), lighting: nil))
    let page = try #require(debounce.pages.first)
    #expect(page.changedOffsets == [8] && page.flashAddress == 0x9000)
    #expect(page.reports.map(\.reportID) == [4, 4, 0, 4])
    #expect(page.reports[1].bytes.prefix(9) == Data([4, 0x17, 1, 0, 0, 0, 0, 0, 1]))
    marked[8] = 4
    #expect(page.reports[2].bytes == marked)

    let format = try SettingsEditDraft.prepare(backup: backup, edit: .init(keyboard: .init(clockHours: 24), lighting: nil))
    let formats = try #require(format.pages.first)
    #expect(formats.changedOffsets == [9] && formats.reports[1].bytes[2] == 0)
    #expect(formats.reports[2].bytes[12] == 1)
    let noChange = try SettingsEditDraft.prepare(backup: backup, edit: .init(keyboard: .init(debounce: 3), lighting: nil))
    #expect(noChange.pages[0].reports.isEmpty)
    #expect(throws: QKError.self) {
        try SettingsEditDraft.prepare(backup: backup, edit: .init(keyboard: .init(sleepMinutes: 4), lighting: nil))
    }
}

@Test func lightingDraftKeepsAZeroModeByteInTheUnnumberedDataAndValidatesControls() throws {
    var old = Data(count: 64)
    old[0] = 1
    old[3] = 0xff
    old[9] = 5
    old[10] = 3
    old[30] = 0x6d
    old.replaceSubrange(14..<16, with: settingsMarker)
    let backup = settingsBackup(general: Data(count: 64), lighting: old)
    let off = try SettingsEditDraft.prepare(backup: backup, edit: .init(keyboard: nil, lighting: .init(mode: 0)))
    let payload = off.pages[0].reports[2]
    #expect(payload.reportID == 0 && payload.bytes.count == 64 && payload.bytes[0] == 0)
    #expect(payload.bytes.dropFirst() == old.dropFirst() && off.pages[0].changedOffsets == [0])
    let custom = try SettingsEditDraft.prepare(backup: backup,
        edit: .init(keyboard: nil, lighting: .init(rgb: "#17436a", colorful: true, speed: 2)))
    #expect(custom.pages[0].reports[2].bytes.prefix(4) == Data([1, 0x17, 0x43, 0x6a]))
    #expect(throws: QKError.self) {
        try SettingsEditDraft.prepare(backup: backup, edit: .init(keyboard: nil, lighting: .init(mode: 3, rgb: "000000")))
    }
    #expect(throws: QKError.self) {
        try SettingsEditDraft.prepare(backup: backup, edit: .init(keyboard: nil, lighting: .init(brightness: 6)))
    }
}

@Test func clockDraftUsesLocalGregorianFieldsAndTheStockWeekdayNumbering() throws {
    let leap = try ClockSyncDraft.prepare(localDateTime: "2028-02-29T23:58:59")
    #expect(leap.weekday == 2 && leap.showsClockAfterSync)
    #expect(leap.reports.map(\.reportID) == [4, 4, 0, 4])
    #expect(leap.reports[2].bytes.prefix(11) == Data([2, 0, 0x5a, 28, 2, 29, 23, 58, 59, 0, 2]))
    #expect(leap.reports[2].bytes.suffix(2) == Data(settingsMarker))
    #expect(leap.reports[3].expectedAck?[4..<8] == Data(count: 4))
    let sunday = try ClockSyncDraft.prepare(localDateTime: "2028-02-27T01:02:03")
    #expect(sunday.weekday == 7 && sunday.reports[2].bytes[10] == 7)
    #expect(throws: QKError.self) { try ClockSyncDraft.prepare(localDateTime: "2027-02-29T23:58:59") }
    #expect(throws: QKError.self) { try ClockSyncDraft.prepare(localDateTime: "2100-01-01T00:00:00") }
}
