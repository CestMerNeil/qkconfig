import CoreFoundation
import CryptoKit
import Foundation

struct PageEvidence: Encodable {
    let sha256: String
    let endAccumulator: UInt32
    let allZero: Bool
    let hostFormatMarkerHex: String

    func verifyCurrentSettings(_ observed: PagedRead) throws {
        guard SHA256.hash(data: observed.bytes).hex == sha256, observed.accumulator == endAccumulator else {
            throw QKError("通用设置已变化，请重新读取键盘")
        }
    }

    init(_ page: PagedRead, markerOffset: Int) {
        sha256 = SHA256.hash(data: page.bytes).hex
        endAccumulator = page.accumulator
        allZero = page.bytes.allSatisfy { $0 == 0 }
        let start = page.bytes.startIndex + markerOffset
        hostFormatMarkerHex = page.bytes[start..<(start + 2)].hex
    }
}

package struct LightingProfile: Encodable, Sendable {
    package enum Field: String, Encodable {
        case brightness, speed, color
    }

    // The six stock QK65V2 presets and the controls exposed by QK Config for each.
    package static let modes: [UInt8: (name: String, fields: [Field])] = [
        0: ("关闭", []),
        1: ("波纹", [.brightness, .speed, .color]),
        2: ("呼吸", [.brightness, .speed, .color]),
        3: ("循环", [.brightness, .speed]),
        4: ("常亮", [.brightness, .color]),
        5: ("延伸", [.brightness, .speed, .color])
    ]

    package let modeCode: UInt8
    package let modeName: String?
    package let configurableFields: [Field]?
    package let rgb: [UInt8]
    package let colorfulCode: UInt8
    package let brightnessCode: UInt8
    package let speedCode: UInt8
    let directionCode: UInt8

    init(modeCode: UInt8, rgb: [UInt8], colorfulCode: UInt8,
         brightnessCode: UInt8, speedCode: UInt8, directionCode: UInt8) {
        self.modeCode = modeCode
        let mode = Self.modes[modeCode]
        modeName = mode?.name
        configurableFields = mode?.fields
        self.rgb = rgb
        self.colorfulCode = colorfulCode
        self.brightnessCode = brightnessCode
        self.speedCode = speedCode
        self.directionCode = directionCode
    }

    init?(page: Data) {
        let bytes = Array(page)
        guard bytes.count == 64, bytes[14] == 0xaa, bytes[15] == 0x55 else { return nil }
        self.init(modeCode: bytes[0], rgb: Array(bytes[1...3]), colorfulCode: bytes[8],
                  brightnessCode: bytes[9], speedCode: bytes[10], directionCode: bytes[11])
    }
}

package struct LightingReadback: Sendable {
    package let profile: LightingProfile
    let page: PagedRead
    let pageSHA256: String

    init?(_ page: PagedRead) {
        guard let profile = LightingProfile(page: page.bytes) else { return nil }
        self.profile = profile
        self.page = page
        pageSHA256 = SHA256.hash(data: page.bytes).hex
    }
}

struct IndexedLightColor: Encodable, Equatable {
    let index: Int
    let channels: [UInt8]
}

package struct KeyLightingReadback: Encodable {
    let page: PageEvidence
    let storedColors: [IndexedLightColor]?

    init(_ payload: PagedRead) throws {
        let data = payload.bytes
        guard data.count == 576 else { throw QKError("逐键灯光区应为 576 字节") }
        page = PageEvidence(payload, markerOffset: 574)
        // The Windows writer uses nonzero indexes and places AA55 in the last two bytes.
        // Exclude the final record, which overlaps that marker.
        if page.hostFormatMarkerHex == "aa55" {
            storedColors = (1..<143).compactMap { index in
                let offset = data.startIndex + 4 * index
                guard data[offset] == UInt8(index) else { return nil }
                return IndexedLightColor(index: index, channels: Array(data[(offset + 1)..<(offset + 4)]))
            }
        } else {
            storedColors = nil
        }
    }
}

package struct MatrixLightingReadback: Encodable {
    let source = "keyLightingRAM"
    let sha256: String
    let endAccumulator: UInt32
    let colors: [IndexedLightColor]
    let nonzeroPositions: Int

    init(_ read: PagedRead) {
        let data = read.bytes
        sha256 = SHA256.hash(data: data).hex
        endAccumulator = read.accumulator
        colors = stride(from: data.startIndex, to: data.endIndex, by: 4).map { offset in
            IndexedLightColor(index: Int(data[offset]), channels: Array(data[(offset + 1)..<(offset + 4)]))
        }
        nonzeroPositions = colors.count { color in color.channels.contains { $0 != 0 } }
    }
}

package struct DisplayFormats: Encodable, Equatable, Sendable {
    let timeCode: UInt8
    let dateCode: UInt8
    package let timeFormat: String?
    package let dateOrder: String?
    package var isKnown: Bool { timeFormat != nil && dateOrder != nil }

    init(timeCode: UInt8, dateCode: UInt8) {
        self.timeCode = timeCode
        self.dateCode = dateCode
        timeFormat = [0: "24-hour", 1: "12-hour"][timeCode]
        dateOrder = [0: "month/day", 1: "day/month"][dateCode]
    }

    init?(settingsPage: Data) {
        let bytes = Array(settingsPage)
        guard bytes.count == 64, bytes[62] == 0xaa, bytes[63] == 0x55 else { return nil }
        self.init(timeCode: bytes[9], dateCode: bytes[10])
    }
}

package struct WirelessSleepSetting: Encodable {
    package let code: UInt8
    package let idleTimeoutSeconds: Int?
    package var idleTimeoutMinutes: Int? { idleTimeoutSeconds.map { $0 / 60 } }

    init(code: UInt8) {
        self.code = code
        idleTimeoutSeconds = [0: 60, 1: 120, 2: 300, 3: 600][code]
    }
}

package struct DebounceSetting: Encodable {
    package let code: UInt8
    let requiredStableScans: Int?

    init(code: UInt8) {
        self.code = code
        requiredStableScans = [1: 3, 2: 5, 3: 10, 4: 20, 5: 30][code]
    }
}

package struct SavedStatusPages: Encodable {
    let lightingPage: PageEvidence
    let settingsPage: PageEvidence
    package let storedLightingProfile: LightingProfile?
    package let storedDisplayFormats: DisplayFormats?
    package let storedWirelessSleep: WirelessSleepSetting?
    package let storedDebounce: DebounceSetting?

    let lightingSnapshot: PagedRead
    package var lightingReadback: LightingReadback? { LightingReadback(lightingSnapshot) }

    enum CodingKeys: String, CodingKey {
        case lightingPage, settingsPage, storedLightingProfile, storedDisplayFormats, storedWirelessSleep, storedDebounce
    }

    init(lighting: PagedRead, settings: PagedRead) {
        lightingSnapshot = lighting
        lightingPage = PageEvidence(lighting, markerOffset: 14)
        storedLightingProfile = LightingProfile(page: lighting.bytes)
        settingsPage = PageEvidence(settings, markerOffset: 62)
        if settingsPage.hostFormatMarkerHex == "aa55" {
            let general = settings.bytes
            let start = general.startIndex
            storedWirelessSleep = WirelessSleepSetting(code: general[start + 6])
            storedDebounce = DebounceSetting(code: general[start + 8])
            storedDisplayFormats = DisplayFormats(settingsPage: general)
        } else {
            storedWirelessSleep = nil
            storedDebounce = nil
            storedDisplayFormats = nil
        }
    }

    static func read(via channel: some ReadChannel) async throws -> (pages: Self, generalSettings: PagedRead) {
        let lighting = try await PagedRead.fetch(.lightingProfile, via: channel)
        let settings = try await PagedRead.fetch(.generalSettings, via: channel)
        return (Self(lighting: lighting, settings: settings), settings)
    }
}

package struct BatteryObservation: Encodable, Equatable, Sendable {
    package let percent: Int?
    let observation: String
    let interfacesInspected: [Int]
    let property = "IOHIDDevice.BatteryPercent"

    static func integerValue(_ raw: Any) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue) else { return nil }
        return number.intValue
    }

    init(observed: [Int], interfaces: [Int]) {
        interfacesInspected = interfaces
        let distinct = Set(observed)
        if !interfaces.isEmpty, distinct.count == 1, let value = distinct.first, (0...100).contains(value) {
            percent = value
            observation = "publishedByUSBHIDService"
        } else {
            percent = nil
            if interfaces.isEmpty { observation = "noMatchingUSBDevice" }
            else if distinct.isEmpty { observation = "notPublishedByUSBHIDServices" }
            else { observation = "invalidOrConflictingUSBProperties" }
        }
    }
}

package enum HostLayout: String, Encodable, Sendable {
    case windows
    case mac

    init?(report: UnsafeBufferPointer<UInt8>) {
        guard report.count == 64, report[0] == 0x05, report[1] == 0xb1, report[2] == 0xa6 else { return nil }
        switch report[3] {
        case 0: self = .windows
        case 1: self = .mac
        default: return nil
        }
    }
}

enum HostLayoutRecovery {
    static func observe(initial: HostLayout?, settings: PagedRead, log: (String) -> Void,
                        retry: () async throws -> (settings: PagedRead, layout: HostLayout?)) async throws -> HostLayout? {
        try Task.checkCancellation()
        if let initial { return initial }
        log("FF13 layout notification missing; reopening for one settings read")
        do {
            let observation = try await retry()
            try Task.checkCancellation()
            guard observation.settings.bytes == settings.bytes,
                  observation.settings.accumulator == settings.accumulator else {
                log("FF13 layout retry ignored because the settings readback changed")
                return nil
            }
            guard let layout = observation.layout else {
                log("FF13 layout notification still missing after reopening")
                return nil
            }
            log("FF13 layout retry confirmed notification=\(layout.rawValue)")
            return layout
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            log("FF13 layout retry failed: \(error)")
            return nil
        }
    }
}

package struct BoardStatus: Encodable {
    let usbHIDInterfaces: [Int]
    let bluetoothOnThisMac: HostBluetooth
    let bluetoothServicesOnThisMac: ConnectedBluetoothServices?
    let bluetoothLinkOnThisMac: HostBluetoothLink
    let attachedReceivers: [USBInfo]
    let boardInputMode: String
    let modeEvidence: String
    let wiredQueryError: String?
    let boardHostLayout: HostLayout?
    let boardBluetoothSlot = "unknown"
    let boardBluetoothLink = "unknown"
    let receiverLink = "unknown"
    let liveStripState = "unknown"
    let liveScreenPowerAndSlide = "unknown"
    let battery: BatteryObservation
    let savedPages: SavedStatusPages?

    package init(interfaces: [Interface], bluetooth: HostBluetooth, battery: BatteryObservation,
                 pages: SavedStatusPages?, attachedReceivers: [USBInfo] = [], hostLayout: HostLayout? = nil,
                 wiredQueryError: String? = nil, bluetoothServices: ConnectedBluetoothServices? = nil) {
        usbHIDInterfaces = interfaces.map(\.number)
        bluetoothOnThisMac = bluetooth
        bluetoothServicesOnThisMac = bluetoothServices
        bluetoothLinkOnThisMac = HostBluetoothLink(paired: bluetooth, gatt: bluetoothServices)
        self.attachedReceivers = attachedReceivers
        boardHostLayout = hostLayout
        self.battery = battery
        savedPages = pages
        self.wiredQueryError = wiredQueryError
        boardInputMode = pages == nil ? "unknown" : "wired"
        if pages != nil {
            switch interfaces.compactMap(\.stockWiredFirmware).first {
            case .ansi115: modeEvidence = "inferredFromAcknowledgedANSI115WiredDispatcher"
            case .ansi116: modeEvidence = "inferredFromAcknowledgedANSI116WiredDispatcher"
            case .iso125: modeEvidence = "inferredFromAcknowledgedISO125WiredDispatcher"
            case nil: modeEvidence = "inferredFromAcknowledgedWiredDispatcher"
            }
        } else {
            modeEvidence = wiredQueryError == nil ? "noBoardReply" : "wiredQueryFailed"
        }
    }
}
