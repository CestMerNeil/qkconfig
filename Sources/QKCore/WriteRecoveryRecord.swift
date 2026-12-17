import CryptoKit
import Foundation

/// An outstanding file means that completion was not confirmed. It never authorizes a write.
package struct WriteRecoveryRecord: Sendable {
    package enum Operation: String, Codable, Sendable, CaseIterable { case macro, layout, generalSettings }

    package let url: URL
    package let operation: Operation
    package let locationID: UInt32?
    package var isVerified: Bool { locationID != nil }

    // The verified firmware and USB port are hints only. A replacement board may match both.
    package func matchesConnection(_ device: USBInfo) -> Bool {
        locationID == device.locationID && Self.supported(device)
    }

    private static func supported(_ device: USBInfo) -> Bool {
        device.product == USBProduct.keyboard.rawValue && device.manufacturer == "SONiX" &&
            device.vendorID == 0x05ac && device.productID == 0x024f &&
            device.bcdDevice == StockWiredFirmware.ansi116.rawValue
    }

    package static func directory() throws -> URL {
        let files = FileManager.default
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
        let folder = support.appendingPathComponent("QK65 Config/Recovery", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        return folder
    }

    package static func newURL(for operation: Operation, in folder: URL? = nil) throws -> URL {
        try (folder ?? directory()).appendingPathComponent("\(operation.rawValue)-\(UUID().uuidString).json")
    }

    package static func pending() throws -> [Self] { try pending(in: directory()) }

    static func pending(in directory: URL) throws -> [Self] {
        let files = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { file in
            guard file.pathExtension == "json",
                  let operation = Operation.allCases.first(where: { file.lastPathComponent.hasPrefix($0.rawValue + "-") })
            else { return nil }
            // Legacy files, damaged files and links remain visible for manual inspection.
            return Self(url: file, operation: operation, locationID: try? verifiedLocation(file, operation: operation))
        }
    }

    private struct Context: Codable {
        let operation: Operation
        let locationID: UInt32
        let createdAt: Int64
    }

    private struct Metadata: Codable {
        let recovery: Context
        let recoveryDigest: String
    }

    struct GeneralSettings: Codable {
        struct Page: Codable {
            let bytes: [UInt8]
            let sleepMinutes: Int?
            let debounce: UInt8
            let timeFormat: String?
            let dateOrder: String?

            init(_ data: Data) {
                bytes = Array(data)
                sleepMinutes = WirelessSleepSetting(code: bytes[6]).idleTimeoutMinutes
                debounce = bytes[8]
                let formats = DisplayFormats(settingsPage: data)
                timeFormat = formats?.timeFormat
                dateOrder = formats?.dateOrder
            }
        }

        let device: USBInfo
        let change: SettingsPageWrite.Target
        let original: Page
        let target: Page
    }

    private struct SettingsRecord: Codable {
        let generalSettings: GeneralSettings
        let metadata: Metadata
    }

    private static func digest(_ backup: some Encodable, _ context: Context) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try SHA256.hash(data: encoder.encode(backup) + encoder.encode(context)).hex
    }

    private static func verifiedLocation(_ file: URL, operation: Operation) throws -> UInt32 {
        let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              let size = attributes.fileSize, size <= 1024 * 1024 else { throw QKError("恢复文件类型或大小异常") }
        let bytes = try Data(contentsOf: file)
        if operation == .generalSettings {
            let record = try JSONDecoder().decode(SettingsRecord.self, from: bytes)
            let settings = record.generalSettings
            let context = record.metadata.recovery
            guard context.operation == operation, settings.change != .lighting,
                  supported(settings.device), context.locationID == settings.device.locationID,
                  settings.original.bytes.count == 64, settings.target.bytes.count == 64,
                  try digest(settings, context) == record.metadata.recoveryDigest else {
                throw QKError("通用设置页记录校验失败")
            }
            return context.locationID
        }
        let backup = try ConfigurationBackup.validated(bytes)
        _ = try backup.checkedMacroPrefetch()
        let metadata = try JSONDecoder().decode(Metadata.self, from: bytes)
        guard metadata.recovery.operation == operation,
              backup.formatVersion == (operation == .layout ? 3 : 2),
              try digest(backup, metadata.recovery) == metadata.recoveryDigest else {
            throw QKError("恢复备份与原操作不符")
        }
        return metadata.recovery.locationID
    }

    static func save(_ settings: GeneralSettings, in folder: URL?) throws -> URL {
        let url = try newURL(for: .generalSettings, in: folder)
        let context = Context(operation: .generalSettings, locationID: settings.device.locationID,
                              createdAt: Int64(Date().timeIntervalSince1970))
        let metadata = try Metadata(recovery: context, recoveryDigest: digest(settings, context))
        let record = SettingsRecord(generalSettings: settings, metadata: metadata)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try publish(encoder.encode(record), context: context, to: url)
        return url
    }

    /// Keep the standard backup at the root so qkctl backup verify/compare still work.
    static func save(_ backup: ConfigurationBackup, for device: USBInfo, operation: Operation, to url: URL) throws {
        guard operation != .generalSettings, supported(device), backup.usbRelease == device.bcdDevice,
              url.lastPathComponent.hasPrefix(operation.rawValue + "-"), url.pathExtension == "json" else {
            throw QKError("恢复文件与目标键盘或操作不匹配")
        }
        let context = Context(operation: operation, locationID: device.locationID, createdAt: Int64(Date().timeIntervalSince1970))
        let metadata = try Metadata(recovery: context, recoveryDigest: digest(backup, context))
        let encoder = JSONEncoder()
        guard var object = try JSONSerialization.jsonObject(with: encoder.encode(backup)) as? [String: Any],
              let extra = try JSONSerialization.jsonObject(with: encoder.encode(metadata)) as? [String: Any] else {
            throw QKError("无法编码恢复备份")
        }
        object.merge(extra) { current, _ in current }
        try publish(JSONSerialization.data(withJSONObject: object, options: .sortedKeys), context: context, to: url)
    }

    private static func publish(_ bytes: Data, context: Context, to url: URL) throws {
        let files = FileManager.default
        let folder = url.deletingLastPathComponent().appendingPathComponent(".pending-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let staged = folder.appendingPathComponent("backup.json")
        try bytes.write(to: staged, options: .withoutOverwriting)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        guard try verifiedLocation(staged, operation: context.operation) == context.locationID else {
            throw QKError("恢复备份读回时设备位置不一致")
        }
        let handle = try FileHandle(forWritingTo: staged)
        defer { try? handle.close() }
        try handle.synchronize()
        // Atomic publication without overwriting a previous interrupted operation.
        try files.linkItem(at: staged, to: url)
    }
}
