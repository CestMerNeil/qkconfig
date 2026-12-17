import Foundation
import Testing
@testable import QKCore

func recoveryUSB(location: UInt32 = 0x01120000, firmware: Int = 0x0116) -> USBInfo {
    USBInfo(product: "QK65V2", manufacturer: "SONiX", vendorID: 0x05ac, productID: 0x024f,
            bcdDevice: firmware, bcdUSB: nil, configuration: nil, maxPacketSize0: nil, locationID: location)
}

private func recoveryFixture(version: Int, truncate: Bool = false) -> ConfigurationBackup {
    var regions = ConfigurationBackup.requests.map { request in
        let extra = version == 3 && request.selector != .macros ? 1 : 0
        let page = PagedRead(bytes: Data(count: (request.selector.pages + extra) * 64), accumulator: 0)
        return BackedUpRegion(name: request.name, flashAddress: request.address, page: page)
    }
    if truncate { regions.removeLast() }
    return ConfigurationBackup(formatVersion: version, product: "QK65V2", usbRelease: 0x0116,
        descriptorFingerprint: StockWiredFirmware.ansi116.descriptorFingerprint, complete: false, regions: regions)
}

func recoveryDirectory() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return folder
}

@Test(arguments: [WriteRecoveryRecord.Operation.macro, .layout])
func recoverySurvivesRestartAndRetainsStandardBackup(operation: WriteRecoveryRecord.Operation) throws {
    let folder = try recoveryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("\(operation.rawValue)-test.json")
    let backup = recoveryFixture(version: operation == .macro ? 2 : 3)
    try WriteRecoveryRecord.save(backup, for: recoveryUSB(), operation: operation, to: file)
    let bytes = try Data(contentsOf: file)
    #expect(try ConfigurationBackup.validated(bytes).regions == backup.regions)
    let entries = try WriteRecoveryRecord.pending(in: folder)
    #expect(entries.count == 1)
    let entry = try #require(entries.first)
    #expect(entry.operation == operation && entry.isVerified)
    #expect(entry.matchesConnection(recoveryUSB()))
    #expect(!entry.matchesConnection(recoveryUSB(location: 42)))
    #expect(!entry.matchesConnection(recoveryUSB(firmware: 0x0115)))
    let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
    #expect(permissions?.intValue == 0o600)
    #expect(throws: (any Error).self) {
        try WriteRecoveryRecord.save(backup, for: recoveryUSB(location: 42), operation: operation, to: file)
    }
    #expect(try Data(contentsOf: file) == bytes)
    try FileManager.default.removeItem(at: file)
    #expect(try WriteRecoveryRecord.pending(in: folder).isEmpty)
}

@Test func invalidRecoveryDoesNotPublishAndLegacyFilesRemainVisible() throws {
    let folder = try recoveryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("macro-test.json")
    for backup in [recoveryFixture(version: 2, truncate: true), recoveryFixture(version: 3)] {
        #expect(throws: QKError.self) {
            try WriteRecoveryRecord.save(backup, for: recoveryUSB(), operation: .macro, to: file)
        }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    let backup = recoveryFixture(version: 2)
    try WriteRecoveryRecord.save(backup, for: recoveryUSB(), operation: .macro, to: file)
    let bytes = try Data(contentsOf: file)
    let source = String(decoding: bytes, as: UTF8.self)
    let tampered = source.replacingOccurrences(of: "17956864", with: "42")
    #expect(source != tampered)
    try Data(tampered.utf8).write(to: file)
    try JSONEncoder().encode(backup).write(to: folder.appendingPathComponent("macro-legacy.json"))
    try Data().write(to: folder.appendingPathComponent("layout-corrupt.json"))
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("macro-link.json"), withDestinationURL: file)
    let entries = try WriteRecoveryRecord.pending(in: folder)
    #expect(entries.count == 4)
    #expect(entries.allSatisfy { !$0.isVerified && !$0.matchesConnection(recoveryUSB()) })
}
