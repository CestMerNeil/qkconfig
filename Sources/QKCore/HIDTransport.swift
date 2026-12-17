import CryptoKit
import Darwin
import Foundation
@preconcurrency import IOKit.hid
import os

func ioFailure(_ operation: String, _ code: IOReturn) -> QKError {
    let reason = mach_error_string(code).map { String(cString: $0) } ?? "IOKit"
    return QKError(String(format: "%@：%@ (0x%08x)", operation, reason, UInt32(bitPattern: code)))
}

package struct FeatureSnapshot: Encodable {
    let interface: Int
    let reportIDArgument: Int
    let byteCount: Int
    let sha256: String
}

struct HIDInputCounts: Encodable, Equatable, Sendable {
    let interface: Int
    let expectedReportBytes: Int
    private(set) var matchingReports = 0
    private(set) var unexpectedCallbacks = 0

    mutating func record(isSuccessfulInput: Bool, reportID: UInt32, length: Int) {
        if isSuccessfulInput && reportID == 0 && length == expectedReportBytes {
            matchingReports += 1
        } else {
            unexpectedCallbacks += 1
        }
    }
}

private final class PendingFeature {
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    let outbound: Bool
    let continuation: CheckedContinuation<Data, any Error>

    init(payload: Data?, continuation: CheckedContinuation<Data, any Error>) {
        self.continuation = continuation
        outbound = payload != nil
        buffer.initialize(repeating: 0, count: 64)
        if let payload { payload.copyBytes(to: buffer, count: 64) }
    }

    deinit { buffer.deallocate() }
}

private let featureCompletion: IOHIDReportCallback = { context, result, _, _, _, report, length in
    guard let context else { return }
    let pending = Unmanaged<PendingFeature>.fromOpaque(context).takeRetainedValue()
    if result != kIOReturnSuccess {
        pending.continuation.resume(throwing: ioFailure(pending.outbound ? "SET_FEATURE" : "GET_FEATURE", result))
    } else if pending.outbound {
        pending.continuation.resume(returning: Data())
    } else if length != 64 {
        pending.continuation.resume(throwing: QKError("Feature 回包长度为 \(length)，预期 64"))
    } else {
        pending.continuation.resume(returning: Data(bytes: report, count: length))
    }
}

final class HostLayoutNotifications: @unchecked Sendable {
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private let lock = NSLock()
    private var startedAt: UInt64?
    private var current: (layout: HostLayout, timestamp: UInt64)?

    deinit { buffer.deallocate() }

    func register(on device: IOHIDDevice) {
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(device, buffer, 64, { context, result, _, type, id, report, length, timestamp in
            guard result == kIOReturnSuccess, type == kIOHIDReportTypeInput, id == 0, length == 64, let context,
                  let layout = HostLayout(report: UnsafeBufferPointer(start: report, count: length)) else { return }
            let target = Unmanaged<HostLayoutNotifications>.fromOpaque(context).takeUnretainedValue()
            target.record(layout, at: timestamp)
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    func begin(at timestamp: UInt64 = mach_absolute_time()) {
        lock.withLock {
            startedAt = timestamp
            current = nil
        }
    }

    func record(_ layout: HostLayout, at timestamp: UInt64) {
        lock.withLock {
            guard let startedAt, timestamp >= startedAt, timestamp >= (current?.timestamp ?? startedAt) else { return }
            current = (layout, timestamp)
        }
    }

    var value: HostLayout? { lock.withLock { current?.layout } }
}

// The owner runs one transaction at a time and waits for any recovery before closing.
// IOKit delivers completions on the device queue, and shared session state is locked.
struct ConfigurationInterfaceBusy: Error, CustomStringConvertible {
    let description = "键盘配置接口正被占用。请关闭其他配置窗口或等待操作结束，再重新读取键盘。"
}

private final class FeatureSession: MacroWriteChannel, @unchecked Sendable {
    static let watchdogQuietSeconds = 3
    let firmware: StockWiredFirmware
    let access: FF13Access
    private let device: IOHIDDevice
    private let log: @Sendable (String) -> Void
    private let logReportDigests: Bool
    private let layoutNotifications: HostLayoutNotifications?
    private let closeResult: AsyncStream<IOReturn>
    private let selectionRecoveryAvailable: OSAllocatedUnfairLock<Bool>

    init(_ selected: Interface, exclusive: Bool, logReportDigests: Bool = true, observeLayout: Bool = false,
         access: FF13Access = .ansi116Read,
         log: @escaping @Sendable (String) -> Void) throws {
        guard let firmware = selected.stockWiredFirmware, access.permits(firmware) else {
            throw QKError("当前原厂版本不支持此 Feature 会话")
        }
        self.firmware = firmware
        self.access = access
        device = try DeviceRegistry.featureDevice(selected)
        self.log = log
        self.logReportDigests = logReportDigests
        layoutNotifications = observeLayout ? HostLayoutNotifications() : nil
        selectionRecoveryAvailable = OSAllocatedUnfairLock(initialState: exclusive)
        let (results, signal) = AsyncStream.makeStream(of: IOReturn.self, bufferingPolicy: .bufferingNewest(1))
        closeResult = results
        let options = exclusive ? IOOptionBits(kIOHIDOptionsTypeSeizeDevice) : 0
        let result = IOHIDDeviceOpen(device, options)
        if result == kIOReturnExclusiveAccess { throw ConfigurationInterfaceBusy() }
        guard result == kIOReturnSuccess else { throw ioFailure("打开 FF13/01", result) }
        IOHIDDeviceSetDispatchQueue(device, DispatchQueue(label: "qkctl.feature"))
        // The proven FF13 IN endpoint reports layout. Hold its buffer through asynchronous cancellation.
        layoutNotifications?.register(on: device)
        IOHIDDeviceSetCancelHandler(device) { [device, layoutNotifications] in
            let status = withExtendedLifetime(layoutNotifications) { IOHIDDeviceClose(device, options) }
            signal.yield(status)
            signal.finish()
        }
        IOHIDDeviceActivate(device)
    }

    func close() { IOHIDDeviceCancel(device) }

    func closeBeforeReopening() async throws {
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
        guard let status else { throw QKError("等待 FF13 会话关闭超时") }
        guard status == kIOReturnSuccess else { throw ioFailure("关闭 FF13/01", status) }
    }

    func beginLayoutObservation() { layoutNotifications?.begin() }

    func waitForIdle() async throws {
        // A GET while idle leaves a pending read event. Wait for the watchdog again
        // after checking the buffer so that the next selector starts without that event.
        let seconds = Self.watchdogQuietSeconds
        log("FF13 exclusive; waiting \(seconds) s for the firmware transaction watchdog")
        try await Task.sleep(for: .seconds(seconds), clock: .suspending)
        guard try await get(id: 0) == Data(repeating: 0, count: 64) else {
            throw QKError("空闲检查返回非零数据，停止厂商事务")
        }
        log("Idle buffer matched; waiting \(seconds) s without GET before the first selector")
        try await Task.sleep(for: .seconds(seconds), clock: .suspending)
    }

    func recoverRejectedSelection(_ selector: ReadSelector) async throws -> Bool {
        let recover = selectionRecoveryAvailable.withLock { available in
            let previous = available
            available = false
            return previous
        }
        guard recover else { return false }
        let header = ReadFrame.select(selector).bytes.prefix(3).hex
        log("FF13 selector \(header) ACK FF; checking idle before one retry")
        try await waitForIdle()
        return true
    }

    func reportedHostLayout() async throws -> HostLayout? {
        if layoutNotifications?.value == nil { try await Task.sleep(for: .milliseconds(100)) }
        let layout = layoutNotifications?.value
        if let layout { log("RX FF13 layout notification=\(layout.rawValue)") }
        return layout
    }

    func send(_ frame: ReadFrame) async throws {
        try await sendFeature(frame.bytes, id: 4)
    }

    func sendMacroReport(_ bytes: Data, id: Int) async throws {
        switch access {
        case .macroWrite, .layoutWrite:
            break
        case .lightingBrightnessPilot(let pilot) where pilot.permitsWrite(bytes, id: id):
            break
        case .lightingBrightnessPilot:
            throw QKError("FF13 写入超出 LED 亮度试验范围")
        case .configurationRead, .ansi116Read, .lightingWrite, .keyboardSettingsWrite,
             .keymapWrite, .screenUpload, .screenClock:
            throw QKError("当前 FF13 会话不允许这条写入命令")
        }
        try await sendFeature(bytes, id: id)
    }

    func applyLighting(_ write: LightingWrite) async throws -> LightingReadback {
        guard case .lightingWrite = access else { throw QKError("当前 FF13 会话不能写入灯效") }
        return try await write.apply(via: self, send: sendFeature, waitForIdle: waitForIdle)
    }

    func applyKeyboardSettings(_ edit: KeyboardSettingsEdit,
                               to configuration: WiredConfiguration) async throws -> WiredConfiguration {
        guard case .keyboardSettingsWrite = access else { throw QKError("当前 FF13 会话不能写入通用设置") }
        return try await edit.apply(to: configuration, via: self, recoveryDirectory: nil,
                                    send: sendFeature, waitForIdle: waitForIdle)
    }

    func applyKeymap(_ write: LiveKeymapWrite) async throws -> KeymapLayer {
        guard case .keymapWrite = access else { throw QKError("当前 FF13 会话不能写入键位") }
        return try await write.apply(via: self, send: sendFeature, waitForIdle: waitForIdle)
    }

    func uploadScreen(_ plan: ScreenUploadPlan, using port: ScreenHIDPort,
                      progress: @Sendable (ScreenUploadProgress) async -> Void) async throws -> ScreenUploadReceipt {
        guard case .screenUpload = access else { throw QKError("当前 FF13 会话不能上传屏幕素材") }
        let channel = NativeScreenUploadChannel(send: sendFeature, get: get, port: port)
        return try await plan.replay(via: channel, progress: progress)
    }

    func syncScreenClock(_ write: ScreenClockWrite, for usb: USBInfo) async throws -> ScreenClockReceipt {
        guard case .screenClock = access else { throw QKError("当前 FF13 会话不能校时") }
        return try await write.apply(via: self, device: usb, recoveryDirectory: nil,
                                     send: sendFeature, waitForIdle: waitForIdle)
    }

    private func sendFeature(_ bytes: Data, id: Int) async throws {
        guard bytes.count == 64, id == 4 || id == 0 else { throw QKError("Feature 报告格式不符") }
        let header = id == 4 ? " header=\(bytes.prefix(9).hex)" : ""
        log("TX SET_FEATURE interface=3 id=\(id) len=64\(header) timeout_ms=500")
        _ = try await transfer(id: id, payload: bytes)
        log("RX SET_FEATURE status=0")
    }

    func get(id: Int) async throws -> Data {
        log("TX GET_FEATURE interface=3 id=\(id) len=64 timeout_ms=500")
        let data = try await transfer(id: id, payload: nil)
        let digest = logReportDigests ? " sha256=\(SHA256.hash(data: data).hex)" : ""
        log("RX GET_FEATURE len=\(data.count)\(digest)")
        return data
    }

    private func transfer(id: Int, payload: Data?) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            let pending = PendingFeature(payload: payload, continuation: continuation)
            let context = Unmanaged.passRetained(pending).toOpaque()
            var size = 64
            let status: IOReturn
            if payload == nil {
                status = IOHIDDeviceGetReportWithCallback(device, kIOHIDReportTypeFeature, id,
                    pending.buffer, &size, 500, featureCompletion, context)
            } else {
                status = IOHIDDeviceSetReportWithCallback(device, kIOHIDReportTypeFeature, id,
                    pending.buffer, size, 500, featureCompletion, context)
            }
            if status != kIOReturnSuccess {
                Unmanaged<PendingFeature>.fromOpaque(context).release()
                continuation.resume(throwing: ioFailure(payload == nil ? "提交 GET_FEATURE" : "提交 SET_FEATURE", status))
            }
        }
    }
}

private struct NativeScreenUploadChannel: ScreenUploadChannel {
    let send: @Sendable (Data, Int) async throws -> Void
    let get: @Sendable (Int) async throws -> Data
    let port: ScreenHIDPort

    func sendFeature(_ bytes: Data, id: Int) async throws { try await send(bytes, id) }
    func getFeature(id: Int) async throws -> Data { try await get(id) }

    func sendBlockAndWaitForProgress(_ bytes: Data, timeout: Duration) async throws -> Data {
        try await port.sendBlockAndWaitForProgress(bytes, timeout: timeout)
    }
}

package enum HIDTransport {
    static let ansi116DescriptorFingerprint = StockWiredFirmware.ansi116.descriptorFingerprint
    static let minimumReadIdleTime = Duration.seconds(2 * FeatureSession.watchdogQuietSeconds)

    private static func configurationInterface(_ interfaces: [Interface], access: FF13Access) throws
        -> (interface: Interface, firmware: StockWiredFirmware) {
        try access.protectedSector?.requireCoverage()
        let matches = interfaces.filter { $0.stockWiredFirmware != nil }
        guard matches.count == 1, let selected = matches.first, let firmware = selected.stockWiredFirmware else {
            throw QKError("缺少唯一已核实的 FF13/01 接口")
        }
        guard access.permits(firmware) else { throw QKError("此命令目前要求已实测的 ANSI 1.16 固件") }
        return (selected, firmware)
    }

    package static func featureSnapshot(_ interfaces: [Interface], log: @escaping @Sendable (String) -> Void) async throws -> FeatureSnapshot {
        let selected = try configurationInterface(interfaces, access: .ansi116Read).interface
        let session = try FeatureSession(selected, exclusive: false, log: log)
        defer { session.close() }
        let data = try await session.get(id: 0)
        return FeatureSnapshot(interface: selected.number, reportIDArgument: 0, byteCount: data.count,
                               sha256: SHA256.hash(data: data).hex)
    }

    static func verifiedBoardDescriptors(_ interfaces: [Interface], access: FF13Access = .ansi116Read, log: (String) -> Void) throws
        -> (configuration: Interface, usb: LiveInfo, fingerprint: String) {
        let (selected, firmware) = try configurationInterface(interfaces, access: access)
        let ordered = interfaces.sorted { $0.number < $1.number }
        guard ordered.map(\.number) == [0, 1, 2, 3], ordered.allSatisfy({ $0.sharesUSBDevice(with: selected) }) else {
            throw QKError("验证厂商接口需要同一台 QK65V2 的四个已知接口")
        }
        let info = try USBTransport.info(selected, log: log)
        let reports = try ordered.map { try USBTransport.reportDescriptor($0, log: log).hex }
        try firmware.verifyDescriptors([info.standardDeviceDescriptor.hex, info.configurationDescriptor.hex] + reports)
        return (selected, info, firmware.descriptorFingerprint)
    }

    static func openWhenAvailable<T>(_ open: () throws -> T) async throws -> T {
        for delay in [100, 250, 500, 750] {
            try Task.checkCancellation()
            do { return try open() }
            catch is ConfigurationInterfaceBusy { try await Task.sleep(for: .milliseconds(delay)) }
        }
        try Task.checkCancellation()
        return try open()
    }

    private static func openReadSession(_ interfaces: [Interface], logReportDigests: Bool = true, observeLayout: Bool = false,
                                        access: FF13Access = .ansi116Read,
                                        log: @escaping @Sendable (String) -> Void) async throws -> FeatureSession {
        let selected = try verifiedBoardDescriptors(interfaces, access: access, log: log).configuration
        let session = try await openWhenAvailable {
            try FeatureSession(selected, exclusive: true, logReportDigests: logReportDigests,
                               observeLayout: observeLayout, access: access, log: log)
        }
        do {
            try await session.waitForIdle()
            session.beginLayoutObservation()
            return session
        } catch {
            session.close()
            throw error
        }
    }

    package static func firmwareHeader(_ interfaces: [Interface], log: @escaping @Sendable (String) -> Void) async throws -> FirmwareHeader {
        let session = try await openReadSession(interfaces, access: .configurationRead, log: log)
        defer { session.close() }
        // Unlike the normal paged reads, this selector can leave a pending GET at close.
        let page = try await PagedRead.fetch(.firmwareHeader, via: session)
        return try FirmwareHeader(page, expected: interfaces[0].usb)
    }

    package static func screenPreflight(_ interfaces: [Interface], log: @escaping @Sendable (String) -> Void) async throws
        -> ScreenPreflightObservation {
        try Task.checkCancellation()
        let verified = try verifiedScreenInterface(interfaces, log: log)
        let (port, feature) = try await openScreenPair(verified, uploading: false, log: log)

        let firmware: FirmwareHeader
        let pages: SavedStatusPages
        let layout: HostLayout?
        do {
            try await feature.waitForIdle()
            feature.beginLayoutObservation()
            (pages, _) = try await SavedStatusPages.read(via: feature)
            layout = try await feature.reportedHostLayout()
            // The stock header read can leave a pending GET, so read it last.
            let header = try await PagedRead.fetch(.firmwareHeader, via: feature)
            firmware = try FirmwareHeader(header, expected: verified.configuration.usb)
            guard firmware.releaseMatchesUSB else { throw QKError("固件标头与屏幕接口匹配的 USB 版本不同") }
        } catch {
            let failure = error
            try await closeScreenPair(port, feature: feature, after: failure)
            throw failure
        }

        try await closeScreenPair(port, feature: feature)
        let counts = try port.observations()
        try Task.checkCancellation()
        let current = try DeviceRegistry.interfaces().filter { $0.usb.locationID == verified.interface.usb.locationID }
        guard current == interfaces.sorted(by: { $0.number < $1.number }) else {
            throw QKError("屏幕预检期间设备已断开或重新枚举")
        }
        log("FF68 IF2 and FF13 IF3 closed")
        return ScreenPreflightObservation(descriptorFingerprint: verified.fingerprint, firmware: firmware, savedPages: pages,
                                           boardHostLayout: layout, screenInput: counts)
    }

    package static func supportsScreenWrite(_ configuration: WiredConfiguration) -> Bool {
        configuration.device.bcdDevice == StockWiredFirmware.ansi116.rawValue && configuration.firmware.releaseMatchesUSB
    }

    package static func uploadScreen(_ interfaces: [Interface], bytes: Data, slot: ScreenSlot,
                                     progress: @escaping @Sendable (ScreenUploadProgress) async -> Void,
                                     log: @escaping @Sendable (String) -> Void) async throws -> ScreenUploadReceipt {
        try Task.checkCancellation()
        let verified = try verifiedScreenInterface(interfaces, log: log)
        let (port, feature) = try await openScreenPair(verified, uploading: true, log: log)
        let receipt: ScreenUploadReceipt
        do {
            try await feature.waitForIdle()
            let plan = try ScreenUploadPlan.prepareForDevice(bytes, slot: slot)
            receipt = try await feature.uploadScreen(plan, using: port, progress: progress)
            log("FF68 slot=\(slot.rawValue) acknowledged_blocks=\(receipt.progressReports); FF13 finish ACK verified")
        } catch {
            let interrupted = port.hasInterruptedOutput
            let failure = error
            do {
                try await closeScreenPair(port, feature: feature, after: failure)
            } catch {
                throw ScreenUploadFailure(description: String(describing: error), requiresPowerCycle: interrupted)
            }
            throw ScreenUploadFailure(description: String(describing: failure), requiresPowerCycle: interrupted)
        }

        do {
            try await closeScreenPair(port, feature: feature)
            let current = try DeviceRegistry.interfaces().filter { $0.usb.locationID == verified.interface.usb.locationID }
            guard current == interfaces.sorted(by: { $0.number < $1.number }) else { throw QKError("键盘已重新枚举") }
        } catch {
            throw ScreenUploadFailure(description: "已收到上传收尾回执，USB 连接状态未确认（\(error)）", requiresPowerCycle: false)
        }
        return receipt
    }

    package static func syncScreenClock(_ interfaces: [Interface], intent: ScreenClockIntent, configuration: WiredConfiguration,
                                        log: @escaping @Sendable (String) -> Void) async throws -> ScreenClockReceipt {
        guard supportsScreenWrite(configuration), let expectedFormats = configuration.savedPages.storedDisplayFormats else {
            throw QKError("无法识别键盘或时钟格式")
        }
        let feature = try await openReadSession(interfaces, logReportDigests: false, access: .screenClock, log: log)
        let result: Result<ScreenClockReceipt, any Error>
        do {
            let observed = try await PagedRead.fetch(.generalSettings, via: feature)
            try configuration.savedPages.settingsPage.verifyCurrentSettings(observed)
            let plan = try ScreenClockWrite(clock: .prepare(), intent: intent, expectedFormats: expectedFormats, observed: observed)
            result = .success(try await feature.syncScreenClock(plan, for: configuration.device))
        } catch {
            result = .failure(error)
        }
        let cleanup = Task { try await feature.closeBeforeReopening() }
        do {
            try await cleanup.value
        } catch {
            _ = try result.get()
            throw QKError("已读回时钟格式，USB 会话释放未确认（\(error)）")
        }
        return try result.get()
    }

    private static func openScreenPair(_ verified: VerifiedScreenInterface, uploading: Bool,
                                       log: @escaping @Sendable (String) -> Void) async throws -> (ScreenHIDPort, FeatureSession) {
        let port = try ScreenHIDPort(verified, access: uploading ? .upload : .exclusiveRead)
        log("FF68 IF2 exclusive \(uploading ? "upload" : "read") opened")
        do {
            let feature = try FeatureSession(verified.configuration, exclusive: true, logReportDigests: false,
                                             observeLayout: !uploading, access: uploading ? .screenUpload : .ansi116Read, log: log)
            log("FF68 IF2 and FF13 IF3 both open exclusively")
            return (port, feature)
        } catch {
            let failure = error
            try await closeScreenPair(port, feature: nil, after: failure)
            log("FF68 IF2 released after FF13 open failure")
            throw failure
        }
    }

    private static func closeScreenPair(_ port: ScreenHIDPort, feature: FeatureSession?,
                                        after primaryError: (any Error)? = nil) async throws {
        // Signal both first. Cleanup must finish even if the caller has cancelled.
        port.close()
        feature?.close()
        let cleanup = Task {
            let screenClose: Result<Void, any Error>
            do { screenClose = .success(try await port.closeAndWait()) }
            catch { screenClose = .failure(error) }
            try await feature?.closeBeforeReopening()
            try screenClose.get()
        }
        do { try await cleanup.value }
        catch {
            if let primaryError { throw QKError("\(primaryError)。屏幕 USB 会话释放未能确认（\(error)）") }
            throw error
        }
    }

    package static func statusPages(_ interfaces: [Interface],
                                    log: @escaping @Sendable (String) -> Void) async throws -> (pages: SavedStatusPages, layout: HostLayout?) {
        let session = try await openReadSession(interfaces, observeLayout: true, access: .configurationRead, log: log)
        defer { session.close() }
        let (pages, settings) = try await SavedStatusPages.read(via: session)
        return (pages, try await recoverHostLayout(session, interfaces, settings: settings, log: log))
    }

    package static func keymap(_ interfaces: [Interface], observeLayout: Bool = false,
                               log: @escaping @Sendable (String) -> Void) async throws -> (layers: [KeymapLayer], host: KeymapHostObservation?) {
        let session = try await openReadSession(interfaces, observeLayout: observeLayout, access: .configurationRead, log: log)
        defer { session.close() }
        let layers = try await KeymapProtocol.readAll(via: session, firmware: session.firmware, log: log)
        guard observeLayout else { return (layers, nil) }
        // The established read-only settings selector queues an IF3 layout notification.
        let settings = try await PagedRead.fetch(.generalSettings, via: session)
        let layout = try await recoverHostLayout(session, interfaces, settings: settings, log: log)
        return (layers, KeymapHostObservation(layout: layout, settingsPage: settings.bytes, firmware: session.firmware))
    }

    package static func configuration(_ interfaces: [Interface],
                                      log: @escaping @Sendable (String) -> Void) async throws -> WiredConfiguration {
        let selected = try verifiedBoardDescriptors(interfaces, access: .configurationRead, log: log).configuration
        let initial = try await openWhenAvailable {
            try FeatureSession(selected, exclusive: true, logReportDigests: false, observeLayout: true,
                               access: .configurationRead, log: log)
        }
        initial.beginLayoutObservation()
        do {
            let result = try await readConfiguration(initial, interfaces, log: log)
            initial.close()
            return result
        } catch {
            initial.close()
            try Task.checkCancellation()
            log("Configuration read failed (\(error)); retrying once after the firmware idle check")
        }
        let session = try await openReadSession(interfaces, logReportDigests: false, observeLayout: true,
                                                access: .configurationRead, log: log)
        defer { session.close() }
        return try await readConfiguration(session, interfaces, log: log)
    }

    private static func readConfiguration(_ session: FeatureSession, _ interfaces: [Interface],
                                          log: @escaping @Sendable (String) -> Void) async throws -> WiredConfiguration {
        return try await WiredConfiguration.read(device: interfaces[0].usb, via: session,
            reportedHostLayout: { settings in
                try await recoverHostLayout(session, interfaces, settings: settings, logReportDigests: false, log: log)
            }, log: log)
    }

    private static func recoverHostLayout(_ session: FeatureSession, _ interfaces: [Interface],
                                          settings: PagedRead, logReportDigests: Bool = true,
                                          log: @escaping @Sendable (String) -> Void) async throws -> HostLayout? {
        let initial = try await session.reportedHostLayout()
        return try await HostLayoutRecovery.observe(initial: initial, settings: settings, log: log) {
            try await session.closeBeforeReopening()
            log("FF13 previous layout session closed")
            let reopened = try await openReadSession(interfaces, logReportDigests: logReportDigests,
                                                      observeLayout: true, access: session.access, log: log)
            defer { reopened.close() }
            let reread = try await PagedRead.fetch(.generalSettings, via: reopened)
            return (reread, try await reopened.reportedHostLayout())
        }
    }

    package static func macros(_ interfaces: [Interface], includeRecords: Bool = false,
                               log: @escaping @Sendable (String) -> Void) async throws -> MacroSummary {
        let session = try await openReadSession(interfaces, logReportDigests: false, access: .configurationRead, log: log)
        defer { session.close() }
        let bank = try await PagedRead.fetch(.macros, via: session)
        return try MacroSummary(bank.bytes, includeRecords: includeRecords)
    }

    package enum BackupReadMode: Sendable { case nominal, directPrefetch, resolveUniformPrefetch }

    package static func readBackup(_ interfaces: [Interface], mode: BackupReadMode = .nominal,
                                   log: @escaping @Sendable (String) -> Void) async throws -> ConfigurationBackup {
        let session = try await openReadSession(interfaces, logReportDigests: false, access: .configurationRead, log: log)
        defer { session.close() }
        switch mode {
        case .nominal:
            return try await ConfigurationBackup.read(via: session, firmware: session.firmware)
        case .directPrefetch:
            return try await ConfigurationBackup.read(via: session, firmware: session.firmware, waitAfterPrefetch: session.waitForIdle)
        case .resolveUniformPrefetch:
            return try await ConfigurationBackup.readResolvingPrefetch(via: session, firmware: session.firmware,
                waitAfterPrefetch: session.waitForIdle, log: log)
        }
    }

    package static func verifyMacroWrite(_ interfaces: [Interface], backupData: Data, mode: MacroWriteVerificationMode,
                                        log: @escaping @Sendable (String) -> Void) async throws -> MacroWriteVerificationResult {
        let experiment = try MacroWriteVerification(backupData: backupData)
        let session = try await openReadSession(interfaces, logReportDigests: false, access: .macroWrite, log: log)
        defer { session.close() }
        return try await experiment.run(mode, via: session, waitForIdle: session.waitForIdle)
    }

    package static func editMacroSlots(_ interfaces: [Interface], layoutData: Data, backupData: Data,
                                       log: @escaping @Sendable (String) -> Void) async throws -> MacroSaveResult {
        let bank = try MacroDeviceBank(backupData: backupData)
        let plan = try MacroWritePlan.edit(OfficialLayout.inspect(layoutData).macros, in: bank.original)
        let session = try await openReadSession(interfaces, logReportDigests: false, access: .macroWrite, log: log)
        defer { session.close() }
        let transfer = try await bank.replace(plan.writePayload, via: session, waitForIdle: session.waitForIdle)
        return MacroSaveResult(editedSlots: plan.editedSlots, previousMacroSHA256: bank.original.sha256,
            verifiedMacroSHA256: transfer.saved.sha256, writtenPages: plan.changed ? plan.writePages : 0,
            verifiedOtherRegions: bank.backup.regions.count - 1)
    }

    package static func restoreMacros(_ interfaces: [Interface], backupData: Data,
                                       log: @escaping @Sendable (String) -> Void) async throws -> MacroSaveResult {
        let bank = try MacroDeviceBank(backupData: backupData)
        let session = try await openReadSession(interfaces, logReportDigests: false, access: .macroWrite, log: log)
        defer { session.close() }
        let recovery = try await bank.restore(via: session)
        return MacroSaveResult(editedSlots: nil, previousMacroSHA256: recovery.before.sha256,
            verifiedMacroSHA256: recovery.after.sha256,
            writtenPages: recovery.before.bytes == recovery.after.bytes ? 0 : ReadSelector.macros.pages,
            verifiedOtherRegions: bank.backup.regions.count - 1)
    }

    package static func testLightingBrightness(location: UInt32?, backupData: Data, targetBrightness: UInt8?,
                                               log: @escaping @Sendable (String) -> Void) async throws
        -> LightingBrightnessPilotResult {
        try LiveWritePolicy.Sector.lighting.requireCoverage()
        let pilot = try LightingBrightnessPilot(backupData: backupData, targetBrightness: targetBrightness)
        let interfaces = try DeviceRegistry.select(DeviceRegistry.interfaces(), location: location)
        let session = try await openReadSession(interfaces, logReportDigests: false,
                                                access: .lightingBrightnessPilot(pilot), log: log)
        defer { session.close() }
        return try await pilot.run(via: session, waitForIdle: session.waitForIdle, observe: {
            try await Task.sleep(for: .seconds(120), clock: .suspending)
        }, log: log)
    }

    package static func supportsLightingWrite(_ configuration: WiredConfiguration) -> Bool {
        supportsConfigurationWrite(configuration) &&
            configuration.savedPages.storedLightingProfile?.modeName != nil
    }

    package static func supportsKeyboardSettingsWrite(_ configuration: WiredConfiguration) -> Bool {
        supportsConfigurationWrite(configuration) &&
            configuration.savedPages.storedWirelessSleep?.idleTimeoutSeconds != nil &&
            configuration.savedPages.storedDebounce?.requiredStableScans != nil
    }

    package static func supportsConfigurationWrite(_ configuration: WiredConfiguration) -> Bool {
        let version = StockWiredFirmware.ansi116.rawValue
        return configuration.device.bcdDevice == version && configuration.firmware.flashRelease == version
    }

    package static func writableKeymapLayers(_ configuration: WiredConfiguration) -> Set<UInt8> {
        supportsConfigurationWrite(configuration) ? Set(configuration.layers.map(\.selector)) : []
    }

    package static func applyKeyboardSettings(_ interfaces: [Interface], configuration: WiredConfiguration,
                                              edit: KeyboardSettingsEdit,
                                              log: @escaping @Sendable (String) -> Void) async throws -> WiredConfiguration {
        try await withConfigurationWrite(interfaces, configuration: configuration,
                                         access: .keyboardSettingsWrite, log: log) { session in
            try await session.applyKeyboardSettings(edit, to: configuration)
        }
    }

    package static func applyMacro(_ interfaces: [Interface], configuration: WiredConfiguration, edit: MacroSlotEdit,
                                   recoveryBackup: URL,
                                   log: @escaping @Sendable (String) -> Void) async throws -> WiredConfiguration {
        try await withConfigurationWrite(interfaces, configuration: configuration, access: .macroWrite, log: log) { session in
            let backup: ConfigurationBackup
            do {
                backup = try await ConfigurationBackup.read(via: session, firmware: session.firmware)
            } catch {
                try Task.checkCancellation()
                log("Macro configuration preflight failed (\(error)); retrying after FF13 idle")
                try await session.waitForIdle()
                backup = try await ConfigurationBackup.read(via: session, firmware: session.firmware)
            }
            let bank = try MacroDeviceBank(backup: backup)
            guard bank.original.bytes == configuration.macroBankData else { throw QKError("板上宏已改变，请重新读取键盘") }
            let plan = try MacroEditDraft.prepare(bank: bank.original, edit: edit)
            if plan.plan.changed {
                try WriteRecoveryRecord.save(backup, for: configuration.device, operation: .macro, to: recoveryBackup)
            }
            try await session.waitForIdle()
            let result = try await bank.replace(plan.plan.writePayload, via: session, waitForIdle: session.waitForIdle)
            log("Macro verified slot=\(plan.slot) records=\(plan.deviceRecordCount)")
            return try configuration.replacingMacros(result.saved.bytes)
        }
    }

    package static func applyLayoutXML(_ interfaces: [Interface], configuration: WiredConfiguration, xml: Data,
                                       recoveryBackup: URL,
                                       log: @escaping @Sendable (String) -> Void) async throws -> WiredConfiguration {
        try await withConfigurationWrite(interfaces, configuration: configuration, access: .layoutWrite, log: log) { session in
            func readLayoutBackup() async throws -> ConfigurationBackup {
                try await ConfigurationBackup.readResolvingPrefetch(via: session, firmware: session.firmware,
                    settleLastPrefetch: true, waitAfterPrefetch: session.waitForIdle, log: log)
            }
            let backup: ConfigurationBackup
            do {
                backup = try await readLayoutBackup()
            } catch {
                try Task.checkCancellation()
                log("Layout preflight failed (\(error)); retrying after FF13 idle")
                try await session.waitForIdle()
                backup = try await readLayoutBackup()
            }
            let currentLayers = try KeymapBank.allCases.map { try backup.keymapLayer($0).layer.sha256 }
            guard currentLayers == configuration.layers.map(\.sha256),
                  try backup.checkedMacroPrefetch().bytes == configuration.macroBankData else {
                throw QKError("板上键位或宏已改变，请重新读取键盘")
            }
            let plan = try LayoutWritePlan.prepareForDevice(layout: xml, backup: backup)
            if !plan.regions.isEmpty {
                try WriteRecoveryRecord.save(backup, for: configuration.device, operation: .layout, to: recoveryBackup)
            }
            let checked = try await plan.applyAndVerify(via: session, waitForIdle: session.waitForIdle)
            log("Layout verified regions=\(plan.regions.map(\.name).joined(separator: ","))")
            return try configuration.replacingKeymapsAndMacros(from: checked)
        }
    }

    private static func withConfigurationWrite(_ interfaces: [Interface], configuration: WiredConfiguration,
                                               access: FF13Access, log: @escaping @Sendable (String) -> Void,
                                               perform: (FeatureSession) async throws -> WiredConfiguration) async throws -> WiredConfiguration {
        guard supportsConfigurationWrite(configuration) else { throw QKError("该设备不支持有线写入配置") }
        let selected = try verifiedBoardDescriptors(interfaces, access: access, log: log).configuration
        guard selected.usb == configuration.device else { throw QKError("键盘连接已变化，请重新读取") }
        let session = try FeatureSession(selected, exclusive: true, logReportDigests: false, access: access, log: log)
        let result: Result<WiredConfiguration, any Error>
        do {
            switch access {
            case .layoutWrite: break
            default: try await session.waitForIdle()
            }
            result = .success(try await perform(session))
        } catch {
            result = .failure(error)
        }
        let cleanup = Task { try await session.closeBeforeReopening() }
        do {
            try await cleanup.value
        } catch {
            _ = try result.get()
            throw QKError("配置已读回，USB 会话释放未确认（\(error)）")
        }
        return try result.get()
    }

    package static func applyKeymap(_ interfaces: [Interface], configuration: WiredConfiguration,
                                    key: PhysicalKeyLayout.Key, layer: UInt8, code: UInt8,
                                    log: @escaping @Sendable (String) -> Void) async throws -> WiredConfiguration {
        guard writableKeymapLayers(configuration).contains(layer), let bank = KeymapBank(rawValue: layer),
              let expected = configuration.layers.first(where: { $0.selector == layer }) else {
            throw QKError("此层还不能直接写入键盘")
        }
        let access = FF13Access.keymapWrite
        let selected = try verifiedBoardDescriptors(interfaces, access: access, log: log).configuration
        guard selected.usb == configuration.device else { throw QKError("键盘连接已变化，请重新读取") }
        let session = try FeatureSession(selected, exclusive: true, logReportDigests: false, access: access, log: log)

        let selector = ReadSelector.keymapStorage(bank)
        let result: Result<KeymapLayer, any Error>
        do {
            let observed: PagedRead
            do {
                observed = try await PagedRead.fetch(selector, via: session)
            } catch {
                try Task.checkCancellation()
                log("Keymap initial read failed (\(error)), waiting for FF13 idle before writing")
                try await session.waitForIdle()
                observed = try await PagedRead.fetch(selector, via: session)
            }
            let write = try LiveKeymapWrite(layer: expected, key: key, code: code, observed: observed)
            let updated = try await session.applyKeymap(write)
            log("Keymap verified layer=\(layer) index=\(key.index) code=\(code) pages=\(write.pageCount)")
            result = .success(updated)
        } catch {
            result = .failure(error)
        }
        let cleanup = Task { try await session.closeBeforeReopening() }
        do {
            try await cleanup.value
        } catch {
            _ = try result.get()
            throw QKError("键位已读回，USB 会话释放未确认（\(error)）")
        }
        return configuration.replacingLayer(try result.get())
    }

    package static func applyLighting(_ interfaces: [Interface], edit: LightingEdit, baseline: LightingReadback,
                                      log: @escaping @Sendable (String) -> Void) async throws -> LightingReadback {
        // A header read may leave a pending GET. Start with 0418, using the last verified page.
        let write = try LightingWrite(edit, baseline: baseline)
        let access = FF13Access.lightingWrite
        let selected = try verifiedBoardDescriptors(interfaces, access: access, log: log).configuration
        let session = try await openWhenAvailable {
            try FeatureSession(selected, exclusive: true, logReportDigests: false, access: access, log: log)
        }

        let result: Result<LightingReadback, any Error>
        do {
            result = .success(try await session.applyLighting(write))
        } catch {
            result = .failure(error)
        }
        do {
            try await session.closeBeforeReopening()
        } catch {
            _ = try result.get()
            throw QKError("灯效已读回，USB 会话释放未确认（\(error)）")
        }
        return try result.get()
    }

    package static func keyLighting(_ interfaces: [Interface], log: @escaping @Sendable (String) -> Void) async throws -> KeyLightingReadback {
        let session = try await openReadSession(interfaces, log: log)
        defer { session.close() }
        return try await KeyLightingReadback(PagedRead.fetch(.keyLighting, via: session))
    }

    package static func matrixLighting(_ interfaces: [Interface], log: @escaping @Sendable (String) -> Void) async throws -> MatrixLightingReadback {
        let session = try await openReadSession(interfaces, log: log)
        defer { session.close() }
        return try await MatrixLightingReadback(PagedRead.fetch(.matrixLighting, via: session))
    }
}
