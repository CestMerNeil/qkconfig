import Foundation
import Testing
@testable import QKCore

@Test(arguments: StockWiredFirmware.allCases)
func liveSessionRestrictsWritesByOperationAndFirmware(_ firmware: StockWiredFirmware) {
    #expect(FF13Access.lightingWrite.permits(firmware) == (firmware == .ansi116))
    #expect(FF13Access.layoutWrite.permits(firmware) == (firmware == .ansi116))
    #expect(FF13Access.keyboardSettingsWrite.permits(firmware) == (firmware == .ansi116))
    #expect(FF13Access.keymapWrite.permits(firmware) == (firmware == .ansi116))
    #expect(FF13Access.configurationRead.permits(firmware))
    #expect(FF13Access.macroWrite.permits(firmware) == (firmware == .ansi116))
    #expect(FF13Access.screenUpload.permits(firmware) == (firmware == .ansi116))
    #expect(FF13Access.screenClock.permits(firmware) == (firmware == .ansi116))
}

@Test func liveRestrictionsAreAppliedBeforeOpeningHID() async throws {
    #expect(throws: QKError.self) {
        try HIDTransport.verifiedBoardDescriptors([], access: .layoutWrite, log: { _ in })
    }
    // Invalid data ensures a regression cannot connect to a board under test.
    do {
        _ = try await HIDTransport.testLightingBrightness(location: nil, backupData: Data(),
                                                         targetBrightness: 4, log: { _ in })
        Issue.record("Unexpectedly accepted a live brightness experiment")
    } catch {
        #expect(String(describing: error).contains("完整扇区"))
    }
}

@Test func clockRejectsStaleOrUnknownFormatsBeforeSync() throws {
    let clock = try ClockSyncDraft.prepare(localDateTime: "2028-02-29T23:58:59")
    var page = Data(count: 64)
    page.replaceSubrange(62..<64, with: [0xaa, 0x55])
    let current = DisplayFormats(timeCode: 0, dateCode: 0)
    let observed = PagedRead(bytes: page, accumulator: PagedRead.byteSum(page) + 64 * 255)
    let edit = ScreenClockIntent.syncAndApply(hours: 12, dateOrder: "day/month")
    for intent in [ScreenClockIntent.syncOnly, edit] {
        #expect(throws: QKError.self) {
            try ScreenClockWrite(clock: clock, intent: intent, expectedFormats: .init(timeCode: 1, dateCode: 0), observed: observed)
        }
        var unknown = page
        unknown[10] = 7
        #expect(throws: QKError.self) {
            try ScreenClockWrite(clock: clock, intent: intent, expectedFormats: .init(timeCode: 0, dateCode: 7),
                                 observed: .init(bytes: unknown, accumulator: PagedRead.byteSum(unknown) + 64 * 255))
        }
    }
    for invalid in [ScreenClockIntent.syncAndApply(hours: 13, dateOrder: "day/month"),
                    .syncAndApply(hours: 12, dateOrder: "year/month")] {
        #expect(throws: QKError.self) {
            try ScreenClockWrite(clock: clock, intent: invalid, expectedFormats: current, observed: observed)
        }
    }
}
