import Foundation
import Testing
@testable import QKCore

private func fixtureRegions() -> [BackedUpRegion] {
    [
        ("keymap0", 0x9400, 192), ("keymap1", 0xb000, 192), ("keymap2", 0xb400, 192), ("keymap3", 0xb800, 192),
        ("lightingProfile", 0x9800, 64), ("generalSettings", 0x9000, 64), ("macros", 0xa000, 3072),
        ("keyLighting", 0x9c00, 576), ("bankAC00", 0xac00, 576)
    ].map { name, address, length in
        BackedUpRegion(name: name, flashAddress: UInt32(address), page: PagedRead(bytes: Data(count: length), accumulator: 10))
    }
}

private func fixture(_ regions: [BackedUpRegion], version: Int = 1, complete: Bool = false,
                     firmware: StockWiredFirmware = .ansi116, fingerprint: String? = nil) throws -> Data {
    try JSONEncoder().encode(ConfigurationBackup(formatVersion: version, product: "QK65V2", usbRelease: firmware.rawValue,
        descriptorFingerprint: fingerprint ?? firmware.descriptorFingerprint, complete: complete, regions: regions))
}

private func layoutFixture(macroRecords: [UInt8] = []) throws -> Data {
    var regions = fixtureRegions()
    var keys = Data(repeating: 3, count: 192)
    keys[0x75] = 0xb9
    keys[0x70] = 0x5a // An index outside the known positions.
    keys[191] = 0xa5
    regions[0] = BackedUpRegion(name: "keymap0", flashAddress: 0x9400,
        page: .init(bytes: keys, accumulator: PagedRead.byteSum(keys)))
    if !macroRecords.isEmpty {
        var bytes = Data(count: 3072)
        bytes.replaceSubrange(24..<28, with: [0x90, 1, 0, 0]) // Slot 7.
        bytes[0x190] = UInt8(macroRecords.count / 4)
        bytes.replaceSubrange(0x192..<0x198, with: [1, 2, 3, 4, 5, 6])
        bytes.replaceSubrange(0x198..<(0x198 + macroRecords.count), with: macroRecords)
        regions[6] = BackedUpRegion(name: "macros", flashAddress: 0xa000,
            page: .init(bytes: bytes, accumulator: PagedRead.byteSum(bytes)))
    }
    return try fixture(regions)
}

@Test func deviceLayoutXMLRoundTripsEffectiveLayersAndMacroRecordBytes() throws {
    let records: [UInt8] = [0, 0, 4, 0xb0, 0xff, 0xff, 0, 0x50, 0, 0, 4, 0x30]
    let backup = try layoutFixture(macroRecords: records)
    let xml = try DeviceLayoutExport.xml(backup: backup, layoutValue: 12)
    let layout = try OfficialLayout.inspect(xml)
    #expect(layout.keys.count == 272 && layout.layoutValue == "12" && layout.macros.count == 16)
    #expect(layout.keys.first { $0.layer == 0 && $0.keyValue == 0x4a }?.layoutKeyValue == 0xb9)
    #expect(layout.keys.first { $0.layer == 1 && $0.keyValue == 0x2b }?.layoutKeyValue == 0xf0)
    #expect(layout.keys.first { $0.layer == 3 && $0.keyValue == 0x2b }?.layoutKeyValue == 0x2b)
    #expect(layout.macros[6].records.map(\.value) == [4, 65535, 4])
    #expect(try OfficialLayout.compare(xml, with: backup).map(\.matchingPositions) == [68, 68, 68, 68])
    #expect(try OfficialMacroComparison.compare(xml, with: backup).allSatisfy { $0.result == .matching })

    let draft = try LayoutRestoreDraft.prepare(layout: xml, backup: backup)
    #expect(draft.layoutValue == "12")
    #expect(draft.layers.allSatisfy { $0.changes.isEmpty && $0.logicalBank == nil && !$0.activatedFactoryLayer })
    #expect(draft.macroPlan?.writePages == 0 && draft.macroPlan?.editedSlots == [])
    let plain = try DeviceLayoutExport.xml(backup: backup)
    #expect(try OfficialLayout.inspect(plain).layoutValue == nil)
}

@Test func deviceLayoutVerificationRejectsNoncanonicalOrIncompleteExports() throws {
    let backup = try layoutFixture(macroRecords: [5, 0, 0, 0x50])
    let xml = try DeviceLayoutExport.xml(backup: backup, layoutValue: 12)
    try DeviceLayoutExport.verify(xml, against: backup)

    let source = String(decoding: xml, as: UTF8.self)
    for modified in [
        source + "\n",
        source.replacingOccurrences(of: #"value="12""#, with: #"value="012""#),
        source.replacingOccurrences(of: #"desc="5""#, with: #"desc="changed""#),
        source.replacingOccurrences(of: "  <macro macroid=\"16\">\n  </macro>\n", with: "")
    ] {
        #expect(Data(modified.utf8) != xml)
        #expect(throws: QKError.self) { try DeviceLayoutExport.verify(Data(modified.utf8), against: backup) }
    }

    let otherBackup = try layoutFixture()
    #expect(throws: QKError.self) { try DeviceLayoutExport.verify(xml, against: otherBackup) }
}

@Test(arguments: [StockWiredFirmware.ansi115, .iso125])
func deviceLayoutMigrationUsesTheBackupFirmware(firmware: StockWiredFirmware) throws {
    let legacy = try ConfigurationBackup.validated(layoutFixture(macroRecords: [5, 0, 0, 0x50]))
    let regions = legacy.regions.enumerated().map { index, region in
        var bytes = region.bytes
        if index == 0 {
            bytes[0x43] = 0x04
            bytes[0x6e] = 0x05
        }
        if index < 4 { bytes.append(Data(count: 640 - bytes.count)) }
        else if region.name != "macros" { bytes.append(Data(count: 64)) }
        return BackedUpRegion(name: region.name, flashAddress: region.flashAddress,
            page: .init(bytes: bytes, accumulator: PagedRead.byteSum(bytes)))
    }
    let backup = try fixture(regions, version: 3, firmware: firmware)
    let xml = try DeviceLayoutExport.xml(backup: backup)
    let layout = try OfficialLayout.inspect(xml)
    let basePunctuation = layout.keys.filter { $0.layer == 0 && [0x31, 0x32].contains($0.keyValue) }
    let scanOrder: [UInt32] = firmware == .iso125 ? [0x32, 0x31] : [0x31, 0x32]
    #expect(basePunctuation.map(\.keyValue) == scanOrder)
    #expect(basePunctuation.first { $0.keyValue == 0x31 }?.layoutKeyValue == 0x04)
    #expect(basePunctuation.first { $0.keyValue == 0x32 }?.layoutKeyValue == 0x05)
    let comparison = try OfficialLayout.compare(xml, with: backup)
    #expect(comparison.map(\.matchingPositions) == [68, 68, 68, 68])
    #expect(comparison[0].deviceCodeSource == .storedBank)
    #expect(comparison[1].deviceCodeSource == .init(factory: firmware))
    #expect(try OfficialMacroComparison.compare(xml, with: backup).allSatisfy { $0.result == .matching })

    let unchanged = try LayoutRestoreDraft.prepare(layout: xml, backup: backup)
    #expect(unchanged.layers.allSatisfy { $0.logicalBank == nil })
    #expect(unchanged.macroPlan?.writePages == 0)
    let edit = Data(#"<layout><keyitems><item key_value="50" fnlayer="0" layoutkeyvalue="6" layoutkeydesc="C"/></keyitems></layout>"#.utf8)
    let changed = try LayoutRestoreDraft.prepare(layout: edit, backup: backup)
    #expect(changed.layers[0].changes.map(\.firmwareIndex) == [0x6e])
    var expected = regions[0].bytes.prefix(192)
    expected[0x6e] = 0x06
    #expect(changed.layers[0].logicalBank == expected)
    #expect(try KeymapEditDraft.prepare(from: backup, layer: 0, index: 0x6e, code: 0x06).logicalBank == expected)
    #expect(throws: QKError.self) { try LayoutWritePlan.prepare(layout: edit, backup: backup) }
}

@Test(arguments: [Int32(0), 2, 4, 6, 8, 10, 12, 14])
func physicalKeyLayoutMatchesTheVisibleSlotsOfEveryMacOption(value: Int32) throws {
    let layout = try PhysicalKeyLayout.prepare(backup: layoutFixture(), layoutValue: value)
    let iso = value & 2 != 0
    let splitBackspace = value & 4 != 0
    let splitShift = value & 8 != 0
    let expectedCount = 65 + (splitBackspace ? 1 : 0) + (splitShift ? 1 : 0)
    #expect(layout.keys.count == expectedCount)
    #expect(Set(layout.keys.map(\.index)).count == expectedCount)
    #expect(layout.hiddenIndices == ([iso ? 0x43 : 0x6e] + (splitShift ? [] : [0x6f]) + (splitBackspace ? [] : [0x81])))
    #expect(layout.optionSource == .supplied && layout.enterMatchesFirmwareDefault == !iso)

    let byCode = Dictionary(uniqueKeysWithValues: layout.keys.map { ($0.positionCode, $0) })
    #expect(byCode[iso ? 0x32 : 0x31]?.index == (iso ? 0x6e : 0x43))
    #expect(byCode[iso ? 0x31 : 0x32] == nil)
    #expect(byCode[0x28]?.rects.count == (iso ? 2 : 1))
    #expect(byCode[0x89]?.rects.first?.x == (splitBackspace ? 13 : nil))
    #expect(byCode[0x2a]?.rects.first?.x == (splitBackspace ? 14 : 13))
    #expect(byCode[0x2a]?.rects.first?.width == (splitBackspace ? 1 : 2))
    #expect(byCode[0x64]?.index == (splitShift ? 0x6f : nil))
    #expect(byCode[0xa1]?.rects.first?.width == (splitShift ? 1.25 : 2.25))
    #expect(byCode[0xe6]?.index == 0x60)

    // Rasterize at quarter-key resolution to check bounds and collisions.
    var occupied: Set<Int> = []
    for rect in layout.keys.flatMap(\.rects) {
        let start = Int(rect.x * 4)
        let end = Int((rect.x + rect.width) * 4)
        #expect(start >= 0 && end > start && end <= 64)
        #expect((0..<5).contains(rect.y) && rect.height == 1)
        for x in start..<end { #expect(occupied.insert(rect.y * 64 + x).inserted) }
    }
    let home = try #require(byCode[0x4a])
    #expect(home.assignments.map(\.layer) == [0, 1, 2, 3])
    #expect(home.assignments.map(\.code) == [0xb9, 0x4a, 0x4a, 0x4a])
    #expect(home.assignments.map(\.source) == [.storedBank, .ansi116FactoryReference, .ansi116FactoryReference, .ansi116FactoryReference])
}

@Test(arguments: [StockWiredFirmware.ansi115, .ansi116, .iso125])
func physicalLayoutUsesTheBackupReleaseForScanIndices(firmware: StockWiredFirmware) throws {
    let regions = fixtureRegions().enumerated().map { offset, region in
        let count = offset < 4 ? 576 : region.byteCount
        return BackedUpRegion(name: region.name, flashAddress: region.flashAddress,
                              page: .init(bytes: Data(count: count), accumulator: 0))
    }
    let backup = try fixture(regions, version: 2, firmware: firmware)
    let layout = try PhysicalKeyLayout.prepare(backup: backup)
    let iso = firmware == .iso125
    let punctuation = try #require(layout.keys.first { $0.positionCode == (iso ? 0x32 : 0x31) })
    #expect(layout.layoutValue == (iso ? 2 : 0))
    #expect(layout.optionSource == .firmwareDefault && layout.enterMatchesFirmwareDefault)
    #expect(punctuation.scan == 0x63)
    #expect(punctuation.index == (iso ? 0x6e : 0x43))
    #expect(punctuation.assignments[0].source == .init(factory: firmware))
    #expect(throws: QKError.self) { try PhysicalKeyLayout.prepare(backup: backup, layoutValue: 16) }
}

@Test func physicalLayoutMarksTheFiveAlternateBottomRowBindings() throws {
    let layout = try PhysicalKeyLayout.prepare(backup: layoutFixture(), layoutValue: 14, spacebar: .sevenUnit)
    #expect(layout.spacebar == .sevenUnit && layout.keys.count == 66)
    #expect(layout.hiddenIndices == [0x43, 0x5f])
    let alternate = layout.keys.filter { $0.bindingEvidence == .inferredFromBoardDiagram }
    #expect(alternate.map(\.index) == [0x5b, 0x5c, 0x5d, 0x5e, 0x60])
    #expect(alternate.flatMap(\.rects).map(\.x) == [0, 1.5, 2.5, 4, 11])
    #expect(alternate.flatMap(\.rects).map(\.width) == [1.5, 1, 1.5, 7, 1.5])
    #expect(alternate.last?.assignments[1].code == 0xe6)
    #expect(layout.keys.suffix(3).allSatisfy { $0.bindingEvidence == .stockClient })
}

@Test func layoutRestoreDraftPreservesPlaceholdersAndActivatesOnlyChangedLayers() throws {
    let oldRecord: [UInt8] = [5, 0, 0, 0x50]
    let backup = try layoutFixture(macroRecords: oldRecord)
    let xml = Data("""
        <layout>
          <keyitems>
            <item key_value="74" fnlayer="0" layoutkeyvalue="0" layoutkeydesc=""/>
            <item key_value="43" fnlayer="1" layoutkeyvalue="256" layoutkeydesc=""/>
            <item key_value="20" fnlayer="1" layoutkeyvalue="117" layoutkeydesc="Macro 2"/>
            <item key_value="250" fnlayer="2" layoutkeyvalue="1" layoutkeydesc=""/>
          </keyitems>
          <macro macroid="2">
            <item type="2" value="4" desc="A"/>
            <item type="3" value="4" desc="A"/>
          </macro>
        </layout>
        """.utf8)
    let draft = try LayoutRestoreDraft.prepare(layout: xml, backup: backup)
    let base = try #require(draft.layers[0].logicalBank)
    #expect(base[0x75] == 0 && base[0x70] == 0x5a && base[191] == 0xa5)
    #expect(!draft.layers[0].activatedFactoryLayer)
    let fn = try #require(draft.layers[1].logicalBank)
    #expect(draft.layers[1].activatedFactoryLayer && draft.layers[1].preservedPlaceholderPositions == 1)
    #expect(fn[0x26] == 0x75 && fn[0x25] == 0xf0 && fn[191] == 0xa5)
    #expect(draft.layers[2].unmappedXMLRows == 1 && draft.layers[2].preservedMissingPositions == 68)
    #expect(draft.layers[2].logicalBank == nil && draft.layers[3].logicalBank == nil)

    let plan = try #require(draft.macroPlan)
    let written = try MacroWritePlan.expectedBank(afterWriting: plan.writePayload, over: plan.originalBank)
    let old = try MacroBankFormat.storedBlocks(in: plan.originalBank)
    let new = try MacroBankFormat.storedBlocks(in: written)
    #expect(plan.editedSlots == [2] && new[7] == old[7])
    let restoredSlot = try #require(MacroSummary(written, includeRecords: true).slots[1].records)
    #expect(restoredSlot.map(\.hex) == ["000004b0", "0a000050", "00000430"])
}

@Test func deviceLayoutExportRefusesMacrosThatXMLCannotRebuildExactly() throws {
    for raw: [UInt8] in [
        [0, 0, 0xfe, 0x20], // Mouse wheel.
        [0, 0, 1, 0x50], // More than 16 bits of delay.
        [1, 0, 4, 0xb0], // Reserved byte.
        [0, 0, 4, 0xb0, 0, 0, 4, 0x30] // Missing inter-action delay.
    ] {
        let backup = try layoutFixture(macroRecords: raw)
        #expect(throws: QKError.self) { try DeviceLayoutExport.xml(backup: backup) }
    }
}

@Test func layoutRestoreDraftRejectsOutOfRangeValuesAndKeepsUnlistedMacros() throws {
    let backup = try layoutFixture(macroRecords: [5, 0, 0, 0x50])
    let invalid = [
        #"<layout><keyitems><item key_value="4" fnlayer="0" layoutkeyvalue="257" layoutkeydesc=""/></keyitems></layout>"#,
        #"<layout><keyitems/><macro macroid="1"><item type="1" value="65536" desc=""/></macro></layout>"#
    ]
    for xml in invalid {
        #expect(throws: QKError.self) { try LayoutRestoreDraft.prepare(layout: Data(xml.utf8), backup: backup) }
    }
    let unchanged = try LayoutRestoreDraft.prepare(layout: Data("<layout><keyitems/></layout>".utf8), backup: backup)
    #expect(unchanged.macroPlan == nil && unchanged.layers.allSatisfy { $0.logicalBank == nil })
}

@Test func keymapDraftKeepsUntargetedBytesOfAnActiveBank() throws {
    var regions = fixtureRegions()
    for index in 0..<4 {
        let region = regions[index]
        var bytes = Data(repeating: 0x03, count: 576)
        bytes[0x38] = 0x04
        bytes[0x5f] = 0xa7 // Right GUI at the position scanned by the stock board.
        bytes[0x75] = 0xba
        bytes[191] = 0xa5
        regions[index] = BackedUpRegion(name: region.name, flashAddress: region.flashAddress,
            page: PagedRead(bytes: bytes, accumulator: PagedRead.byteSum(bytes)))
    }
    let draft = try KeymapEditDraft.prepare(from: fixture(regions, version: 2), layer: 0, index: 0x38, code: 0x05)
    let original = Data(regions[0].bytes.prefix(192))
    var expected = original
    expected[0x38] = 0x05
    #expect(draft.logicalBank == expected)
    #expect(draft.previousCode == 0x04 && draft.proposedCode == 0x05 && !draft.activatedFactoryLayer)
}

@Test func keymapDraftPreservesTheOtherFactoryKeysWhenActivatingALayer() throws {
    let backup = try fixture(fixtureRegions())
    let draft = try KeymapEditDraft.prepare(from: backup, layer: 1, index: 0x75, code: 0xba)
    let bytes = try #require(draft.logicalBank)
    #expect(draft.previousCode == 0x4a && draft.activatedFactoryLayer)
    #expect(bytes[191] == 0xa5 && bytes[0] == 0x03)
    let mapped = try KeymapLayer(bank: .one, data: bytes, accumulator: PagedRead.byteSum(bytes))
    for position in KeymapPosition.all {
        let effective = position.index == 0x75 ? 0xba : position.factoryCode(in: .one)
        #expect(mapped.keys.first { $0.index == position.index }?.layerCode == effective)
    }
}

@Test func keymapDraftSkipsNoOpAndRejectsUnmappedPositions() throws {
    let backup = try fixture(fixtureRegions())
    let noOp = try KeymapEditDraft.prepare(from: backup, layer: 1, index: 0x01, code: 0x35)
    #expect(noOp.logicalBank == nil && !noOp.activatedFactoryLayer)
    #expect(throws: QKError.self) { try KeymapEditDraft.prepare(from: backup, layer: 1, index: 191, code: 0x29) }
    #expect(throws: QKError.self) { try KeymapEditDraft.prepare(from: backup, layer: 4, index: 1, code: 0x29) }
}

@Test func keymapWritePlanRetainsAllNineWritablePagesExceptForTheEdit() throws {
    let regions = fixtureRegions().enumerated().map { index, region in
        let growth = index < 4 ? 448 : 64
        var bytes = region.bytes + Data(count: region.name == "macros" ? 0 : growth)
        if index == 0 {
            bytes[0x38] = 4
            bytes[191] = 0xa5
            bytes[192] = 0x7e
            bytes[575] = 0x27
            bytes[576] = 0xff
        }
        return BackedUpRegion(name: region.name, flashAddress: region.flashAddress,
            page: .init(bytes: bytes, accumulator: PagedRead.byteSum(bytes)))
    }
    let backup = try fixture(regions, version: 3)
    let plan = try KeymapWritePlan.prepare(from: backup, layer: 0, index: 0x38, code: 5)
    #expect(plan.flashAddress == 0x9400 && plan.affectedSectorBytes == 1024 && plan.capturedWritableBytes == 576)
    #expect(plan.capturedBytesChangedByEraseOutsideWriteRange == 63 && plan.uncapturedBytesInAffectedSector == 384)
    #expect(plan.reports.count == 12)
    #expect(plan.reports.prefix(2).map { $0.bytes[1] } == [0x18, 0x11])
    #expect(plan.reports[1].bytes[8] == 9)
    let dataPages = plan.reports.filter { $0.reportID == 0 }
    #expect(dataPages.count == 9 && dataPages.allSatisfy { $0.bytes.count == 64 })
    var expected = Data(regions[0].bytes.prefix(576))
    expected[0x38] = 5
    #expect(dataPages.map(\.bytes).reduce(into: Data(), { $0.append($1) }) == expected)
    #expect(plan.reports.last == .control(0x02, sum: PagedRead.byteSum(expected)))

    let noOp = try KeymapWritePlan.prepare(from: backup, layer: 0, index: 0x38, code: 4)
    #expect(noOp.reports.isEmpty && noOp.affectedSectorBytes == 0)
    #expect(noOp.capturedBytesChangedByEraseOutsideWriteRange == 0 && noOp.uncapturedBytesInAffectedSector == 0)
    #expect(noOp.expectedReadbackSHA256 == regions[0].sha256)
    #expect(throws: QKError.self) { try KeymapWritePlan.prepare(from: fixture(fixtureRegions()), layer: 0, index: 0x38, code: 5) }
}

@Test func stockLayoutDraftDistinguishesAnExplicitPlaceholderFromMissingCacheRows() throws {
    let xml = """
        <layout value="30"><keyitems>
          <item key_value="4" fnlayer="1" layoutkeyvalue="256" layoutkeydesc=""/>
          <item key_value="6" fnlayer="3" layoutkeyvalue="259" layoutkeydesc=""/>
          <item key_value="58" fnlayer="1" layoutkeyvalue="42" layoutkeydesc=""/>
        </keyitems><macro macroid="4"/></layout>
        """
    let draft = try OfficialLayoutImportDraft.prepare(layout: Data(xml.utf8), backup: fixture(fixtureRegions()))
    #expect(draft.displayLayout.source == .xml && draft.displayLayout.isoEnter == true)
    #expect(draft.displayLayout.splitBackspace == true && draft.displayLayout.splitLeftShift == true)
    #expect(draft.displayLayout.otherBits == 16)
    #expect(draft.layers.map(\.referenceMarker) == [0xa5, 0xa5, 0xa5, 0xa5])
    #expect(draft.layers.map(\.unknownPositions) == [68, 67, 68, 67])
    #expect(draft.layers[1].unmappedXMLRows == 1 && draft.layers[1].changedKnownPositions == 1)
    let placeholder = try #require(draft.layers[1].positions.first { $0.keyValue == 4 })
    #expect(placeholder.currentCode == 4 && placeholder.predictedCode == 0 && placeholder.inputValue == 256)
    #expect(draft.layers[3].positions.first { $0.keyValue == 6 }?.predictedCode == 3)
    #expect(draft.macros.fileSlots.map(\.requestedSlot) == [4])
    #expect(draft.macros.referenceCacheDestinationID == 0 && draft.macros.referenceCacheComparedToDevice == nil)
    #expect(draft.referenceBoardSettingsSaves == 4)
}

@Test func stockLayoutDraftUsesCacheForOmittedRowsAndForDeviceMacros() throws {
    let xml = """
        <layout><keyitems><item key_value="4" fnlayer="0" layoutkeyvalue="5" layoutkeydesc=""/></keyitems>
        <macro macroid="3"/></layout>
        """
    let snapshot = try ConfigurationBackup.validated(fixture(fixtureRegions()))
    let layout = try OfficialLayout.inspect(Data(xml.utf8))
    let cache = OfficialLayoutCache.ImportBaseline(layoutValue: "2", keys: [
        .init(keyValue: 4, layer: 0, type: 2, value: 70),
        .init(keyValue: 5, layer: 0, type: 2, value: 6),
        .init(keyValue: 22, layer: 0, type: 1, value: 90)
    ], macros: [.init(id: 3, records: [.init(description: "Synthetic action", type: 2, value: 4)])])
    let draft = try OfficialLayoutImportDraft(layout: layout, backup: snapshot, cache: cache)
    #expect(draft.displayLayout.source == .cache && draft.displayLayout.isoEnter == true)
    let keys = Dictionary(uniqueKeysWithValues: draft.layers[0].positions.map { ($0.keyValue, $0) })
    #expect(keys[4]?.predictedCode == 5 && keys[4]?.source == .xml)
    #expect(keys[5]?.predictedCode == 6 && keys[5]?.source == .cache)
    #expect(keys[22]?.predictedCode == 3 && keys[22]?.source == .writerFill)
    #expect(draft.layers.allSatisfy { $0.unknownPositions == 0 })
    #expect(draft.macros.fileSlots.map(\.recordCount) == [0])
    #expect(draft.macros.referenceCacheComparedToDevice?[2].expectedDeviceRecordCount == 1)
    #expect(draft.macros.referenceCacheComparedToDevice?[2].result == .different)
}

@Test func backupVerificationAcceptsBothPublishedVersionOneCoverages() throws {
    let regions = fixtureRegions()
    let legacy = try fixture(Array(regions.prefix(7)))
    let current = try fixture(regions)
    #expect(try ConfigurationBackup.verify(legacy).byteCount == 3968)
    let verified = try ConfigurationBackup.verify(current)
    #expect(verified.byteCount == 5120 && verified.verifiedRegions.count == 9 && !verified.complete)

    let forward = try ConfigurationBackup.compare(legacy, current)
    #expect(forward.addedRegions == ["keyLighting", "bankAC00"] && forward.changedRegions.isEmpty && !forward.identical)
    #expect(try ConfigurationBackup.compare(current, legacy).missingRegions == forward.addedRegions)
    #expect(try ConfigurationBackup.compare(current, fixture(Array(regions.reversed()))).identical)
}

@Test(arguments: [StockWiredFirmware.ansi115, .iso125])
func additionalStockBackupsStayReadOnlyAndReleaseSpecific(firmware: StockWiredFirmware) throws {
    let regions = fixtureRegions().enumerated().map { index, region in
        let nominal = index < 4 ? 576 : region.byteCount
        let prefetch = region.name == "macros" ? 0 : 64
        return BackedUpRegion(name: region.name, flashAddress: region.flashAddress,
                              page: .init(bytes: Data(count: nominal + prefetch), accumulator: 0))
    }
    let ansi = try fixture(regions, version: 3)
    let other = try fixture(regions, version: 3, firmware: firmware)
    let verified = try ConfigurationBackup.verify(other)
    #expect(verified.usbRelease == firmware.rawValue && verified.byteCount == 7168 && !verified.complete)
    #expect(verified.prefetchedPagesOutsideWriteRange == nil)
    #expect(verified.eraseCoverage == nil)
    #expect(try ConfigurationBackup.compare(other, other).identical)
    #expect(throws: QKError.self) { try ConfigurationBackup.compare(ansi, other) }
    #expect(throws: QKError.self) {
        try ConfigurationBackup.verify(fixture(regions, version: 3, firmware: firmware,
                                               fingerprint: StockWiredFirmware.ansi116.descriptorFingerprint))
    }
    #expect(throws: QKError.self) { try ConfigurationBackup.verify(fixture(fixtureRegions(), firmware: firmware)) }

    #expect(try KeymapWritePlan.prepare(from: ansi, layer: 0, index: 0x38, code: 5).flashAddress == 0x9400)
    #expect(throws: QKError.self) { try KeymapWritePlan.prepare(from: other, layer: 0, index: 0x38, code: 5) }
}

@Test func backupComparisonSeparatesSavedBytesAndUnseenPrefetchChanges() throws {
    var regions = fixtureRegions()
    let baseline = try fixture(regions)
    var keymap = regions[0].bytes
    keymap[0x38] = 3
    regions[0] = BackedUpRegion(name: "keymap0", flashAddress: 0x9400, page: PagedRead(bytes: keymap, accumulator: 10))
    regions[6] = BackedUpRegion(name: "macros", flashAddress: 0xa000, page: PagedRead(bytes: regions[6].bytes, accumulator: 11))

    let changes = try ConfigurationBackup.compare(baseline, fixture(regions))
    #expect(changes.changedRegions == ["keymap0"])
    #expect(changes.changedReadAccumulators == ["macros"])
    #expect(!changes.identical)
}

@Test func extendedBackupValidatesBothFormatsAndComparesTheirSharedCoverage() throws {
    let legacyRegions = fixtureRegions()
    let legacy = try fixture(legacyRegions)
    var expanded = legacyRegions
    for index in 0..<4 {
        let region = expanded[index]
        var bytes = region.bytes + Data(count: 384)
        bytes[192] = 10 // The value previously represented only in the legacy accumulator.
        bytes[384] = 20
        expanded[index] = BackedUpRegion(name: region.name, flashAddress: region.flashAddress,
            page: PagedRead(bytes: bytes, accumulator: 33))
    }
    let current = try fixture(expanded, version: 2)
    #expect(try ConfigurationBackup.verify(current).byteCount == 6656)
    #expect(throws: QKError.self) { try ConfigurationBackup.verify(fixture(expanded)) }
    #expect(throws: QKError.self) { try ConfigurationBackup.verify(fixture(legacyRegions, version: 2)) }
    #expect(throws: QKError.self) { try ConfigurationBackup.verify(fixture(Array(expanded.prefix(7)), version: 2)) }

    let forward = try ConfigurationBackup.compare(legacy, current)
    #expect(!forward.identical && forward.changedRegions.isEmpty && forward.changedReadAccumulators.isEmpty)
    #expect(forward.coverageChanges == (0..<4).map { .init(region: "keymap\($0)", beforeBytes: 192, afterBytes: 576) })
    #expect(try ConfigurationBackup.compare(current, legacy).coverageChanges.first?.beforeBytes == 576)

    var modified = expanded[0].bytes
    modified[193] = 1
    expanded[0] = BackedUpRegion(name: "keymap0", flashAddress: 0x9400,
        page: PagedRead(bytes: modified, accumulator: 34))
    let diff = try ConfigurationBackup.compare(legacy, fixture(expanded, version: 2))
    #expect(diff.changedRegions.isEmpty && diff.changedReadAccumulators == ["keymap0"])
    let layout = Data("""
        <layout value="0"><keyitems>
          <item key_value="4" fnlayer="0" layoutkeyvalue="4" layoutkeydesc=""/>
        </keyitems></layout>
        """.utf8)
    #expect(try OfficialLayout.compare(layout, with: current).first?.matchingPositions == 1)
}

@Test func backupVerificationReportsUnrecordedFlashAndOnlyUniquelyInferredPrefetch() throws {
    var regions = fixtureRegions()
    for index in 0..<4 {
        let region = regions[index]
        var bytes = Data(count: 576)
        bytes[0] = 7
        let prefetchSum: UInt32 = [0, 64 * 255, 1, 64 * 255 - 1][index]
        regions[index] = BackedUpRegion(name: region.name, flashAddress: region.flashAddress,
            page: PagedRead(bytes: bytes, accumulator: 7 + prefetchSum))
    }
    let verification = try ConfigurationBackup.verify(fixture(regions, version: 2))
    let gaps = verification.unrecordedMainFlashRanges
    #expect(gaps.count == 10 && gaps.reduce(0) { $0 + $1.byteCount } == 6656)
    #expect(Array(gaps.prefix(2)) == [
        .init(region: "boardSettings", flashAddress: 0x8000, byteCount: 1024, inferredPrefetchedFillByte: nil),
        .init(region: "boardLightingPatterns", flashAddress: 0x8400, byteCount: 1024, inferredPrefetchedFillByte: nil)
    ])
    #expect(gaps.filter { $0.region.hasPrefix("keymap") }.map(\.inferredPrefetchedFillByte) == [0, 255, nil, nil])
    #expect(gaps.first { $0.region == "keymap0" }?.flashAddress == 0x9640)
    #expect(gaps.first { $0.region == "generalSettings" }?.byteCount == 960)
    #expect(!gaps.contains { $0.region == "macros" })

    var legacy = Array(fixtureRegions().prefix(7))
    legacy[6] = BackedUpRegion(name: "macros", flashAddress: 0xa000,
                               page: PagedRead(bytes: Data(count: 3072), accumulator: 0))
    let legacyGaps = try ConfigurationBackup.verify(fixture(legacy)).unrecordedMainFlashRanges
    #expect(legacyGaps.first { $0.region == "keymap0" }?.byteCount == 832)
    #expect(legacyGaps.first { $0.region == "keyLighting" }?.byteCount == 1024)
    #expect(legacyGaps.first { $0.region == "bankAC00" } ==
        .init(region: "bankAC00", flashAddress: 0xac00, byteCount: 1024, inferredPrefetchedFillByte: 0))
}

@Test func capturedPrefetchAddsRawCoverageAndVerifiesTheWholeReturnedSum() throws {
    let versionTwo = fixtureRegions().enumerated().map { index, old in
        let bytes = old.bytes + Data(count: index < 4 ? 384 : 0)
        let extra: UInt32
        switch old.name {
        case "macros": extra = 0
        case "lightingProfile": extra = 64 * 255
        default: extra = 53
        }
        return BackedUpRegion(name: old.name, flashAddress: old.flashAddress,
            page: .init(bytes: bytes, accumulator: PagedRead.byteSum(bytes) + extra))
    }
    let versionThree = versionTwo.map { old in
        guard old.name != "macros" else { return old }
        var tail = Data(repeating: old.name == "lightingProfile" ? 0xff : 0, count: 64)
        if old.name != "lightingProfile" {
            tail[0] = 32
            tail[63] = 21
        }
        return BackedUpRegion(name: old.name, flashAddress: old.flashAddress,
            page: .init(bytes: old.bytes + tail, accumulator: old.endAccumulator))
    }
    let previous = try fixture(versionTwo, version: 2)
    // Use a zero-valued first sector page for the macro prefetch comparison.
    let current = try fixture(versionThree, version: 3)
    let verification = try ConfigurationBackup.verify(current)
    #expect(verification.byteCount == 7168 && verification.verifiedRegions.count == 9 && !verification.complete)
    let gaps = verification.unrecordedMainFlashRanges
    #expect(gaps.reduce(0) { $0 + $1.byteCount } == 6144 && gaps.allSatisfy { $0.inferredPrefetchedFillByte == nil })
    #expect(gaps.first { $0.region == "keymap0" }?.flashAddress == 0x9680)
    #expect(gaps.first { $0.region == "generalSettings" }?.byteCount == 896)
    let unwritablePages = try #require(verification.prefetchedPagesOutsideWriteRange)
    #expect(unwritablePages.count == 8 && unwritablePages.allSatisfy { $0.byteCount == 64 })
    #expect(unwritablePages.filter { $0.bytesDifferentFromErased == 0 }.map(\.region) == ["lightingProfile"])
    #expect(unwritablePages.first == .init(region: "generalSettings", flashAddress: 0x9040,
                                           byteCount: 64, bytesDifferentFromErased: 64))
    #expect(try ConfigurationBackup.verify(previous).prefetchedPagesOutsideWriteRange == nil)
    #expect(try ConfigurationBackup.verify(previous).eraseCoverage == nil)
    let coverage = try #require(verification.eraseCoverage)
    #expect(coverage.map(\.region) == ["keymap0", "keymap1", "keymap2", "keymap3", "lightingProfile", "generalSettings", "macros"])
    #expect(coverage.prefix(4).allSatisfy {
        $0.eraseBytes == 1024 && $0.writableBytes == 576 && $0.uncapturedTailBytes == 384 &&
            $0.knownNonErasedBytesOutsideWriteRange == 64 && $0.status == .nonErasedBytesOutsideWriteRange
    })
    #expect(coverage.first { $0.region == "lightingProfile" } == .init(region: "lightingProfile",
        eraseBytes: 1024, writableBytes: 64, uncapturedTailBytes: 896,
        knownNonErasedBytesOutsideWriteRange: 0, status: .missingSectorTail))
    #expect(coverage.first { $0.region == "generalSettings" }?.status == .nonErasedBytesOutsideWriteRange)
    #expect(coverage.last == .init(region: "macros", eraseBytes: 3072, writableBytes: 3072,
                                   uncapturedTailBytes: 0, knownNonErasedBytesOutsideWriteRange: 0, status: .covered))
    let comparison = try ConfigurationBackup.compare(previous, current)
    #expect(comparison.coverageChanges.count == 8 && comparison.changedRegions.isEmpty &&
            comparison.changedReadAccumulators.isEmpty && !comparison.identical)
    #expect(try ConfigurationBackup.compare(current, previous).coverageChanges.first?.beforeBytes == 640)

    for target in [0, 6] {
        var modified = versionThree
        let old = modified[target]
        modified[target] = BackedUpRegion(name: old.name, flashAddress: old.flashAddress,
            page: .init(bytes: old.bytes, accumulator: old.endAccumulator + 1))
        #expect(throws: QKError.self) { try ConfigurationBackup.verify(fixture(modified, version: 3)) }
    }
}

@Test func backupVerificationRejectsTamperedMetadataAndPayload() throws {
    let regions = fixtureRegions()
    let source = try fixture(regions)
    let dictionary = try #require(JSONSerialization.jsonObject(with: source) as? [String: Any])
    let bankRows = try #require(dictionary["regions"] as? [[String: Any]])
    #expect(throws: QKError.self) { try ConfigurationBackup.verify(Data()) }
    #expect(throws: QKError.self) { try ConfigurationBackup.verify(fixture(regions, complete: true)) }
    #expect(throws: QKError.self) { try ConfigurationBackup.verify(fixture(Array(regions.dropLast()))) }
    #expect(throws: QKError.self) { try ConfigurationBackup.verify(fixture(regions + [regions[0]])) }

    for (field, value): (String, Any) in [("flashAddress", 0x8000), ("byteCount", 200), ("endAccumulator", 20000)] {
        var altered = dictionary
        var rows = bankRows
        rows[0][field] = value
        altered["regions"] = rows
        let data = try JSONSerialization.data(withJSONObject: altered)
        #expect(throws: QKError.self) { try ConfigurationBackup.verify(data) }
    }
    var altered = dictionary
    var rows = bankRows
    var corrupted = regions[0].bytes
    corrupted[0] = 1
    rows[0]["bytes"] = corrupted.base64EncodedString()
    altered["regions"] = rows
    let data = try JSONSerialization.data(withJSONObject: altered)
    #expect(throws: QKError.self) { try ConfigurationBackup.compare(source, data) }
}

@Test func officialLayoutComparisonDistinguishesStoredCodesAndFirmwareDefaults() throws {
    let input = Data("""
        <layout value="0">
          <keyitems>
            <item key_value="4" fnlayer="0" layoutkeyvalue="30" layoutkeydesc=""/>
            <item key_value="74" fnlayer="0" layoutkeyvalue="3" layoutkeydesc=""/>
            <item key_value="76" fnlayer="0" layoutkeyvalue="256" layoutkeydesc=""/>
            <item key_value="230" fnlayer="0" layoutkeyvalue="300" layoutkeydesc=""/>
            <item key_value="65535" fnlayer="0" layoutkeyvalue="7" layoutkeydesc=""/>
            <item key_value="4" fnlayer="1" layoutkeyvalue="4" layoutkeydesc=""/>
          </keyitems>
        </layout>
        """.utf8)
    var regions = fixtureRegions()
    var keymap = regions[0].bytes
    keymap[0x38] = 30
    keymap[191] = 0xa5
    regions[0] = BackedUpRegion(name: "keymap0", flashAddress: 0x9400, page: PagedRead(bytes: keymap, accumulator: 195))
    let layers = try OfficialLayout.compare(input, with: fixture(Array(regions.prefix(7))))
    #expect(layers.count == 4)
    let base = layers[0]
    #expect(base.deviceCodeSource == .storedBank && base.devicePositions == 68)
    #expect(base.matchingPositions == 1 && base.missingPositions == 64)
    #expect(base.otherClientPositions == 1 && base.clientCode256Positions == 1 && base.nonBytePositions == 1)
    let difference = try #require(base.differentPositions.first)
    #expect(difference.keyValue == 74 && difference.deviceCode == 0 && difference.layoutCode == 3)
    #expect(layers[1].deviceCodeSource == .ansi116FactoryReference && layers[1].matchingPositions == 1)
    #expect(throws: QKError.self) { try OfficialLayout.compare(input, with: Data()) }
}

private func storeMacro(slot: Int, offset: Int, records: [UInt8], in bank: inout Data) {
    let entry = (slot - 1) * 4
    bank[entry] = UInt8(truncatingIfNeeded: offset)
    bank[entry + 1] = UInt8(offset >> 8)
    bank[offset] = UInt8(records.count / 4)
    bank.replaceSubrange((offset + 8)..<(offset + 8 + records.count), with: records)
}

func fixtureWithMacroBank(_ bank: Data) throws -> Data {
    var regions = fixtureRegions()
    regions[6] = BackedUpRegion(name: "macros", flashAddress: 0xa000,
        page: PagedRead(bytes: bank, accumulator: PagedRead.byteSum(bank)))
    return try fixture(regions)
}

@Test func officialMacroComparisonMatchesTheOriginalHostEncoding() throws {
    let xml = Data("""
        <layout><keyitems/>
          <macro macroid="1">
            <item desc="A" type="2" value="4"/><item desc="" type="1" value="4660"/>
            <item desc="A" type="3" value="4"/><item desc="" type="4" value="1"/>
            <item desc="" type="1" value="25"/><item desc="" type="5" value="1"/>
          </macro>
          <macro macroid="3">
            <item desc="" type="4" value="2"/><item desc="" type="5" value="2"/>
            <item desc="" type="4" value="3"/><item desc="" type="5" value="3"/>
          </macro>
          <macro macroid="4">
            <item desc="" type="1" value="0"/><item desc="" type="1" value="74565"/>
            <item desc="" type="2" value="260"/><item desc="" type="3" value="516"/>
            <item desc="" type="1" value="65535"/>
          </macro>
          <macro macroid="16"/>
        </layout>
        """.utf8)
    var bank = Data(count: 3072)
    storeMacro(slot: 1, offset: 0x190, records: [
        0, 0, 4, 0xb0, 0x34, 0x12, 0, 0x50, 0, 0, 4, 0x30, 10, 0, 0, 0x50,
        0, 0, 1, 0x90, 25, 0, 0, 0x50, 0, 0, 1, 0x10
    ], in: &bank)
    storeMacro(slot: 3, offset: 0x1b4, records: [
        0, 0, 4, 0x90, 10, 0, 0, 0x50, 0, 0, 4, 0x10, 10, 0, 0, 0x50,
        0, 0, 2, 0x90, 10, 0, 0, 0x50, 0, 0, 2, 0x10
    ], in: &bank)
    storeMacro(slot: 4, offset: 0x1d8, records: [
        0, 0, 0, 0x50, 0x45, 0x23, 0, 0x50, 0, 0, 4, 0xb0, 10, 0, 0, 0x50,
        0, 0, 4, 0x30, 0xff, 0xff, 0, 0x50
    ], in: &bank)
    let slots = try OfficialMacroComparison.compare(xml, with: fixtureWithMacroBank(bank))
    #expect(slots.count == 16)
    #expect(slots.filter { $0.result == .matching }.map(\.slot) == [1, 3, 4, 16])
    #expect(slots.filter { $0.result == .matching }.map(\.expectedDeviceRecordCount) == [7, 7, 6, 0])
    #expect(slots[2].layoutRecordCount == 4 && slots[2].deviceRecordCount == 7)
}

@Test func officialMacroComparisonDistinguishesDifferencesFromUnavailableEvidence() throws {
    let xml = Data("""
        <layout><keyitems/>
          <macro macroid="1"><item desc="A" type="2" value="4"/></macro>
          <macro macroid="2"/>
          <macro macroid="3"><item desc="" type="2" value="4"/><item desc="" type="6" value="1"/></macro>
          <macro macroid="4"><item desc="" type="4" value="4"/></macro>
          <macro macroid="5"/>
        </layout>
        """.utf8)
    var bank = Data(count: 3072)
    storeMacro(slot: 1, offset: 0x190, records: [0, 0, 5, 0xb0], in: &bank)
    storeMacro(slot: 2, offset: 0x19c, records: [0, 0, 4, 0xb0], in: &bank)
    storeMacro(slot: 6, offset: 0x1a8, records: [0, 0, 6, 0xb0], in: &bank)
    bank.replaceSubrange(16..<20, with: [0xff, 0xff, 0xff, 0xff])
    let slots = try OfficialMacroComparison.compare(xml, with: fixtureWithMacroBank(bank))
    #expect(slots[0].result == .different && slots[0].firstDifferentDeviceRecord == 1)
    #expect(slots[1].result == .different && slots[1].firstDifferentDeviceRecord == 1 && slots[1].expectedDeviceRecordCount == 0)
    #expect(slots[2].result == .unsupportedLayoutRecord && slots[2].unsupportedLayoutRecord == 2)
    #expect(slots[3].result == .unsupportedLayoutRecord && slots[3].unsupportedLayoutRecord == 1)
    #expect(slots[4].result == .unrecognizedDeviceSlot && slots[4].deviceRecordCount == nil)
    #expect(slots[5].result == .absentFromLayout && slots[5].deviceRecordCount == 1)
    #expect(throws: QKError.self) { try OfficialMacroComparison.compare(xml, with: Data()) }
}
