import Darwin
import Foundation
@preconcurrency import IOKit.hid
import os

final class ScreenHIDPort: @unchecked Sendable {
    enum Access: Sendable {
        case observe, exclusiveRead, upload

        var exclusive: Bool { self != .observe }
        var allowsOutput: Bool { self == .upload }
    }

    private let device: IOHIDDevice
    private let queue = DispatchQueue(label: "qkctl.ff68")
    private let callbacks: ScreenHIDCallbacks
    private let closeResult: AsyncStream<IOReturn>
    private let interruptedOutput = OSAllocatedUnfairLock(initialState: false)

    init(_ screen: VerifiedScreenInterface, access: Access) throws {
        let device = try DeviceRegistry.screenDevice(screen.interface)
        let options = access.exclusive ? IOOptionBits(kIOHIDOptionsTypeSeizeDevice) : 0
        let status = IOHIDDeviceOpen(device, options)
        guard status == kIOReturnSuccess else { throw ioFailure("打开 FF68/61", status) }
        self.device = device
        callbacks = ScreenHIDCallbacks(allowOutput: access.allowsOutput)
        let (results, completion) = AsyncStream.makeStream(of: IOReturn.self, bufferingPolicy: .bufferingNewest(1))
        closeResult = results
        let context = Unmanaged.passUnretained(callbacks).toOpaque()
        IOHIDDeviceSetDispatchQueue(device, queue)
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(device, callbacks.inputBuffer, 64,
            { context, result, _, type, id, report, length, timestamp in
                guard let context else { return }
                let callbacks = Unmanaged<ScreenHIDCallbacks>.fromOpaque(context).takeUnretainedValue()
                callbacks.input(result: result, type: type, id: id, bytes: report, count: length, timestamp: timestamp)
            }, context)
        IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in
            guard let context else { return }
            Unmanaged<ScreenHIDCallbacks>.fromOpaque(context).takeUnretainedValue().markRemoved()
        }, context)
        IOHIDDeviceSetCancelHandler(device) { [device, callbacks] in
            let status = IOHIDDeviceClose(device, options)
            // IOKit has drained the callback queue and closed the native device.
            callbacks.releaseOutput()
            completion.yield(status)
            completion.finish()
        }
        IOHIDDeviceActivate(device)
    }

    deinit { close() }

    func sendBlockAndWaitForProgress(_ bytes: Data, timeout: Duration) async throws -> Data {
        do {
            return try await callbacks.transferBlock(bytes, timeout: timeout) { [self] output in
                queue.async { [self] in callbacks.submit(output, on: device) }
            }
        } catch {
            interruptedOutput.withLock { $0 = true }
            throw error
        }
    }

    var hasInterruptedOutput: Bool { interruptedOutput.withLock { $0 } }

    func close() {
        callbacks.exchange.stop(QKError("FF68 会话已关闭"))
        IOHIDDeviceCancel(device)
    }

    func closeAfterObservation() async throws -> HIDInputCounts {
        try await closeAndWait()
        return try observations()
    }

    func observations() throws -> HIDInputCounts { try callbacks.observations() }

    func closeAndWait() async throws {
        close()
        let results = closeResult
        let status = await withTaskGroup(of: IOReturn?.self) { group in
            group.addTask {
                var iterator = results.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(1), clock: .suspending)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        try Task.checkCancellation()
        guard let status else { throw QKError("等待 FF68 会话关闭超时") }
        guard status == kIOReturnSuccess else { throw ioFailure("关闭 FF68/61", status) }
    }
}

final class ScreenHIDCallbacks: @unchecked Sendable {
    typealias SubmitReport = (IOHIDReportType, Int, UnsafePointer<UInt8>, Int, Double, IOHIDReportCallback,
                             UnsafeMutableRawPointer) -> IOReturn
    let inputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    let exchange = ScreenBlockExchange()

    private let allowOutput: Bool
    private let observationLock = NSLock()
    private var counts = HIDInputCounts(interface: 2, expectedReportBytes: 64)
    private var removed = false
    // Only submit and IOKit callbacks on the serial device queue touch this.
    private var outputBuffer: NativeOutput?

    init(allowOutput: Bool) {
        self.allowOutput = allowOutput
        inputBuffer.initialize(repeating: 0, count: 64)
    }

    deinit { inputBuffer.deallocate() }

    func input(result: IOReturn, type: IOHIDReportType, id: UInt32, bytes: UnsafePointer<UInt8>?, count: Int, timestamp: UInt64) {
        let input = result == kIOReturnSuccess && type == kIOHIDReportTypeInput
        if allowOutput {
            let report: Data?
            if input, id == 0, count == 64, let bytes { report = Data(bytes: bytes, count: count) }
            else { report = nil }
            exchange.receiveInput(report, at: timestamp)
        } else {
            observationLock.withLock { counts.record(isSuccessfulInput: input, reportID: id, length: count) }
        }
    }

    func markRemoved() {
        observationLock.withLock { removed = true }
        exchange.stop(QKError("FF68 屏幕接口已断开"))
    }

    func observations() throws -> HIDInputCounts {
        try observationLock.withLock {
            guard !removed else { throw QKError("观察期间屏幕接口已断开") }
            return counts
        }
    }

    func transferBlock(_ bytes: Data, timeout: Duration, submit: @Sendable (ScreenBlockExchange.Output) -> Void) async throws -> Data {
        guard allowOutput else { throw QKError("FF68 观察会话仅可读取输入") }
        return try await exchange.transfer(bytes, timeout: timeout, submit: submit)
    }

    func submit(_ output: ScreenBlockExchange.Output, on device: IOHIDDevice) {
        submit(output, at: mach_absolute_time()) { type, id, buffer, count, timeout, complete, context in
            IOHIDDeviceSetReportWithCallback(device, type, id, buffer, count, timeout, complete, context)
        }
    }

    func submit(_ output: ScreenBlockExchange.Output, at timestamp: UInt64, using submitReport: SubmitReport) {
        guard allowOutput, exchange.beginOutput(output, at: timestamp) else { return }
        guard outputBuffer == nil else {
            exchange.completeOutput(output, error: QKError("FF68 驱动仍持有上一份 Output"))
            return
        }
        let native = NativeOutput(output)
        outputBuffer = native
        let context = Unmanaged.passUnretained(self).toOpaque()
        let result = withExtendedLifetime(native) {
            submitReport(kIOHIDReportTypeOutput, 0, native.buffer, output.bytes.count, 1000, { context, status, _, _, _, _, _ in
                guard let context else { return }
                Unmanaged<ScreenHIDCallbacks>.fromOpaque(context).takeUnretainedValue().completeNativeOutput(status)
            }, context)
        }
        if result != kIOReturnSuccess {
            outputBuffer = nil
            exchange.completeOutput(output, error: ioFailure("提交 FF68 Output", result))
        }
    }

    func releaseOutput() { outputBuffer = nil }

    private func completeNativeOutput(_ status: IOReturn) {
        guard let native = outputBuffer else { return }
        outputBuffer = nil
        withExtendedLifetime(native) {
            exchange.completeOutput(native.output,
                error: status == kIOReturnSuccess ? nil : ioFailure("完成 FF68 Output", status))
        }
    }

    private final class NativeOutput {
        let output: ScreenBlockExchange.Output
        let buffer: UnsafeMutablePointer<UInt8>

        init(_ output: ScreenBlockExchange.Output) {
            self.output = output
            buffer = .allocate(capacity: output.bytes.count)
            output.bytes.copyBytes(to: buffer, count: output.bytes.count)
        }

        deinit { buffer.deallocate() }
    }
}
