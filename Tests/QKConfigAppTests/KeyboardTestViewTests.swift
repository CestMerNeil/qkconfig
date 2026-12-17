import Testing
import QKCore
@testable import QKConfigApp

@MainActor @Test func keyboardTestHasEveryStockIndicatorExactlyOnce() {
    guard #available(macOS 26, *) else { return }
    let codes = KeyboardTestView.rows.flatMap { $0 }.filter { $0 != 0 }
    #expect(codes.count == 111)
    #expect(codes.sorted() == KeyboardTestSession.keyCodes)
}

@Test func ordinaryKeySelectionsWriteImmediatelyAndSensitiveChangesRequireConfirmation() {
    #expect(KeymapSelection(current: 0x04, selected: 0x04) == .unchanged)
    #expect(KeymapSelection(current: 0x04, selected: 0x05) == .write)
    #expect(KeymapSelection(current: 0x4a, selected: 0xb9) == .write)
    #expect(KeymapSelection(current: 0x04, selected: 0) == .confirm)
    #expect(KeymapSelection(current: 0x04, selected: 0xf8) == .confirm)
    #expect(KeymapSelection(current: 0xe6, selected: 0x04) == .confirm)
    #expect(KeymapSelection(current: 0xf0, selected: 0x04) == .confirm)
}
