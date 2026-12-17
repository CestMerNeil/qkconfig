import AppKit

/// Captures events forwarded by the focused macro editor after an explicit start.
/// Timestamps and key actions stay in memory until the caller prepares a draft.
package struct MacroRecordingSession: Sendable {
    package enum State: Equatable, Sendable { case idle, recording, ready }

    package private(set) var state = State.idle
    package var eventCount: Int { events.count }

    private var events: [MacroEditDraft.RecordedKey] = []
    private var held: Set<UInt8> = []

    package init() {}

    package mutating func start() {
        guard state != .recording else { return }
        events.removeAll()
        held.removeAll()
        state = .recording
    }

    package mutating func stop() {
        guard state == .recording else { return }
        held.removeAll()
        state = .ready
    }

    package mutating func discard() {
        self = Self()
    }

    @MainActor
    @discardableResult
    package mutating func handle(_ event: NSEvent) -> Bool {
        // The stock recorder passes an unmapped ordinary key through as code zero.
        guard state == .recording, let key = MacKeyCode.action(for: event, held: held, unmappedCode: 0),
              let milliseconds = UInt64(exactly: (event.timestamp * 1_000).rounded(.down)),
              milliseconds >= (events.last?.atMilliseconds ?? 0) else { return false }
        if key.pressed { held.insert(key.code) }
        else if held.remove(key.code) == nil { return false }
        events.append(.init(atMilliseconds: milliseconds, code: key.code, pressed: key.pressed))
        return true
    }

    package func draft(slot: UInt8, backup: Data, timing: MacroRecordingMode? = nil,
                       milliseconds: UInt16? = nil, profiles: MacroProfileLibrary? = nil) throws -> MacroEditDraft {
        guard state == .ready else { throw QKError("先完成宏录制，再生成草稿") }
        return try MacroEditDraft.prepare(backup: backup, slot: slot, recordedKeys: events, timing: timing,
                                          milliseconds: milliseconds, profiles: profiles)
    }
}

extension MacroRecordingSession {
    private struct Recipe: Encodable {
        struct Edit: Encodable {
            struct Recording: Encodable {
                let timing: MacroRecordingMode
                let milliseconds: UInt16?
                let events: [MacroEditDraft.RecordedKey]
            }

            let op = "record"
            let recording: Recording
        }

        let slot: UInt8
        let edits: [Edit]
    }

    package func localRecipe(slot: UInt8, timing: MacroRecordingMode, milliseconds: UInt16?) throws -> Data {
        guard state == .ready, let first = events.first else { throw QKError("请先完成一段宏录制") }
        guard (1...16).contains(slot) else { throw QKError("宏槽须为 1 到 16") }
        _ = try MacroRecordingTiming(timing, milliseconds: milliseconds)

        var pending = Set<UInt8>()
        let relativeEvents = events.map { event in
            if event.pressed { pending.insert(event.code) }
            else { pending.remove(event.code) }
            return MacroEditDraft.RecordedKey(atMilliseconds: event.atMilliseconds - first.atMilliseconds,
                                               code: event.code, pressed: event.pressed)
        }
        guard pending.isEmpty else { throw QKError("结束录制前请先松开所有正在录制的键") }
        let recording = Recipe.Edit.Recording(timing: timing, milliseconds: timing == .fixed ? milliseconds : nil,
                                                events: relativeEvents)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Recipe(slot: slot, edits: [.init(recording: recording)]))
    }
}
