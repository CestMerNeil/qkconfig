import Foundation

/// Configuration read in one verified FF13 session, with optional layout notification recovery.
package struct WiredConfiguration: Encodable, Sendable {
    package let device: USBInfo
    package let firmware: FirmwareHeader
    package let layers: [KeymapLayer]
    package let macros: MacroSummary
    package let savedPages: SavedStatusPages
    package let boardHostLayout: HostLayout?
    package let savedWindowsKeyLock: Bool?
    package let savedMacGraveSwap: Bool?
    let macroBankData: Data

    package func keyboardTestCode(for key: PhysicalKeyLayout.Key) -> UInt8? {
        guard let code = key.assignments.first(where: { $0.layer == 0 })?.code,
              let stock = StockWiredFirmware(rawValue: device.bcdDevice) else { return nil }
        let macEffect = KeymapHostEffect(scan: key.scan, code: code, layout: .mac, firmware: stock)
        guard let boardHostLayout else {
            return macEffect.map { $0.codeWhenUnlocked != code } == true || code == 0x35 || code == 0x64 ? nil : code
        }
        if boardHostLayout == .windows, savedWindowsKeyLock == true,
           macEffect?.suppressedWhenLocked == true { return nil }
        if boardHostLayout == .mac, stock == .ansi116 {
            if code == 0x35 || code == 0x64 {
                guard let savedMacGraveSwap else { return nil }
                if savedMacGraveSwap { return code == 0x35 ? 0x64 : 0x35 }
            }
        }
        return boardHostLayout == .mac ? macEffect?.codeWhenUnlocked ?? code : code
    }

    enum CodingKeys: String, CodingKey {
        case device, firmware, layers, macros, savedPages, boardHostLayout, savedWindowsKeyLock, savedMacGraveSwap
    }

    func replacingLayer(_ layer: KeymapLayer) -> Self {
        replacing(layers: layers.map { $0.selector == layer.selector ? layer : $0 }, macros: macros, macroBank: macroBankData)
    }

    func replacingMacros(_ macroBank: Data) throws -> Self {
        try replacing(layers: layers, macros: MacroSummary(macroBank, includeRecords: true), macroBank: macroBank)
    }

    func replacingKeymapsAndMacros(from verified: ConfigurationBackup) throws -> Self {
        let layers = try KeymapBank.allCases.map { try verified.keymapLayer($0).layer }
        let macroBank = try verified.checkedMacroPrefetch().bytes
        return try replacing(layers: layers, macros: MacroSummary(macroBank, includeRecords: true), macroBank: macroBank)
    }

    package func replacingGeneralSettings(_ settings: PagedRead) -> Self {
        let pages = SavedStatusPages(lighting: savedPages.lightingSnapshot, settings: settings)
        return replacing(layers: layers, macros: macros, macroBank: macroBankData, pages: pages)
    }

    private func replacing(layers: [KeymapLayer], macros: MacroSummary, macroBank: Data,
                           pages: SavedStatusPages? = nil) -> Self {
        Self(device: device, firmware: firmware,
             layers: layers,
             macros: macros, savedPages: pages ?? savedPages, boardHostLayout: boardHostLayout,
             savedWindowsKeyLock: savedWindowsKeyLock, savedMacGraveSwap: savedMacGraveSwap,
             macroBankData: macroBank)
    }

    static func read(device: USBInfo, via channel: some ReadChannel,
                     reportedHostLayout: (PagedRead) async throws -> HostLayout?, log: (String) -> Void) async throws -> Self {
        guard let stock = StockWiredFirmware(rawValue: device.bcdDevice) else { throw QKError("未知的原版 QK65V2 固件版本") }
        let layers = try await KeymapProtocol.readAll(via: channel, firmware: stock, log: log)
        let (savedPages, settings) = try await SavedStatusPages.read(via: channel)
        let macroBank = try await PagedRead.fetch(.macros, via: channel)
        let macros = try MacroSummary(macroBank.bytes, includeRecords: true)

        // The firmware-header selector has different prefetch behavior. Close this session after it.
        let header = try await PagedRead.fetch(.firmwareHeader, via: channel)
        let firmware = try FirmwareHeader(header, expected: device)
        let layout = try await reportedHostLayout(settings)
        try Task.checkCancellation()
        let host = KeymapHostObservation(layout: layout, settingsPage: settings.bytes, firmware: stock)
        return Self(device: device, firmware: firmware, layers: layers, macros: macros, savedPages: savedPages,
                    boardHostLayout: layout, savedWindowsKeyLock: host.savedWindowsKeyLock,
                    savedMacGraveSwap: host.savedMacGraveSwap, macroBankData: macroBank.bytes)
    }
}
