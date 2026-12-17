import Foundation
@preconcurrency import IOKit.hid
import Testing
@testable import QKCore

private let outputBlock = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) })

private func progress(marker: UInt8 = 0) -> Data {
    Data([1, 0x5a, 2, marker] + Array(repeating: 0, count: 60))
}

private func input(_ report: Data, to callbacks: ScreenHIDCallbacks, id: UInt32 = 0, timestamp: UInt64 = 100) {
    report.withUnsafeBytes {
        callbacks.input(result: kIOReturnSuccess, type: kIOHIDReportTypeInput, id: id,
                        bytes: $0.bindMemory(to: UInt8.self).baseAddress, count: report.count, timestamp: timestamp)
    }
}

@Test(arguments: [true, false])
func screenHIDSubmitsTheWholeUnnumberedOutputAndRejectsEarlierProgress(inputFirst: Bool) async throws {
    let callbacks = ScreenHIDCallbacks(allowOutput: true)
    let reply = try await callbacks.transferBlock(outputBlock, timeout: .seconds(1)) { output in
        callbacks.submit(output, at: 100) { type, id, buffer, count, timeout, complete, context in
            #expect(type == kIOHIDReportTypeOutput && id == 0 && count == 4096 && timeout == 1000)
            #expect(Data(bytes: buffer, count: count) == outputBlock)
            input(progress(marker: 9), to: callbacks, timestamp: 99)
            let pointer = UnsafeMutablePointer(mutating: buffer)
            if inputFirst { input(progress(), to: callbacks) }
            complete(context, kIOReturnSuccess, nil, type, 0, pointer, count)
            if !inputFirst { input(progress(), to: callbacks) }
            return kIOReturnSuccess
        }
    }
    #expect(reply == progress())
}

private enum NativeFailure: CaseIterable, Sendable {
    case submit, complete, wrongID, duplicate, removed
}

@Test(arguments: NativeFailure.allCases)
private func aFailedScreenBlockCannotBeReused(failure: NativeFailure) async {
    let callbacks = ScreenHIDCallbacks(allowOutput: true)
    do {
        _ = try await callbacks.transferBlock(outputBlock, timeout: .seconds(1)) { output in
            callbacks.submit(output, at: 100) { type, _, buffer, count, _, complete, context in
                if failure == .submit { return kIOReturnError }
                input(progress(), to: callbacks, id: failure == .wrongID ? 1 : 0)
                if failure == .duplicate { input(progress(), to: callbacks) }
                if failure == .removed { callbacks.markRemoved() }
                complete(context, failure == .complete ? kIOReturnError : kIOReturnSuccess, nil, type, 0,
                         UnsafeMutablePointer(mutating: buffer), count)
                return kIOReturnSuccess
            }
        }
        Issue.record("Failed native screen block unexpectedly succeeded")
    } catch let error as QKError {
        let expected: String
        switch failure {
        case .submit: expected = "提交 FF68 Output"
        case .complete: expected = "完成 FF68 Output"
        case .wrongID: expected = "长度或前缀不匹配"
        case .duplicate: expected = "重复进度"
        case .removed: expected = "屏幕接口已断开"
        }
        #expect(error.description.contains(expected))
    } catch {
        Issue.record(error)
    }
    await #expect(throws: QKError.self) {
        try await callbacks.transferBlock(outputBlock, timeout: .seconds(1)) { _ in
            Issue.record("A failed session must not submit another block")
        }
    }
}

@Test(arguments: [true, false])
func aSingleScreenCallbackTimesOut(inputOnly: Bool) async {
    let callbacks = ScreenHIDCallbacks(allowOutput: true)
    let error = await #expect(throws: QKError.self) {
        try await callbacks.transferBlock(outputBlock, timeout: .milliseconds(100)) { output in
            callbacks.submit(output, at: 100) { type, _, buffer, count, _, complete, context in
                if inputOnly { input(progress(), to: callbacks) }
                else { complete(context, kIOReturnSuccess, nil, type, 0, UnsafeMutablePointer(mutating: buffer), count) }
                return kIOReturnSuccess
            }
        }
    }
    #expect(error?.description == "等待 FF68 Output 完成及进度回执超时")
    callbacks.releaseOutput()
}

@Test func cancellingASubmittedBlockIgnoresLaterCallbacksAndDisallowsRetry() async throws {
    let exchange = ScreenBlockExchange()
    let (submissions, signal) = AsyncStream.makeStream(of: ScreenBlockExchange.Output.self)
    let upload = Task {
        try await exchange.transfer(outputBlock, timeout: .seconds(1)) { output in
            if exchange.beginOutput(output, at: 100) { signal.yield(output) }
            signal.finish()
        }
    }
    var iterator = submissions.makeAsyncIterator()
    let output = try #require(await iterator.next())
    let overlap = await #expect(throws: QKError.self) {
        try await exchange.transfer(outputBlock, timeout: .seconds(1)) { _ in
            Issue.record("Concurrent screen block was submitted")
        }
    }
    #expect(overlap?.description == "FF68 已有素材块在传输")
    upload.cancel()
    await #expect(throws: CancellationError.self) { try await upload.value }
    exchange.receiveInput(progress(), at: 101)
    exchange.completeOutput(output)
    await #expect(throws: QKError.self) {
        try await exchange.transfer(outputBlock, timeout: .seconds(1)) { _ in
            Issue.record("Cancelled screen session submitted another block")
        }
    }
}

@Test(arguments: [ScreenHIDPort.Access.observe, .exclusiveRead])
func screenObservationCountsMetadataAndRejectsOutput(access: ScreenHIDPort.Access) async throws {
    #expect(access.exclusive == (access == .exclusiveRead))
    let callbacks = ScreenHIDCallbacks(allowOutput: access.allowsOutput)
    callbacks.input(result: kIOReturnSuccess, type: kIOHIDReportTypeInput, id: 0, bytes: nil, count: 64, timestamp: 100)
    callbacks.input(result: kIOReturnSuccess, type: kIOHIDReportTypeInput, id: 4, bytes: nil, count: 64, timestamp: 101)
    let counts = try callbacks.observations()
    #expect(counts.interface == 2 && counts.matchingReports == 1 && counts.unexpectedCallbacks == 1)
    let output = await #expect(throws: QKError.self) {
        try await callbacks.transferBlock(outputBlock, timeout: .seconds(1)) { _ in
            Issue.record("The read-only screen observer submitted Output")
        }
    }
    #expect(output?.description == "FF68 观察会话仅可读取输入")
    callbacks.markRemoved()
    #expect(throws: QKError.self) { try callbacks.observations() }
}
