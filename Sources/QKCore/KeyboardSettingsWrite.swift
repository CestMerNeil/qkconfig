import CryptoKit
import Foundation

package struct KeyboardSettingsEdit: Encodable, Sendable {
    package static let sleepMinutes = [1, 2, 5, 10]
    package static let debounceLevels: ClosedRange<UInt8> = 1...5

    let sleepMinutes: Int?
    let debounce: UInt8?

    package init(sleepMinutes: Int?, debounce: UInt8?) {
        self.sleepMinutes = sleepMinutes
        self.debounce = debounce
    }

    fileprivate var request: SettingsEditDraft.Edit.Keyboard {
        .init(sleepMinutes: sleepMinutes, debounce: debounce)
    }

    package func changes(_ pages: SavedStatusPages) -> Bool {
        if let sleepMinutes, pages.storedWirelessSleep?.idleTimeoutMinutes != sleepMinutes { return true }
        if let debounce, pages.storedDebounce?.code != debounce { return true }
        return false
    }

    func apply(to configuration: WiredConfiguration, via channel: some ReadChannel & Sendable,
               recoveryDirectory: URL?,
               send: @escaping @Sendable (Data, Int) async throws -> Void,
               waitForIdle: @escaping @Sendable () async throws -> Void) async throws -> WiredConfiguration {
        guard HIDTransport.supportsKeyboardSettingsWrite(configuration) else {
            throw QKError("无法识别原始无线休眠或消抖设置")
        }
        let observed = try await PagedRead.fetch(.generalSettings, via: channel)
        try configuration.savedPages.settingsPage.verifyCurrentSettings(observed)
        let page = try SettingsEditDraft.editKeyboard(request, over: observed.bytes)
        let write = try SettingsPageWrite(.keyboardSettings, observed: observed, replacement: page)
        let checked = try await write.apply(via: channel, device: configuration.device, recoveryDirectory: recoveryDirectory,
                                            send: send, waitForIdle: waitForIdle)
        return configuration.replacingGeneralSettings(checked)
    }
}
