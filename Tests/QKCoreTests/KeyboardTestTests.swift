import AppKit
import Carbon.HIToolbox
import CryptoKit
import IOKit.hidsystem
import Testing
@testable import QKCore

@MainActor
private func keyEvent(_ type: NSEvent.EventType, _ keyCode: Int,
                      flags: NSEvent.ModifierFlags = [], repeatKey: Bool = false,
                      timestamp: TimeInterval = 0) throws -> NSEvent {
    try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: timestamp, windowNumber: 0,
        context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: repeatKey, keyCode: UInt16(keyCode)))
}

@Test func nativeKeyCodesMatchTheReferenceTestView() {
    let mapped = Data((0...0x7f).map { MacKeyCode.byVirtualKey[$0] ?? 0 })
    #expect(MacKeyCode.byVirtualKey.count == 104)
    #expect(SHA256.hash(data: mapped).hex == "a473befa3e3066cc6e9f0cd38465da2fe7dadb8fe0e50fa7c1545f3100709781")
    #expect(SHA256.hash(data: Data(KeyboardTestSession.keyCodes)).hex ==
        "8a894cf43a1c2c264c7f8ba8e867c64f0fd6fc5202f41ee8e4ea7c87272f7f6a")
}

@Test @MainActor func syntheticNativeEventsMatchPressedAndCheckedFlags() throws {
    var test = KeyboardTestSession()
    test.setActive(true)
    for virtualKey in 0...0x7f {
        let expected = Set([MacKeyCode.byVirtualKey[virtualKey]].compactMap { $0 })
        let down = try keyEvent(.keyDown, virtualKey)
        let up = try keyEvent(.keyUp, virtualKey)
        let handledDown = test.handle(down)
        #expect(handledDown == !expected.isEmpty)
        #expect(test.pressed == expected)
        #expect(test.checked.isEmpty)
        let handledUp = test.handle(up)
        #expect(handledUp == !expected.isEmpty)
        #expect(test.pressed.isEmpty)
        #expect(test.checked == expected)
        test.clearChecks()
    }
    let unsupported = try #require(NSEvent.otherEvent(with: .applicationDefined, location: .zero,
        modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0))
    let handledUnsupported = test.handle(unsupported)
    #expect(!handledUnsupported)
}

@Test @MainActor func testPageClearsChecksAndStopsAcceptingEventsWhenUnfocused() throws {
    var test = KeyboardTestSession()
    let pressA = try keyEvent(.keyDown, kVK_ANSI_A)
    let releaseA = try keyEvent(.keyUp, kVK_ANSI_A)
    let pressB = try keyEvent(.keyDown, kVK_ANSI_B)
    let releaseB = try keyEvent(.keyUp, kVK_ANSI_B)
    let repeatA = try keyEvent(.keyDown, kVK_ANSI_A, repeatKey: true)

    let hiddenPress = test.handle(pressA)
    let hiddenRelease = test.handle(releaseA)
    #expect(!hiddenPress)
    #expect(!hiddenRelease)
    test.setActive(true)
    test.handle(releaseA)
    #expect(test.checked == [0x04])
    test.handle(pressA)
    test.handle(repeatA)
    #expect(test.pressed == [0x04])
    #expect(test.checked.isEmpty)
    test.handle(releaseA)
    test.handle(pressB)
    test.clearChecks()
    #expect(test.pressed == [0x05])
    #expect(test.checked.isEmpty)
    test.handle(releaseB)
    #expect(test.checked == [0x05])

    test.handle(pressA)
    test.setActive(false)
    #expect(test.pressed.isEmpty)
    let unfocusedRelease = test.handle(releaseA)
    #expect(!unfocusedRelease)
    #expect(test.checked == [0x05])
}

@Test @MainActor func nativeModifierEventsKeepBothSidesDistinct() throws {
    var test = KeyboardTestSession()
    test.setActive(true)
    let left = NSEvent.ModifierFlags(rawValue: UInt(NX_DEVICELSHIFTKEYMASK))
    let right = NSEvent.ModifierFlags(rawValue: UInt(NX_DEVICERSHIFTKEYMASK))
    test.handle(try keyEvent(.flagsChanged, kVK_Shift, flags: [.shift, left]))
    test.handle(try keyEvent(.flagsChanged, kVK_RightShift, flags: [.shift, left, right]))
    #expect(test.pressed == [0xa1, 0xa5])
    test.handle(try keyEvent(.flagsChanged, kVK_Shift, flags: [.shift, right]))
    #expect(test.pressed == [0xa5])
    #expect(test.checked == [0xa1])
    test.handle(try keyEvent(.flagsChanged, kVK_RightShift))
    #expect(test.pressed.isEmpty)
    #expect(test.checked == [0xa1, 0xa5])
}

@Test @MainActor func nativeCapsLockAndGroupOnlyFlagsAreHandled() throws {
    var test = KeyboardTestSession()
    test.setActive(true)
    test.handle(try keyEvent(.flagsChanged, kVK_CapsLock, flags: .capsLock))
    #expect(test.pressed == [0x39])
    test.handle(try keyEvent(.flagsChanged, kVK_CapsLock))
    #expect(test.checked == [0x39])
    test.handle(try keyEvent(.flagsChanged, kVK_Option, flags: .option))
    test.handle(try keyEvent(.flagsChanged, kVK_RightOption, flags: .option))
    test.handle(try keyEvent(.flagsChanged, kVK_Option, flags: .option))
    #expect(test.pressed == [0xa6])
    #expect(test.checked == [0x39, 0xa2])
    let function = try keyEvent(.flagsChanged, kVK_Function, flags: .function)
    let handledFunction = test.handle(function)
    #expect(!handledFunction)
}

@Test(arguments: [MacroRecordingMode.recorded, .fixed, .noDelay])
@MainActor func foregroundMacroEventsProduceTheExistingMacroDraft(mode: MacroRecordingMode) throws {
    var recorder = MacroRecordingSession()
    let pressA = try keyEvent(.keyDown, kVK_ANSI_A, timestamp: 10)
    let repeatA = try keyEvent(.keyDown, kVK_ANSI_A, repeatKey: true, timestamp: 10.5)
    let releaseA = try keyEvent(.keyUp, kVK_ANSI_A, timestamp: 11)
    let pressShift = try keyEvent(.flagsChanged, kVK_Shift, flags: .shift, timestamp: 51)
    let releaseShift = try keyEvent(.flagsChanged, kVK_Shift, timestamp: 51)
    let macro = try MacroWritePlan.encode([.init(id: 3, records: [.init(description: "16", type: 1, value: 16)])])
    let fullBank = macro + Data(repeating: 0xff, count: MacroBankFormat.bankBytes - macro.count)
    let backup = try fixtureWithMacroBank(fullBank)

    let inactive = recorder.handle(pressA)
    #expect(!inactive && recorder.eventCount == 0)
    #expect(throws: QKError.self) { try recorder.draft(slot: 16, backup: backup, timing: mode) }
    recorder.start()
    recorder.handle(pressA)
    recorder.start()
    recorder.handle(repeatA)
    let earlier = recorder.handle(pressA)
    let unknown = recorder.handle(try keyEvent(.keyDown, kVK_F14, timestamp: 10.75))
    recorder.handle(releaseA)
    recorder.handle(pressShift)
    recorder.handle(releaseShift)
    recorder.stop()
    let stopped = recorder.handle(releaseA)
    #expect(!earlier && unknown && !stopped && recorder.eventCount == 6)

    let draft = try recorder.draft(slot: 16, backup: backup, timing: mode, milliseconds: mode == .fixed ? 12 : nil)
    let saved = try MacroWritePlan.expectedBank(afterWriting: draft.plan.writePayload, over: fullBank)
    let records = try #require(MacroSummary(saved, includeRecords: true).slots[15].records)
    let keys = records.compactMap { record -> String? in
        guard case .key = record.action else { return nil }
        return record.hex
    }
    #expect(keys == ["000004b0", "000004b0", "000000b0", "00000430", "0000a1b0", "0000a130"])
    let expected: [UInt32] = switch mode {
    case .recorded: [500, 250, 250, 31_000, 0]
    case .fixed: [12, 12, 12, 12, 12]
    case .noDelay: [10, 10, 10, 10, 10]
    }
    let delays = records.compactMap { record -> UInt32? in
        guard case .delay(let ticks) = record.action else { return nil }
        return ticks
    }
    #expect(delays == expected)
    #expect(try MacroBankFormat.storedBlocks(in: saved)[3] == MacroBankFormat.storedBlocks(in: fullBank)[3])

    recorder.discard()
    #expect(recorder.state == .idle && recorder.eventCount == 0)
    #expect(throws: QKError.self) { try recorder.draft(slot: 16, backup: backup, timing: mode) }
}

@Test @MainActor func keyboardTestTracksTheReleaseOfAHeldKeyDuringCommandShortcuts() throws {
    var test = KeyboardTestSession()
    test.setActive(true)
    test.handle(try keyEvent(.keyDown, kVK_ANSI_A))
    let shortcut = try keyEvent(.keyDown, kVK_ANSI_C, flags: .command)
    let heldKeyRelease = try keyEvent(.keyUp, kVK_ANSI_A, flags: .command)
    let handledShortcut = test.handle(shortcut, trackedReleaseOnly: true)
    let handledRelease = test.handle(heldKeyRelease, trackedReleaseOnly: true)
    #expect(!handledShortcut)
    #expect(handledRelease)
    #expect(test.pressed.isEmpty)
    #expect(test.checked == [0x04])
}

@Test @MainActor func localMacroRecipeRecordsPairedEventsRelativeToRecordingStart() throws {
    var recorder = MacroRecordingSession()
    recorder.start()
    let handledUnpairedRelease = recorder.handle(try keyEvent(.keyUp, kVK_ANSI_B, timestamp: 10))
    #expect(!handledUnpairedRelease)
    recorder.handle(try keyEvent(.keyDown, kVK_ANSI_A, timestamp: 11))
    recorder.handle(try keyEvent(.keyUp, kVK_ANSI_A, timestamp: 11.125))
    recorder.stop()

    let data = try recorder.localRecipe(slot: 3, timing: .recorded, milliseconds: nil)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let edits = try #require(json["edits"] as? [[String: Any]])
    let edit = try #require(edits.first)
    let recording = try #require(edit["recording"] as? [String: Any])
    let events = try #require(recording["events"] as? [[String: Any]])
    #expect(json["slot"] as? Int == 3)
    #expect(edit["op"] as? String == "record")
    #expect(recording["timing"] as? String == "recorded")
    #expect(events.compactMap { $0["code"] as? Int } == [4, 4])
    #expect(events.compactMap { $0["pressed"] as? Bool } == [true, false])
    #expect(events.compactMap { $0["atMilliseconds"] as? Int } == [0, 125])
}

@Test func offlineKeyboardTestUsesQK65ANSIKeyPositions() throws {
    let board = try PhysicalKeyLayout.factory()
    let a = try #require(board.keys.first { $0.position == "A" })
    let q = try #require(board.keys.first { $0.position == "Q" })
    #expect(board.keys.count == 65)
    #expect(a.index == 56)
    #expect(a.rects.first?.y == 2)
    #expect(q.rects.first?.y == 1)
    #expect(a.assignments.first(where: { $0.layer == 0 })?.code == 0x04)
}
