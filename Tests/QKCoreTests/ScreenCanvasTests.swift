import Foundation
import Testing
@testable import QKCore

private func editCanvas(_ recipe: String, input: ScreenTimelineInput = .blank) throws -> ScreenTimelineEdit {
    try ScreenTimelineEdit.prepare(input: input, edits: Data(recipe.utf8), relativeTo: FileManager.default.temporaryDirectory)
}

private func pixel(_ asset: Data, _ x: Int, _ y: Int, frame: Int = 0) -> UInt16 {
    let offset = ScreenAsset.headerSize + frame * ScreenAsset.frameBytes + (y * ScreenAsset.side + x) * 2
    return UInt16(asset[offset]) | UInt16(asset[offset + 1]) << 8
}

private func canvasFrame(_ asset: Data, at index: Int) -> Data {
    let offset = ScreenAsset.headerSize + index * ScreenAsset.frameBytes
    return asset[offset..<(offset + ScreenAsset.frameBytes)]
}

@Test func screenCanvasDrawsTheThreePenWidthsInTopLeftCoordinates() throws {
    let asset = try editCanvas("""
        [
          {"op":"draw","frame":1,"points":[{"x":0,"y":14},{"x":60,"y":14}],"color":"#ff0000","brush":"fine"},
          {"op":"draw","frame":1,"points":[{"x":0,"y":45},{"x":60,"y":45}],"color":"00FF00","brush":"medium"},
          {"op":"draw","frame":1,"points":[{"x":0,"y":82},{"x":60,"y":82}],"color":"0000ff","brush":"thick"}
        ]
        """)
    #expect(pixel(asset.bytes, 30, 14) == 0xf800)
    #expect(pixel(asset.bytes, 30, 45) == 0x07e0)
    #expect(pixel(asset.bytes, 30, 82) == 0x001f)
    #expect(pixel(asset.bytes, 0, 82) != 0)
    #expect(pixel(asset.bytes, 61, 82) == 0 && pixel(asset.bytes, 30, 123) == 0)
    let coverage = [14, 45, 82].map { row in
        (row - 6...row + 6).count { pixel(asset.bytes, 30, $0) != 0 }
    }
    #expect(coverage[0] < coverage[1] && coverage[1] < coverage[2])
    #expect(asset.summary.steadyFrameMilliseconds == [100])
}

@Test func screenCanvasEraserKeepsTheCompositedColorFromItsStartingPixel() throws {
    let original = """
        {"op":"draw","frame":1,"points":[{"x":4,"y":15},{"x":25,"y":15}],"color":"ff0000","brush":"thick"},
        {"op":"draw","frame":1,"points":[{"x":60,"y":15},{"x":80,"y":15}],"color":"00ff00","brush":"thick"}
        """
    let erase = """
        {"op":"erase","frame":1,"points":[{"x":10,"y":15},{"x":40,"y":15},{"x":91,"y":15}],"brush":"fine"}
        """
    let painted = try editCanvas("[\(original),\(erase)]")
    #expect(pixel(painted.bytes, 70, 15) == 0xf800 && pixel(painted.bytes, 70, 17) == 0x07e0)
    #expect(pixel(painted.bytes, 40, 15) == 0xf800 && pixel(painted.bytes, 86, 15) == 0xf800)
    #expect(pixel(painted.bytes, 91, 20) == 0)
    let preErase = try editCanvas("[\(original)]")
    let undone = try editCanvas("[\(original),\(erase),{\"op\":\"undo\"}]")
    #expect(undone.bytes == preErase.bytes)
    // Sampling across command invocations also sees the packed source's restored color channels.
    let fromPacked = try editCanvas("[\(erase)]", input: .packed(preErase.bytes))
    #expect(pixel(fromPacked.bytes, 70, 15) == 0xf800)
}

@Test func screenCanvasMovesAndResizesOnlyTheNamedTextOnTheSelectedFrame() throws {
    let insertion = """
        {"op":"text","frame":1,"id":"title","content":"QK 屏","fontSize":12,"color":"ffffff","origin":{"x":8,"y":10}}
        """
    let moved = try editCanvas("""
        [
          \(insertion),
          {"op":"duplicate","frame":1},
          {"op":"move-text","frame":1,"id":"title","origin":{"x":45,"y":47}},
          {"op":"resize-text","frame":1,"id":"title","wheelSteps":6}
        ]
        """)
    let direct = try editCanvas("""
        [{"op":"text","frame":1,"id":"direct","content":"QK 屏","fontSize":24,"color":"ffffff","origin":{"x":45,"y":47}}]
        """)
    let initial = try editCanvas("[\(insertion)]")
    #expect(canvasFrame(moved.bytes, at: 0) == canvasFrame(direct.bytes, at: 0))
    #expect(canvasFrame(moved.bytes, at: 1) == canvasFrame(initial.bytes, at: 0))
    #expect((0..<45).allSatisfy { row in (0..<124).allSatisfy { pixel(moved.bytes, $0, row) == 0 } })
    #expect((47..<72).contains { row in (45..<112).contains { pixel(moved.bytes, $0, row) != 0 } })
    #expect((10..<27).contains { row in (8..<54).contains { pixel(moved.bytes, $0, row, frame: 1) != 0 } })

    let minimum = try editCanvas("[\(insertion),{\"op\":\"resize-text\",\"frame\":1,\"id\":\"title\",\"wheelSteps\":\(Int.min)}]")
    let sizeTwo = try editCanvas("[\(insertion),{\"op\":\"resize-text\",\"frame\":1,\"id\":\"title\",\"fontSize\":2}]")
    #expect(minimum.bytes == sizeTwo.bytes)
    let fromLarge = try editCanvas("""
        [
          \(insertion),
          {"op":"resize-text","frame":1,"id":"title","fontSize":74},
          {"op":"resize-text","frame":1,"id":"title","wheelSteps":-2}
        ]
        """)
    let sizeFiftyEight = try editCanvas("[\(insertion),{\"op\":\"resize-text\",\"frame\":1,\"id\":\"title\",\"fontSize\":58}]")
    #expect(fromLarge.bytes == sizeFiftyEight.bytes)
}

@Test func screenCanvasRejectsBrokenOperationsAndKeepsOtherPackedBytes() throws {
    let edit = """
        [{"op":"draw","frame":1,"points":[{"x":5,"y":5},{"x":20,"y":5}],"color":"ff0000"}]
        """
    var original = try editCanvas(#"[{"op":"duplicate","frame":1}]"#).bytes
    original[230] = 37
    original[original.count - 1] = 89
    let edited = try editCanvas(edit, input: .packed(original)).bytes
    #expect(edited.prefix(256) == original.prefix(256))
    #expect(edited.dropFirst(256 + ScreenAsset.frameBytes) == original.dropFirst(256 + ScreenAsset.frameBytes))
    #expect(pixel(edited, 10, 5) == 0xf800)
    let reset = try editCanvas(String(edit.dropLast()) + ",{\"op\":\"reset\"}]", input: .packed(original))
    #expect(reset.bytes == original)
    for recipe in [
        #"[{"op":"draw","frame":1,"points":[{"x":124,"y":5},{"x":20,"y":5}],"color":"ff0000"}]"#,
        #"[{"op":"erase","frame":1,"points":[{"x":3,"y":8}]}]"#,
        #"[{"op":"draw","frame":1,"points":[{"x":3,"y":8},{"x":4,"y":8}],"color":"+abcd1"}]"#,
        #"[{"op":"text","frame":1,"id":"title","content":"x","fontSize":2147483648,"color":"ffffff"}]"#,
        #"[{"op":"move-text","frame":1,"id":"missing","origin":{"x":5,"y":5}}]"#
    ] {
        #expect(throws: QKError.self) { try editCanvas(recipe) }
    }
}
