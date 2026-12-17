import Foundation
import Testing
@testable import QKCore

private final class DiagnosticChannel: ReadChannel {
    var replies: [Data]
    var requests: [ReadFrame] = []
    var gets: [Int] = []

    init(_ selector: ReadSelector, following: [Data]) {
        var ack = ReadFrame.select(selector).bytes
        ack[3] = 1
        replies = [ack] + following
    }

    func send(_ frame: ReadFrame) async throws { requests.append(frame) }

    func get(id: Int) async throws -> Data {
        gets.append(id)
        guard !replies.isEmpty else { throw CancellationError() }
        return replies.removeFirst()
    }
}

@Test func finishAckFailureIdentifiesBankWithoutExposingDataOrRetrying() async throws {
    let selector = ReadSelector.keymapStorage(.two)
    var end = ReadFrame.finishRead.bytes
    end[3] = 1
    end.replaceSubrange(4..<8, with: [0x11, 0x22, 0x33, 0x44])
    end.replaceSubrange(10..<15, with: [0xfa, 0xce, 0xca, 0xfe, 0xaa])
    let channel = DiagnosticChannel(selector, following: Array(repeating: Data(count: 64), count: 10) + [end])
    do {
        _ = try await PagedRead.fetch(selector, via: channel, includePrefetchedPage: true)
        Issue.record("未拒绝收尾回执异常")
    } catch let error as QKError {
        let message = error.description
        #expect(message.contains("keymap2 存储区"))
        #expect(message.contains("收尾回执"))
        #expect(message.contains(" ms"))
        #expect(message.contains("040200"))
        #expect(message.contains("差异 5 字节，首批偏移 [10, 11, 12, 13]"))
        #expect(!message.lowercased().contains("facecafe"))
        #expect(!message.contains("11223344"))
    }
    #expect(channel.requests == [.select(selector), .finishRead])
    #expect(channel.gets.count == 12)
}

@Test(arguments: [false, true])
func shortPageIdentifiesDataOrPrefetch(prefetch: Bool) async throws {
    let selector = ReadSelector.generalSettings
    let channel = DiagnosticChannel(selector, following: prefetch ? [Data(count: 64), Data(count: 5)] : [Data(count: 5)])
    do {
        _ = try await PagedRead.fetch(selector, via: channel, includePrefetchedPage: prefetch)
        Issue.record("未拒绝短页")
    } catch let error as QKError {
        #expect(error.description.contains("generalSettings"))
        #expect(error.description.contains(prefetch ? "预取页" : "数据页 1/1"))
        #expect(error.description.contains("长度为 5"))
    }
    #expect(channel.requests == [.select(selector)])
}

@Test func readDiagnosticsPreserveCancellation() async {
    let channel = DiagnosticChannel(.macros, following: [])
    await #expect(throws: CancellationError.self) {
        try await PagedRead.fetch(.macros, via: channel)
    }
    #expect(channel.requests == [.select(.macros)])
}
