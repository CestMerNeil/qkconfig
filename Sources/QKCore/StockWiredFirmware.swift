import CryptoKit
import Foundation

enum StockWiredFirmware: Int, CaseIterable, Sendable {
    case ansi115 = 0x0115
    case ansi116 = 0x0116
    case iso125 = 0x0125

    var name: String {
        switch self {
        case .ansi115: "ANSI 1.15"
        case .ansi116: "ANSI 1.16"
        case .iso125: "ISO 1.25"
        }
    }

    var descriptorFingerprint: String {
        switch self {
        case .ansi115: "6d0c3b8dc07e546cc6a54eb9c67c93da7bda958f5ea6e3caacc4f7cd724383a9"
        case .ansi116: "82d1d6a50305ea5f3082e04503d2e727c1adbd5dd9f1c61d7596f3d7a05453d5"
        case .iso125: "ed67e2a65557b1df9d5ff9d61a7a8d0d52c24b8fe014eb8946f9f15c6420eee3"
        }
    }

    func verifyDescriptors(_ parts: [String]) throws {
        let fingerprint = SHA256.hash(data: Data(parts.joined().utf8)).hex
        guard parts.count == 6, fingerprint == descriptorFingerprint else {
            throw QKError(String(format: "这块板的六份 USB 描述符与已分析的原厂版本 %04X 不同", rawValue))
        }
    }
}

enum FF13Access {
    case configurationRead
    case ansi116Read
    case macroWrite
    case lightingBrightnessPilot(LightingBrightnessPilot)
    case lightingWrite
    case keyboardSettingsWrite
    case keymapWrite
    case layoutWrite
    case screenUpload
    case screenClock

    var protectedSector: LiveWritePolicy.Sector? {
        switch self {
        case .lightingBrightnessPilot: .lighting
        case .configurationRead, .ansi116Read, .lightingWrite, .keyboardSettingsWrite,
             .keymapWrite, .layoutWrite, .macroWrite, .screenUpload, .screenClock: nil
        }
    }

    func permits(_ firmware: StockWiredFirmware) -> Bool {
        if let protectedSector, !protectedSector.allowed { return false }
        if case .configurationRead = self { return true }
        return firmware == .ansi116
    }
}
