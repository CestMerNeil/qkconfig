import CryptoKit
import Foundation

struct BackedUpRegion: Codable, Equatable, Sendable {
    let name: String
    let flashAddress: UInt32
    let byteCount: Int
    let bytes: Data
    let sha256: String
    let endAccumulator: UInt32

    init(name: String, flashAddress: UInt32, page: PagedRead) {
        self.name = name
        self.flashAddress = flashAddress
        byteCount = page.bytes.count
        bytes = page.bytes
        sha256 = SHA256.hash(data: page.bytes).hex
        endAccumulator = page.accumulator
    }
}

package struct BackupVerification: Encodable {
    struct EraseCoverage: Encodable, Equatable {
        enum Status: String, Encodable {
            case covered, missingSectorTail, nonErasedBytesOutsideWriteRange
        }

        let region: String
        let eraseBytes: Int
        let writableBytes: Int
        let uncapturedTailBytes: Int
        let knownNonErasedBytesOutsideWriteRange: Int
        let status: Status
    }

    struct UnrecordedFlashRange: Encodable, Equatable {
        let region: String
        let flashAddress: UInt32
        let byteCount: Int
        let inferredPrefetchedFillByte: UInt8?
    }

    struct PrefetchedPageOutsideWriteRange: Encodable, Equatable {
        let region: String
        let flashAddress: UInt32
        let byteCount: Int
        let bytesDifferentFromErased: Int
    }

    let formatVersion: Int
    let product: String
    let usbRelease: Int
    let complete: Bool
    let verifiedRegions: [String]
    let byteCount: Int
    let unrecordedMainFlashRanges: [UnrecordedFlashRange]
    let prefetchedPagesOutsideWriteRange: [PrefetchedPageOutsideWriteRange]?
    let eraseCoverage: [EraseCoverage]?
}

package struct BackupComparison: Encodable {
    struct CoverageChange: Encodable, Equatable {
        let region: String
        let beforeBytes: Int
        let afterBytes: Int
    }

    let identical: Bool
    let changedRegions: [String]
    let addedRegions: [String]
    let missingRegions: [String]
    let coverageChanges: [CoverageChange]
    let changedReadAccumulators: [String]
}

package struct ConfigurationBackup: Codable, Sendable {
    let formatVersion: Int
    let product: String
    let usbRelease: Int
    let descriptorFingerprint: String
    let complete: Bool
    let regions: [BackedUpRegion]

    // Version 2 captures the firmware's supported nine-page maximum for each keymap.
    static let requests: [(name: String, address: UInt32, selector: ReadSelector)] = [
        ("keymap0", 0x9400, .keymapStorage(.zero)), ("keymap1", 0xb000, .keymapStorage(.one)),
        ("keymap2", 0xb400, .keymapStorage(.two)), ("keymap3", 0xb800, .keymapStorage(.three)),
        ("lightingProfile", 0x9800, .lightingProfile), ("generalSettings", 0x9000, .generalSettings),
        ("macros", 0xa000, .macros), ("keyLighting", 0x9c00, .keyLighting), ("bankAC00", 0xac00, .bankAC00)
    ]
    static let boardSectors: [(name: String, address: UInt32)] = [
        ("boardSettings", 0x8000), ("boardLightingPatterns", 0x8400)
    ]

    // Capturing the final staged page leaves a GET that may survive close. A
    // caller opting in must restore idle before sending the next selector.
    static func read(via channel: some ReadChannel, firmware: StockWiredFirmware = .ansi116,
                     waitAfterPrefetch: (() async throws -> Void)? = nil) async throws -> ConfigurationBackup {
        var regions: [BackedUpRegion] = []
        for (index, request) in requests.enumerated() {
            let (name, address, selector) = request
            // The macro prefetch is already recorded in the next sector's read.
            let capturePrefetch = waitAfterPrefetch != nil && selector != .macros
            let page = try await PagedRead.fetch(selector, via: channel, includePrefetchedPage: capturePrefetch)
            regions.append(BackedUpRegion(name: name, flashAddress: address, page: page))
            if capturePrefetch && index < requests.count - 1 {
                try await waitAfterPrefetch?()
            }
        }
        let version = waitAfterPrefetch == nil ? 2 : 3
        let snapshot = ConfigurationBackup(formatVersion: version, product: "QK65V2", usbRelease: firmware.rawValue,
                                           descriptorFingerprint: firmware.descriptorFingerprint,
                                           complete: false, regions: regions)
        if version == 3 { _ = try snapshot.checkedMacroPrefetch() }
        return snapshot
    }

    static func readResolvingPrefetch(via channel: some ReadChannel, firmware: StockWiredFirmware = .ansi116,
                                    settleLastPrefetch: Bool = false,
                                    waitAfterPrefetch: () async throws -> Void, log: (String) -> Void) async throws -> Self {
        let nominal = try await read(via: channel, firmware: firmware)
        var extended = nominal.regions
        var needsRead: [Int] = []
        for (index, request) in requests.enumerated() where request.selector != .macros {
            let region = nominal.regions[index]
            guard let fill = PagedRead.prefetchedFill(accumulator: region.endAccumulator, for: region.bytes) else {
                needsRead.append(index)
                continue
            }
            let page = PagedRead(bytes: region.bytes + Data(repeating: fill, count: 64), accumulator: region.endAccumulator)
            extended[index] = BackedUpRegion(name: request.name, flashAddress: request.address, page: page)
            log(String(format: "FF13 prefetch %@: determined by accumulator (%02x)", request.name, Int(fill)))
        }
        for (ordinal, index) in needsRead.enumerated() {
            let request = requests[index]
            let region = nominal.regions[index]
            let page = try await PagedRead.fetch(request.selector, via: channel, includePrefetchedPage: true)
            guard page.bytes.prefix(region.byteCount) == region.bytes, page.accumulator == region.endAccumulator else {
                throw QKError("重读 \(request.name) 时配置数据或累计和已改变")
            }
            extended[index] = BackedUpRegion(name: request.name, flashAddress: request.address, page: page)
            log("FF13 prefetch \(request.name): read directly")
            if settleLastPrefetch || ordinal + 1 < needsRead.count { try await waitAfterPrefetch() }
        }
        let snapshot = Self(formatVersion: 3, product: nominal.product, usbRelease: nominal.usbRelease,
                            descriptorFingerprint: nominal.descriptorFingerprint, complete: false, regions: extended)
        _ = try snapshot.checkedMacroPrefetch()
        return snapshot
    }

    package static func verify(_ data: Data) throws -> BackupVerification {
        let snapshot = try validated(data, onlyFirmware: nil)
        let writeCoverageKnown = snapshot.formatVersion == 3 && snapshot.usbRelease == StockWiredFirmware.ansi116.rawValue
        let gaps = unrecordedMainFlashRanges(in: snapshot)
        let pages = writeCoverageKnown ? prefetchedPagesOutsideWriteRange(in: snapshot) : nil
        return BackupVerification(formatVersion: snapshot.formatVersion, product: snapshot.product,
            usbRelease: snapshot.usbRelease, complete: snapshot.complete, verifiedRegions: snapshot.regions.map(\.name),
            byteCount: snapshot.regions.reduce(0) { $0 + $1.byteCount },
            unrecordedMainFlashRanges: gaps, prefetchedPagesOutsideWriteRange: pages,
            eraseCoverage: pages.map { eraseCoverage(gaps: gaps, pages: $0) })
    }

    private static func eraseCoverage(gaps: [BackupVerification.UnrecordedFlashRange],
                                      pages: [BackupVerification.PrefetchedPageOutsideWriteRange])
        -> [BackupVerification.EraseCoverage] {
        requests.compactMap { request in
            switch request.selector {
            case .keymapStorage, .lightingProfile, .generalSettings, .macros: break
            default: return nil
            }
            let writable = request.selector.pages * KeymapWritePlan.pageBytes
            let tail = gaps.first { $0.region == request.name }?.byteCount ?? 0
            let page = pages.first { $0.region == request.name }
            let known = page?.bytesDifferentFromErased ?? 0
            let status: BackupVerification.EraseCoverage.Status
            if known > 0 { status = .nonErasedBytesOutsideWriteRange }
            else if tail > 0 { status = .missingSectorTail }
            else { status = .covered }
            return .init(region: request.name, eraseBytes: writable + (page?.byteCount ?? 0) + tail,
                         writableBytes: writable, uncapturedTailBytes: tail,
                         knownNonErasedBytesOutsideWriteRange: known, status: status)
        }
    }

    private static func prefetchedPagesOutsideWriteRange(in snapshot: ConfigurationBackup)
        -> [BackupVerification.PrefetchedPageOutsideWriteRange] {
        requests.compactMap { request in
            // On these eight sectors the stock write selector accepts only the
            // nominal read page count. The macro bank already covers its erase sectors.
            guard request.selector != .macros,
                  let region = snapshot.regions.first(where: { $0.name == request.name }) else { return nil }
            let offset = request.selector.pages * 64
            let extra = region.bytes.dropFirst(offset)
            return .init(region: request.name, flashAddress: request.address + UInt32(offset), byteCount: extra.count,
                         bytesDifferentFromErased: extra.filter { $0 != 0xff }.count)
        }.sorted { $0.flashAddress < $1.flashAddress }
    }

    private static func unrecordedMainFlashRanges(in snapshot: ConfigurationBackup) -> [BackupVerification.UnrecordedFlashRange] {
        let eraseSize = 1024
        let pageSize = 64
        let storedByName = Dictionary(uniqueKeysWithValues: snapshot.regions.map { ($0.name, $0) })
        let inferredFills: [UInt32: UInt8] = Dictionary(uniqueKeysWithValues: snapshot.regions.compactMap { region in
            guard snapshot.formatVersion < 3,
                  let fill = PagedRead.prefetchedFill(accumulator: region.endAccumulator, for: region.bytes) else { return nil }
            let address = region.flashAddress + UInt32(region.byteCount)
            return (address, fill)
        })
        let boardRanges = boardSectors.map { name, address in
            BackupVerification.UnrecordedFlashRange(region: name, flashAddress: address, byteCount: eraseSize,
                                                    inferredPrefetchedFillByte: nil)
        }
        let regionTails: [BackupVerification.UnrecordedFlashRange] = requests.compactMap { request in
            let logicalSize = request.selector.pages * pageSize
            let erasedSize = (logicalSize + eraseSize - 1) / eraseSize * eraseSize
            let recordedSize = storedByName[request.name]?.byteCount ?? 0
            let unrecordedSize = erasedSize - recordedSize
            guard unrecordedSize > 0 else { return nil }
            let address = request.address + UInt32(recordedSize)
            return .init(region: request.name, flashAddress: address, byteCount: unrecordedSize,
                         inferredPrefetchedFillByte: inferredFills[address])
        }
        return (boardRanges + regionTails).sorted { $0.flashAddress < $1.flashAddress }
    }

    package static func compare(_ first: Data, _ second: Data) throws -> BackupComparison {
        let before = try validated(first, onlyFirmware: nil)
        let after = try validated(second, onlyFirmware: nil)
        guard before.usbRelease == after.usbRelease else { throw QKError("只能比较来源固件版本相同的配置备份") }
        let beforeByName = Dictionary(uniqueKeysWithValues: before.regions.map { ($0.name, $0) })
        let afterByName = Dictionary(uniqueKeysWithValues: after.regions.map { ($0.name, $0) })
        var changed: [String] = []
        var added: [String] = []
        var missing: [String] = []
        var coverage: [BackupComparison.CoverageChange] = []
        var accumulatorChanges: [String] = []
        for request in requests {
            let name = request.name
            switch (beforeByName[name], afterByName[name]) {
            case (let old?, let new?):
                let sharedByteCount = min(old.byteCount, new.byteCount)
                if old.bytes.prefix(sharedByteCount) != new.bytes.prefix(sharedByteCount) { changed.append(name) }
                if old.byteCount == new.byteCount {
                    if old.endAccumulator != new.endAccumulator { accumulatorChanges.append(name) }
                } else {
                    coverage.append(.init(region: name, beforeBytes: old.byteCount, afterBytes: new.byteCount))
                    // The extended file contains the legacy read's included prefetch page.
                    let (shorter, longer) = old.byteCount < new.byteCount ? (old, new) : (new, old)
                    let legacySum = PagedRead.byteSum(longer.bytes.prefix(shorter.byteCount + 64))
                    if shorter.endAccumulator != legacySum { accumulatorChanges.append(name) }
                }
            case (nil, _?): added.append(name)
            case (_?, nil): missing.append(name)
            case (nil, nil): break
            }
        }
        return BackupComparison(identical: changed.isEmpty && added.isEmpty && missing.isEmpty && coverage.isEmpty && accumulatorChanges.isEmpty,
            changedRegions: changed, addedRegions: added, missingRegions: missing, coverageChanges: coverage,
            changedReadAccumulators: accumulatorChanges)
    }

    // Device write workflows use the ANSI 1.16 default. File readers can opt into the other verified releases.
    static func validated(_ data: Data, onlyFirmware: StockWiredFirmware? = .ansi116) throws -> ConfigurationBackup {
        let snapshot: ConfigurationBackup
        do {
            snapshot = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw QKError("无法解析配置备份 JSON")
        }
        guard (1...3).contains(snapshot.formatVersion), snapshot.product == "QK65V2", !snapshot.complete,
              let firmware = StockWiredFirmware(rawValue: snapshot.usbRelease),
              snapshot.descriptorFingerprint == firmware.descriptorFingerprint,
              snapshot.formatVersion != 1 || firmware == .ansi116 else {
            throw QKError("配置备份的版本、型号或覆盖标记不匹配")
        }
        if let onlyFirmware, firmware != onlyFirmware {
            throw QKError(String(format: "这项操作需要来源固件为 %04X 的配置备份", onlyFirmware.rawValue))
        }
        let names = Set(snapshot.regions.map(\.name))
        let expected = requests.map(\.name)
        let legacy = snapshot.formatVersion == 1
        guard names.count == snapshot.regions.count, names == Set(expected) || (legacy && names == Set(expected.prefix(7))) else {
            throw QKError("配置区重复、缺失或超出已验证范围")
        }
        for region in snapshot.regions {
            guard let request = requests.first(where: { $0.name == region.name }),
                  request.address == region.flashAddress, region.byteCount == region.bytes.count else {
                throw QKError("配置区 \(region.name) 的地址或长度不匹配")
            }
            let selector: ReadSelector
            if legacy, case .keymapStorage(let bank) = request.selector {
                selector = .keymap(bank)
            } else {
                selector = request.selector
            }
            let capturesPrefetch = snapshot.formatVersion == 3 && selector != .macros
            let pages = selector.pages + (capturesPrefetch ? 1 : 0)
            guard pages * 64 == region.byteCount else {
                throw QKError("配置区 \(region.name) 的长度不匹配")
            }
            guard SHA256.hash(data: region.bytes).hex == region.sha256 else {
                throw QKError("配置区 \(region.name) 的 SHA-256 不匹配")
            }
            guard PagedRead.acceptsAccumulator(region.endAccumulator, for: region.bytes, includesPrefetch: !capturesPrefetch) else {
                throw QKError("配置区 \(region.name) 的累计和超出范围")
            }
        }
        if snapshot.formatVersion == 3 { _ = try snapshot.checkedMacroPrefetch() }
        return snapshot
    }

    func keymapLayer(_ bank: KeymapBank) throws -> (bytes: Data, layer: KeymapLayer) {
        guard let firmware = StockWiredFirmware(rawValue: usbRelease) else {
            throw QKError("备份的来源固件未经过键位验证")
        }
        guard let region = regions.first(where: { $0.name == "keymap\(bank.rawValue)" }) else {
            throw QKError("备份缺少第 \(bank.rawValue) 层")
        }
        let bytes = Data(region.bytes.prefix(ReadSelector.keymap(bank).pages * 64))
        let accumulator = region.byteCount == bytes.count ? region.endAccumulator :
            PagedRead.byteSum(region.bytes.prefix(bytes.count + 64))
        return (bytes, try KeymapLayer(bank: bank, data: bytes, accumulator: accumulator, firmware: firmware))
    }

    func checkedMacroPrefetch() throws -> BackedUpRegion {
        guard let macro = regions.first(where: { $0.name == "macros" }),
              let neighbor = regions.first(where: { $0.name == "bankAC00" }),
              macro.endAccumulator == PagedRead.byteSum(macro.bytes) + PagedRead.byteSum(neighbor.bytes.prefix(64)) else {
            throw QKError("宏区累计和与 48 页及相邻预取页不符")
        }
        return macro
    }
}
