import CryptoKit
import Foundation
import Testing
@testable import QKCore

// Synthetic 4×2 GIF with one full frame and three partial frames. Includes
// transparency, restore-previous and restore-background disposal methods.
private let partialGIF = "R0lGODlhBAACAIEAAAAAAP8AAAD/AAAA/yH5BAUFAAAALAAAAAAEAAIAAAIHDMMwDMEwBQAh+QQNBwAAACwBAAAAAgABAAACAhRRACH5BAkLAAAALAMAAQABAAEAAAICXAEAIfkEBQ8AAAAsAAAAAAEAAQAAAgJUAQA7"

@Test func gifStartsPartialOpaqueFramesOverTheLogicalBackground() throws {
    let source = try #require(Data(base64Encoded: """
        R0lGODlhDAAIAIIEAAAAAOAgICBA4CDgQPS4AGC23////6BR4yH5BAQMAAAALAIAAwAEAAMAAAMN
        KCgoKCgoKCgoKCgoCQAh+QQEDAAAACwEAAAABQADAAADEBgYGBgYGBgYGBgYGBgYGAkAIfkEBAwA
        AAAsAAAAAAEAAQAAAwJ4CQA7
        """, options: .ignoreUnknownCharacters))
    let asset = try ScreenAsset.packGIF(source)
    let pixels = asset.bytes[256..<(256 + ScreenAsset.frameBytes)]
    #expect(SHA256.hash(data: pixels).hex == "c0e12d9a9b5ac0c729994feb642f90f556ec4628bfb3511a8921efe62b54c9b0")
    let edited = try ScreenTimelineEdit.prepare(input: .gif(source), edits: Data("[]".utf8),
        relativeTo: FileManager.default.temporaryDirectory)
    #expect(edited.bytes == asset.bytes)
}

@Test func gifRestoresLocalPaletteOrWhiteAccordingToTheDisposedFrame() throws {
    var source = try #require(Data(base64Encoded: """
        R0lGODlhDAAIAIIEAAAAAOAgICBA4CDgQPS4AGC23////6BR4yH5BAQMAAAALAAAAAAMAAgA
        AANhKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgo
        KCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoCQAh+QQJDAAE
        ACwDAAIABAADAIIAAADtkFCrMTqiyOSAINAUZwD19fUVKK8DDQg4aBh4KFgIaBhIeAkAIfkE
        BAwAAAAsAAAAAAEAAQAAAwJ4CQA7
        """, options: .ignoreUnknownCharacters))
    let gif = try ScreenGIF(source)
    let third = try gif.pixels(at: 2)
    #expect(SHA256.hash(data: third).hex == "cf614354590ddb6e0e249962a99aa708fdf4a862a5c842e6720adfa80ac132e8")
    // Editing can request an earlier frame after it has rendered a later frame for color sampling.
    #expect(SHA256.hash(data: try gif.pixels(at: 0)).hex == "9bdf6df2935e62dc8b6c6ae4904e2800fdb73353e46f2fab36b114f6ab88d3d3")
    #expect(try gif.pixels(at: 2) == third)

    let control = try #require(source.range(of: Data([0x21, 0xf9, 4, 9, 12, 0, 4, 0])))
    source[control.lowerBound + 3] = 8 // Restore to background without a transparency index.
    let opaque = try ScreenGIF(source)
    #expect(SHA256.hash(data: try opaque.pixels(at: 2)).hex == "d1ae90dc9251572d3b94138e1064a754906f11924e9ed71e6bff618af33090f0")
}

private func packFixture(_ data: Data, slot: ScreenSlot? = nil) throws -> ScreenAsset {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gif")
    try data.write(to: file, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: file) }
    return try ScreenAsset.packGIF(at: file, slot: slot)
}

private func gifWithFrames(_ count: Int) throws -> Data {
    // Repeat a synthetic single-pixel frame, keeping the header and trailer once.
    let image = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEFAAAALAAAAAABAAEAAAICRAEAOw=="))
    let start = try #require(image.range(of: Data([0x21, 0xf9, 4]))).lowerBound
    var gif = Data(image.prefix(start))
    for _ in 0..<count { gif.append(contentsOf: image[start..<(image.count - 1)]) }
    gif.append(0x3b)
    return gif
}

private func smallPaletteScreenAsset() -> Data {
    var asset = Data(repeating: 0xff, count: 256)
    asset.replaceSubrange(0..<5, with: [4, 25, 35, 55, 75])
    let colors: [[UInt8]] = [[0x00, 0xf8], [0xe0, 0x07], [0x1f, 0x00], [0xff, 0xff]]
    for color in colors {
        for _ in 0..<(124 * 124) { asset.append(contentsOf: color) }
    }
    asset.append(Data(repeating: 0xff, count: 31 * 4096 - asset.count))
    return asset
}

@Test func screenTimelineEditChangesTheVisibleFrameDelayAndPreservesThePackedBytes() throws {
    var fixture = smallPaletteScreenAsset()
    fixture[200] = 0x25
    fixture[fixture.count - 1] = 0x7d
    let directory = FileManager.default.temporaryDirectory
    let empty = try ScreenTimelineEdit.prepare(input: .packed(fixture), edits: Data("[]".utf8), relativeTo: directory)
    #expect(empty.bytes == fixture)
    let edits = Data(#"[{"op":"delay","frame":1,"milliseconds":90}]"#.utf8)
    let edited = try ScreenTimelineEdit.prepare(input: .packed(fixture), edits: edits, relativeTo: directory, slot: .three)
    var expected = fixture
    expected[4] = 45
    #expect(edited.bytes == expected)
    #expect(edited.summary.asset.storedDelayCodes == [25, 35, 55, 45])
    #expect(edited.summary.steadyFrameMilliseconds == [90, 50, 70, 110])
    let typingSlot = try ScreenTimelineEdit.prepare(input: .packed(fixture), edits: edits, relativeTo: directory, slot: .one)
    #expect(typingSlot.bytes == expected && typingSlot.summary.timing == .typingSpeed)
    #expect(typingSlot.summary.steadyFrameMilliseconds == nil)
}

@Test func screenTimelineReordersCompositedPixelsByInsertionDuplicationAndDeletion() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let picture = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGP4DwQACfsD/fteaysAAAAASUVORK5CYII="))
    try picture.write(to: directory.appendingPathComponent("tile.png"))
    let gif = try #require(Data(base64Encoded: partialGIF))
    let before = try ScreenAsset.packGIF(gif)
    let recipe = """
        [
          {"op":"delay","frame":1,"milliseconds":90},
          {"op":"insert","before":2,"file":"tile.png","milliseconds":120},
          {"op":"duplicate","frame":2},
          {"op":"delete","frame":4},
          {"op":"delay","frame":4,"milliseconds":100},
          {"op":"undo"}
        ]
        """
    let edited = try ScreenTimelineEdit.prepare(input: .gif(gif), edits: Data(recipe.utf8), relativeTo: directory, slot: .three)
    #expect(edited.summary.steadyFrameMilliseconds == [90, 120, 120, 110, 150])
    #expect(edited.summary.asset.storedDelayCodes == [60, 60, 55, 75, 45])
    func pixels(_ frame: Int, in asset: Data) -> Data {
        let start = 256 + frame * 30_752
        return asset[start..<(start + 30_752)]
    }
    #expect(pixels(0, in: edited.bytes) == pixels(0, in: before.bytes))
    #expect(pixels(1, in: edited.bytes) == Data(repeating: 255, count: 30_752))
    #expect(pixels(1, in: edited.bytes) == pixels(2, in: edited.bytes))
    #expect(pixels(3, in: edited.bytes) == pixels(2, in: before.bytes))
    #expect(pixels(4, in: edited.bytes) == pixels(3, in: before.bytes))
}

@Test func screenTimelineCanReplaceUnsupportedSourceTimingAndTrimToTheDeviceLimit() throws {
    let directory = FileManager.default.temporaryDirectory
    var gif = try #require(Data(base64Encoded: partialGIF))
    let control = try #require(gif.range(of: Data([0x21, 0xf9, 4])))
    gif[control.lowerBound + 4] = 100
    #expect(throws: QKError.self) { try ScreenTimelineEdit.prepare(input: .gif(gif), edits: Data("[]".utf8), relativeTo: directory) }
    let existing = try gifWithFrames(129)
    let trim = Data(#"[{"op":"delete","frame":129},{"op":"delay-all","milliseconds":80}]"#.utf8)
    let edited = try ScreenTimelineEdit.prepare(input: .gif(existing), edits: trim, relativeTo: directory, slot: .three)
    #expect(edited.summary.asset.frames == 128)
    #expect(edited.summary.asset.storedDelayCodes == Array(repeating: 40, count: 128))
    let valid = try ScreenTimelineEdit.prepare(input: .gif(gif), edits: Data(#"[{"op":"delay-all","milliseconds":80}]"#.utf8),
                                               relativeTo: directory)
    #expect(valid.summary.steadyFrameMilliseconds == [80, 80, 80, 80])
    #expect(throws: QKError.self) { try ScreenTimelineEdit.prepare(input: .gif(existing), edits: trim, relativeTo: directory, slot: .one) }
}

@Test func screenTimelineResetReturnsToTheSourceAndRejectsInvalidEdits() throws {
    let directory = FileManager.default.temporaryDirectory
    let reset = Data(#"[{"op":"duplicate","frame":1},{"op":"delay-all","milliseconds":300},{"op":"reset"}]"#.utf8)
    let blank = try ScreenTimelineEdit.prepare(input: .blank, edits: reset, relativeTo: directory)
    #expect(blank.summary.asset.frames == 1 && blank.summary.steadyFrameMilliseconds == [100])
    #expect(blank.bytes[256..<(256 + 30_752)].allSatisfy { $0 == 0 })
    for invalid in [
        #"[{"op":"delete","frame":1}]"#,
        #"[{"op":"duplicate","frame":0}]"#,
        #"[{"op":"delay-all","milliseconds":31}]"#,
        #"[{"op":"delay-all","milliseconds":511}]"#,
        #"[{"op":"undo"}]"#
    ] {
        #expect(throws: QKError.self) {
            try ScreenTimelineEdit.prepare(input: .blank, edits: Data(invalid.utf8), relativeTo: directory)
        }
    }
}

@Test func screenAssetHasTheObservedHeaderAndCompositesPartialFrames() throws {
    let asset = try packFixture(#require(Data(base64Encoded: partialGIF)))
    let summary = asset.summary
    #expect(summary.width == 124 && summary.height == 124 && summary.frames == 4)
    #expect(summary.logicalBytes == 123_264 && summary.blockCount == 31 && asset.bytes.count == 126_976)
    #expect(summary.destination == nil)
    #expect(summary.sourceDelayMilliseconds == [50, 70, 110, 150])
    #expect(summary.storedDelayCodes == [35, 55, 75, 25])
    #expect(asset.bytes.prefix(5) == Data([4, 35, 55, 75, 25]))
    #expect(asset.bytes[5..<256].allSatisfy { $0 == 0xff })
    #expect(asset.bytes.suffix(asset.bytes.count - summary.logicalBytes).allSatisfy { $0 == 0xff })
    #expect(asset.bytes[4096..<4098] == Data([0, 0]))

    func pixel(_ x: Int, _ y: Int, frame: Int) -> UInt16 {
        let offset = 256 + frame * 30_752 + (y * 124 + x) * 2
        return UInt16(asset.bytes[offset]) | UInt16(asset.bytes[offset + 1]) << 8
    }
    #expect(pixel(15, 46, frame: 0) == 0xf800) // red, top row
    #expect(pixel(47, 77, frame: 0) == 0)      // transparent, bottom row
    #expect(pixel(15, 15, frame: 1) == 0)      // letterbox
    #expect(pixel(46, 46, frame: 1) == 0x07e0) // center of the green patch
    #expect(pixel(47, 46, frame: 1) == 0x07a0) // smooth transition at its edge
    #expect(pixel(78, 46, frame: 1) == 0xf800) // transparent delta retains red
    #expect(pixel(47, 46, frame: 2) == 0xf800) // prior contents restored
    #expect(pixel(108, 77, frame: 2) == 0x001f) // blue partial frame
    #expect(pixel(108, 77, frame: 3) == 0)     // blue rectangle cleared
    #expect(pixel(15, 46, frame: 3) == 0x07e0)

    // The reference emitted all four frames when a comment kept the input reader from hitting EOF early.
    let referenceHashes = [
        "1c94dc3cccc1effec3ef60bd8ab2bb38f0e67c64689640f039d5199f6aec8cb3",
        "50cfe7e67577555a01f9a4a7d66c6bc1c0e0f02a589b46936430a7b21ee2f2fa",
        "30f14489503fb0a15772a2259221fbd9b18de6219451006d9a351342aed9a2b1",
        "1da83f08a18b15799825bce51efb5fcf2ba54a078168b75b7be175ef97827f91"
    ]
    let hashes = (0..<summary.frames).map { index in
        let offset = 256 + index * summary.frameBytes
        return SHA256.hash(data: asset.bytes[offset..<(offset + summary.frameBytes)]).hex
    }
    #expect(hashes == referenceHashes)
}

@Test(arguments: [
    ("R0lGODlhDQAFAIIAAAAAAP8AAAAA/wD/AP//AH+dz////0ahWiH5BAQMAAAALAAAAAANAAUAAANCCFgoaFgISBgoaBhICDgYeGgoKBh4GEgISHhoGEgoOEgoGEhoeEhoGFhYKAgoODg4CChIWEhYaGgYCAgYaGhYSEgJADs=",
     "b3eb5cdf6261ffac39ee8ff19f726e2c5cd763e0d001ece2413832a7c1150c7c"), // Odd padding and two aspect fits.
    ("R0lGODlhgAABAIIAAAAAAP8AAAAA/wD/AP//AH+dz////0ahWiH5BAQMAAAALAAAAACAAAEAAAOBCFgoaFgISBgoaBhICFgoaFgISBgoaBhICFgoaFgISBgoaBhICFgoaFgISBgoaBhICFgoaFgISBgoaBhICFgoaFgISBgoaBhICFgoaFgISBgoaBhICFgoaFgISBgoaBhICFgoaFgISBgoaBhICFgoaFgISBgoaBhICFgoaFgISBgJADs=",
     "4e8ad13cb1d469c8c7b711671fec80d682ca42f60054d4e00de0f566991f4b03") // Downsample a single row.
]) func screenAssetMatchesReferenceAspectFitAndDownsampling(gif: String, pixelSHA256: String) throws {
    let asset = try packFixture(#require(Data(base64Encoded: gif)))
    #expect(asset.summary.frames == 1)
    #expect(SHA256.hash(data: asset.bytes[256..<(256 + asset.summary.frameBytes)]).hex == pixelSHA256)
}

@Test func screenAssetReportsUnsupportedDelaysAndPreservesShortDelayCodes() throws {
    var source = try #require(Data(base64Encoded: partialGIF))
    let control = try #require(source.range(of: Data([0x21, 0xf9, 4])))
    source[control.lowerBound + 4] = 2 // 20 ms produces 10, then the observed firmware uses 25.
    let asset = try packFixture(source)
    #expect(asset.summary.storedDelayCodes.last == 10 && asset.summary.firmwareCounterPresets.last == 25)
    #expect(asset.summary.nominalFixedPlaybackMilliseconds == [50, 70, 110, 150])
    source[control.lowerBound + 4] = 100 // 1 s is not representable in this single-frame encoding.
    #expect(throws: QKError.self) { try packFixture(source) }
    #expect(throws: QKError.self) { try packFixture(Data("not a gif".utf8)) }
}

@Test func packedScreenAssetInspectionUsesStoredDelaysAndVerifiesTheOriginalBytes() throws {
    let asset = try packFixture(#require(Data(base64Encoded: partialGIF)), slot: .one)
    let inspected = try ScreenAsset.inspect(asset.bytes, slot: .one)
    #expect(inspected.sourceDelayMilliseconds == nil)
    #expect(inspected.storedDelayCodes == asset.summary.storedDelayCodes)
    #expect(inspected.firmwareCounterPresets == [35, 55, 75, 25])
    #expect(inspected.frames == 4 && inspected.logicalBytes == 123_264 && inspected.blockCount == 31)
    #expect(inspected.sha256 == asset.summary.sha256)
    #expect(inspected.destination?.endAddressExclusive == asset.summary.destination?.endAddressExclusive)
    #expect(inspected.destination?.usesTypingSpeed == true)

    var modified = asset.bytes
    modified[1] = 12
    let shortDelay = try ScreenAsset.inspect(modified)
    #expect(shortDelay.storedDelayCodes.first == 12 && shortDelay.firmwareCounterPresets.first == 25)
    #expect(shortDelay.sha256 != inspected.sha256)
}

@Test func screenGIFPackingAndEditingAgreeWithThePreviewTiming() throws {
    let source = try #require(Data(base64Encoded: partialGIF))
    let packed = try packFixture(source, slot: .two)
    let edited = try ScreenTimelineEdit.prepare(input: .gif(source), edits: Data("[]".utf8),
        relativeTo: FileManager.default.temporaryDirectory, slot: .two)
    #expect(packed.bytes == edited.bytes)
    let exported = try ScreenAsset.exportGIF(packed.bytes, slot: .two)
    #expect(exported.summary.nominalPlaybackDelayMilliseconds == packed.summary.sourceDelayMilliseconds)
    #expect(exported.summary.gifDelayMilliseconds == [50, 70, 110, 150])
    let repacked = try ScreenAsset.packGIF(exported.bytes, slot: .two)
    #expect(repacked.summary.sourceDelayMilliseconds == [50, 70, 110, 150])
    #expect(repacked.summary.storedDelayCodes == packed.summary.storedDelayCodes)
}

@Test func screenGIFExportKeepsFrameOrderAndUsesFirmwareTimingAtGIFPrecision() throws {
    var fixture = smallPaletteScreenAsset()
    fixture[1] = 12
    fixture[2] = 31
    let exported = try ScreenAsset.exportGIF(fixture, slot: .one)
    #expect(exported.bytes.prefix(6) == Data("GIF89a".utf8))
    #expect(exported.summary.input.storedDelayCodes == [12, 31, 55, 75])
    #expect(exported.summary.nominalPlaybackDelayMilliseconds == [150, 50, 62, 110])
    #expect(exported.summary.gifDelayMilliseconds == [150, 50, 60, 110])
    #expect(exported.summary.input.destination?.displaySlot == 1)
    #expect(exported.summary.simulatedPressesPerSecond == nil)

    let reimported = try packFixture(exported.bytes)
    #expect(reimported.summary.sourceDelayMilliseconds == [150, 50, 60, 110])
    #expect(reimported.bytes.dropFirst(256) == fixture.dropFirst(256))
    #expect(throws: QKError.self) { try ScreenAsset.exportGIF(fixture.dropLast()) }
}

@Test func screenGIFExportModelsTheFirstSlotsTypingSpeed() throws {
    let asset = smallPaletteScreenAsset()
    let cases: [(UInt8, Int, Int)] = [
        (0, 500, 500), (1, 166, 170), (3, 166, 170), (4, 82, 80), (6, 82, 80),
        (7, 62, 60), (9, 62, 60), (10, 50, 50), (21, 50, 50), (255, 50, 50)
    ]
    for (presses, nominal, rounded) in cases {
        let exported = try ScreenAsset.exportGIF(asset, slot: .one, simulatedPressesPerSecond: presses)
        #expect(exported.summary.simulatedPressesPerSecond == presses)
        #expect(exported.summary.nominalPlaybackDelayMilliseconds == Array(repeating: nominal, count: 4))
        #expect(exported.summary.gifDelayMilliseconds == Array(repeating: rounded, count: 4))
        if presses == 4 {
            let reimported = try packFixture(exported.bytes)
            #expect(reimported.summary.sourceDelayMilliseconds == [80, 80, 80, 80])
            #expect(reimported.bytes.dropFirst(256) == asset.dropFirst(256))
        }
    }
    #expect(throws: QKError.self) { try ScreenAsset.exportGIF(asset, simulatedPressesPerSecond: 4) }
    #expect(throws: QKError.self) { try ScreenAsset.exportGIF(asset, slot: .two, simulatedPressesPerSecond: 4) }
}

@Test func packedScreenAssetInspectionRejectsTruncationInvalidFramesAndSlotOverlap() throws {
    let asset = try packFixture(gifWithFrames(69))
    #expect(try ScreenAsset.inspect(asset.bytes, slot: .three).frames == 69)
    #expect(throws: QKError.self) { try ScreenAsset.inspect(asset.bytes, slot: .one) }
    #expect(throws: QKError.self) { try ScreenAsset.inspect(asset.bytes.dropLast()) }
    #expect(throws: QKError.self) { try ScreenAsset.inspect(asset.bytes + Data(repeating: 0xff, count: 4096)) }
    var invalidHeader = asset.bytes
    for count: UInt8 in [0, 129] {
        invalidHeader[0] = count
        #expect(throws: QKError.self) { try ScreenAsset.inspect(invalidHeader) }
    }
    #expect(throws: QKError.self) { try ScreenAsset.inspect(Data()) }
}

@Test func screenSlotOneRejectsCrossingTheNextSlotBeforePacking() throws {
    let asset = try packFixture(gifWithFrames(68), slot: .one)
    let destination = try #require(asset.summary.destination)
    #expect(asset.summary.blockCount == 511)
    #expect(destination.displaySlot == 1 && destination.chipSelect == 0)
    #expect(destination.startAddress == 0x2e0000 && destination.endAddressExclusive == 0x4df000)
    #expect(destination.nextKnownSlotStart == 0x4e0000)
    #expect(throws: QKError.self) { try packFixture(gifWithFrames(69), slot: .one) }
}

@Test func screenSlotThreeFitsTheFormatLimitBeforeItsNextKnownSlot() throws {
    let asset = try packFixture(gifWithFrames(128), slot: .three)
    let destination = try #require(asset.summary.destination)
    #expect(asset.summary.blockCount == 962)
    #expect(destination.displaySlot == 3 && destination.chipSelect == 1)
    #expect(destination.startAddress == 0 && destination.endAddressExclusive == 0x3c2000)
    #expect(destination.nextKnownSlotStart == 0x800000)
    #expect(ScreenSlot.two.nextKnownSlotStart == nil && ScreenSlot.four.nextKnownSlotStart == nil)
}
