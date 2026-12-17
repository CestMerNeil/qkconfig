import AppKit
import OSLog
import QKCore
import SwiftUI

@MainActor
final class WiredDeviceModel: ObservableObject {
    typealias ReadConfiguration = @Sendable ([Interface]) async throws -> WiredConfiguration
    struct ProfileWriters {
        var lighting = HIDTransport.applyLighting
        var keymap = HIDTransport.applyKeymap
        var macro = HIDTransport.applyMacro
        var layout = HIDTransport.applyLayoutXML
        var settings = HIDTransport.applyKeyboardSettings
        var recoveryURL: (WriteRecoveryRecord.Operation) throws -> URL = { try WriteRecoveryRecord.newURL(for: $0) }
    }

    private let readConfiguration: ReadConfiguration
    private let writers: ProfileWriters
    private let pendingRecords: () throws -> [WriteRecoveryRecord]
    @Published private(set) var recoveryRecords: [WriteRecoveryRecord] = []
    @Published private(set) var recoveryScanFailed = false
    var recoveryRequired: Bool { recoveryScanFailed || !recoveryRecords.isEmpty }

    init(readConfiguration: @escaping ReadConfiguration = {
        try await HIDTransport.configuration($0, log: { _ in })
    }, pendingRecords: @escaping () throws -> [WriteRecoveryRecord] = { try WriteRecoveryRecord.pending() },
         writers: ProfileWriters = .init()) {
        self.readConfiguration = readConfiguration
        self.writers = writers
        self.pendingRecords = pendingRecords
        scanRecovery()
    }

    func scanRecovery() {
        guard deviceWriteTask == nil else { return }
        do {
            recoveryRecords = try pendingRecords()
            recoveryScanFailed = false
        } catch {
            recoveryScanFailed = true
        }
    }

    enum State {

        case discovering
        case disconnected
        case reading
        case ready(WiredConfiguration, UUID)
        case error(String)

        var configuration: WiredConfiguration? {
            guard case .ready(let configuration, _) = self else { return nil }
            return configuration
        }

        var snapshotID: UUID? {
            guard case .ready(_, let id) = self else { return nil }
            return id
        }

        var isReading: Bool {
            if case .reading = self { return true }
            return false
        }
    }

    enum KeymapState {
        case idle
        case writing
        case verified
        case failed(String)

        var isWriting: Bool {
            if case .writing = self { return true }
            return false
        }

        var canEdit: Bool {
            switch self {
            case .writing, .failed: false
            case .idle, .verified: true
            }
        }
    }

    enum ProfileEdit {
        case macro(MacroSlotEdit)
        case layout(Data)
        case keyboardSettings(KeyboardSettingsEdit)
    }

    enum LightingState {
        case unavailable
        case ready(LightingReadback)
        case writing(LightingReadback)
        case verified(LightingReadback)
        case failed(LightingReadback, String)

        var readback: LightingReadback? {
            switch self {
            case .unavailable: nil
            case .ready(let readback), .writing(let readback),
                 .verified(let readback), .failed(let readback, _): readback
            }
        }

        var showsFixedColor: Bool {
            guard let profile = readback?.profile else { return false }
            return profile.colorfulCode == 0 && profile.configurableFields?.contains(.color) == true
        }

        var canEdit: Bool {
            switch self {
            case .writing, .failed: false
            default: true
            }
        }

        var hasFailed: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    enum ScreenState {
        case idle
        case packing(ScreenSlot)
        case connecting(ScreenSlot)
        case uploading(ScreenSlot, ScreenUploadProgress)
        case uploaded(ScreenSlot, ScreenUploadReceipt)
        case uploadFailed(ScreenSlot, String)
        case syncingClock
        case clockSynced(ScreenClockReceipt)
        case clockFailed(String)

        var isUploading: Bool {
            switch self {
            case .packing, .connecting, .uploading: true
            default: false
            }
        }
    }

    private struct ScreenRestart {
        let device: USBPresence.Device?
        let reason: String
    }

    private static let pendingScreenUploadKey = "tft.interruptedUpload"
    @Published private(set) var devices: [USBPresence.Device] = []
    @Published private(set) var selected: USBPresence.Device?
    @Published private(set) var state: State = .discovering
    @Published private(set) var connecting = false
    @Published private(set) var keymapState: KeymapState = .idle
    @Published private(set) var macroState: KeymapState = .idle
    @Published private(set) var layoutState: KeymapState = .idle
    @Published private(set) var keyboardSettingsState: KeymapState = .idle
    @Published private(set) var lightingState: LightingState = .unavailable
    @Published private(set) var screenState: ScreenState = .idle
    var displayFormats: DisplayFormats? {
        state.configuration?.savedPages.storedDisplayFormats
    }

    @Published private var deviceWriteTask: Task<Void, Never>?
    @Published private var screenRestart = UserDefaults.standard.string(forKey: WiredDeviceModel.pendingScreenUploadKey)
        .map { ScreenRestart(device: nil, reason: $0) }
    private var readTask: Task<Void, Never>?
    private let log = Logger(subsystem: "org.qk65.nativeconfig", category: "wired")

    var supportsScreenWrite: Bool {
        state.configuration.map(HIDTransport.supportsScreenWrite) ?? false
    }

    var writeInProgress: Bool { deviceWriteTask != nil }
    var writesBlocked: Bool { writeInProgress || recoveryRequired }
    var lightingBlockedByOtherWork: Bool { recoveryRequired || (writeInProgress && !lightingTaskActive) }

    var keymapWritesBlocked: Bool {
        writesBlocked || [keymapState, macroState, layoutState].contains {
            if case .failed = $0 { return true }
            return false
        }
    }

    private var supportsProfileWrites: Bool {
        selected != nil && state.configuration.map(HIDTransport.supportsConfigurationWrite) == true
    }

    var canWriteMacro: Bool { supportsProfileWrites && !keymapWritesBlocked && macroState.canEdit }

    var canApplyLayout: Bool { supportsProfileWrites && !keymapWritesBlocked && layoutState.canEdit }

    func canWriteKeyboardSettings(_ edit: KeyboardSettingsEdit?) -> Bool {
        guard let configuration = state.configuration, let edit, selected != nil else { return false }
        return !keymapWritesBlocked && keyboardSettingsState.canEdit &&
            HIDTransport.supportsKeyboardSettingsWrite(configuration) && edit.changes(configuration.savedPages)
    }

    var canWriteScreen: Bool {
        !writesBlocked && selected != nil && supportsScreenWrite
    }

    var canUploadScreen: Bool { canWriteScreen && screenRestartReason == nil }

    var screenRestartReason: String? { screenRestart?.reason }

    var screenRestartTarget: USBPresence.Device? {
        guard deviceWriteTask == nil, let selected, selected.configurationCandidate,
              let screenRestart, selected != screenRestart.device else { return nil }
        return selected
    }

    func acknowledgeScreenRestart(_ target: USBPresence.Device) {
        guard screenRestartTarget == target else { return }
        screenRestart = nil
        UserDefaults.standard.removeObject(forKey: Self.pendingScreenUploadKey)
    }

    func waitForRead() async { await readTask?.value }
    func waitForWrite() async { await deviceWriteTask?.value }

    func watch() async {
        let monitor = USBPresenceMonitor(products: [.keyboard])
        defer {
            monitor.cancel()
            readTask?.cancel()
        }
        var firstUpdate = true
        do {
            for try await presence in monitor.updates {
                try Task.checkCancellation()
                devices = presence.devices
                let target = devices.first { $0.usb.locationID == selected?.usb.locationID } ?? devices.first
                if firstUpdate || selected != target {
                    select(target)
                }
                firstUpdate = false
            }
        } catch {
            guard !Task.isCancelled else { return }
            readTask?.cancel()
            resetProfileWrites()
            resetLighting()
            resetScreen()
            devices = []
            selected = nil
            connecting = false
            state = .error(String(describing: error))
        }
    }

    func select(_ target: USBPresence.Device?) {
        selected = target
        refresh()
    }

    func refresh() {
        let previous = readTask
        previous?.cancel()
        connecting = false
        resetProfileWrites()
        resetLighting()
        resetScreen()
        guard let selected else {
            state = .disconnected
            return
        }
        guard selected.configurationCandidate else {
            connecting = true
            readTask = Task { [weak self] in
                await previous?.value
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, self?.selected == selected else { return }
                self?.connecting = false
            }
            state = .error("macOS 已发现 QK65V2，完整的有线配置接口尚未就绪。")
            return
        }
        state = .reading
        let pendingWrite = deviceWriteTask
        readTask = Task { [weak self] in
            await previous?.value
            await pendingWrite?.value
            guard !Task.isCancelled, let self, self.selected == selected else { return }
            let log = self.log
            do {
                let configuration = try await self.readConfiguration(selected.interfaces)
                guard !Task.isCancelled, self.selected == selected else { return }
                self.state = .ready(configuration, UUID())
                if HIDTransport.supportsLightingWrite(configuration), let readback = configuration.savedPages.lightingReadback {
                    self.lightingState = .ready(readback)
                }
                log.info("Wired configuration loaded release=\(configuration.firmware.flashRelease, privacy: .public) layers=\(configuration.layers.count, privacy: .public) macroSlots=\(configuration.macros.slots.count, privacy: .public)")
            } catch {
                guard !Task.isCancelled, self.selected == selected else { return }
                self.state = .error(String(describing: error))
                log.error("Wired configuration read failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func applyKeymap(_ code: UInt8, to key: PhysicalKeyLayout.Key, layer: UInt8, snapshotID: UUID) {
        guard !keymapWritesBlocked, keymapState.canEdit, let selected,
              case .ready(let configuration, let id) = state, id == snapshotID,
              HIDTransport.writableKeymapLayers(configuration).contains(layer),
              let assignment = key.assignments.first(where: { $0.layer == layer }),
              assignment.code != code else { return }

        layoutState = .idle
        keymapState = .writing
        let log = self.log
        deviceWriteTask = Task { [weak self] in
            guard let self else { return }
            defer { self.deviceWriteTask = nil }
            guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
            do {
                let verified = try await self.writers.keymap(selected.interfaces, configuration, key, layer, code) {
                    log.info("\($0, privacy: .public)")
                }
                guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
                self.state = .ready(verified, snapshotID)
                self.keymapState = .verified
            } catch {
                let reason = String(describing: error)
                log.error("Wired keymap update failed: \(reason, privacy: .private)")
                guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
                self.keymapState = .failed(reason)
            }
        }
    }

    func applyProfile(_ edit: ProfileEdit, snapshotID: UUID) {
        let status: ReferenceWritableKeyPath<WiredDeviceModel, KeymapState>
        switch edit {
        case .macro: status = \.macroState
        case .layout: status = \.layoutState
        case .keyboardSettings(let settings):
            guard canWriteKeyboardSettings(settings) else { return }
            status = \.keyboardSettingsState
        }
        guard supportsProfileWrites, !keymapWritesBlocked, self[keyPath: status].canEdit, let selected,
              case .ready(let configuration, let id) = state, id == snapshotID else { return }

        switch edit {
        case .macro:
            layoutState = .idle
        case .layout:
            keymapState = .idle
            macroState = .idle
        case .keyboardSettings:
            break
        }
        self[keyPath: status] = .writing
        let log = self.log
        deviceWriteTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.deviceWriteTask = nil
                self.scanRecovery()
            }
            guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
            var recoveryBackup: URL?

            do {
                let verified: WiredConfiguration
                let report: @Sendable (String) -> Void = { log.info("\($0, privacy: .public)") }
                switch edit {
                case .keyboardSettings(let settings):
                    verified = try await self.writers.settings(selected.interfaces, configuration, settings, report)
                case .macro(let macro):
                    let backup = try self.writers.recoveryURL(.macro)
                    recoveryBackup = backup
                    verified = try await self.writers.macro(selected.interfaces, configuration, macro, backup, report)
                case .layout(let xml):
                    let backup = try self.writers.recoveryURL(.layout)
                    recoveryBackup = backup
                    verified = try await self.writers.layout(selected.interfaces, configuration, xml, backup, report)
                }
                if let recoveryBackup, FileManager.default.fileExists(atPath: recoveryBackup.path) {
                    try FileManager.default.removeItem(at: recoveryBackup)
                }
                guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
                self.state = .ready(verified, snapshotID)
                self[keyPath: status] = .verified
            } catch {
                var reason = String(describing: error)
                if let recoveryBackup, FileManager.default.fileExists(atPath: recoveryBackup.path) {
                    reason += "\n恢复备份已保存到 \(recoveryBackup.path)"
                }
                log.error("Wired profile update failed: \(reason, privacy: .private)")
                guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
                self[keyPath: status] = .failed(reason)
            }
        }
    }

    struct LightingChange: Equatable, Sendable {
        var mode: UInt8?
        var rgb: String?
        var colorful: Bool?
        var brightness: UInt8?
        var speed: UInt8?

        var isEmpty: Bool {
            mode == nil && rgb == nil && colorful == nil && brightness == nil && speed == nil
        }

        mutating func merge(_ newer: LightingChange) {
            if let mode = newer.mode { self.mode = mode }
            if let rgb = newer.rgb { self.rgb = rgb }
            if let colorful = newer.colorful { self.colorful = colorful }
            if let brightness = newer.brightness { self.brightness = brightness }
            if let speed = newer.speed { self.speed = speed }
        }

        func effective(over profile: LightingProfile) -> LightingChange {
            let targetMode = mode ?? profile.modeCode
            let supported = LightingProfile.modes[targetMode]?.fields ?? []
            let nextMode = mode.flatMap { $0 == profile.modeCode ? nil : $0 }
            let nextBrightness = supported.contains(.brightness)
                ? brightness.flatMap { $0 == profile.brightnessCode ? nil : $0 }
                : nil
            let nextSpeed = supported.contains(.speed)
                ? speed.flatMap { $0 == profile.speedCode ? nil : $0 }
                : nil
            let nextColorful = supported.contains(.color)
                ? colorful.flatMap { $0 == (profile.colorfulCode == 1) ? nil : $0 }
                : nil
            let effectiveColorful = nextColorful ?? (profile.colorfulCode == 1)
            let currentHex = "#" + profile.rgb.map { String(format: "%02X", $0) }.joined()
            let nextRGB = (supported.contains(.color) && !effectiveColorful)
                ? rgb.flatMap { $0.caseInsensitiveCompare(currentHex) == .orderedSame ? nil : $0 }
                : nil
            return LightingChange(mode: nextMode, rgb: nextRGB, colorful: nextColorful,
                                  brightness: nextBrightness, speed: nextSpeed)
        }

        var lightingEdit: LightingEdit {
            LightingEdit(mode: mode, rgb: rgb, colorful: colorful, brightness: brightness, speed: speed)
        }
    }

    @Published private(set) var displayedLighting = LightingChange()
    private var pendingLighting = LightingChange()
    private var lightingTaskActive = false
    private var modeDebounce: Task<Void, Never>?

    private func updateModeDebounce(for change: LightingChange) {
        modeDebounce?.cancel()
        modeDebounce = nil
        if change.mode != nil {
            modeDebounce = Task { try? await Task.sleep(for: .milliseconds(220)) }
        }
    }

    var pendingLightingMode: UInt8? { pendingLighting.mode }

    func applyLighting(_ change: LightingChange, snapshotID: UUID) {
        guard !change.isEmpty, let selected, state.snapshotID == snapshotID, !recoveryRequired,
              let baseline = lightingState.readback else { return }
        if lightingTaskActive {
            guard !recoveryRequired, case .writing = lightingState else { return }
            pendingLighting.merge(change)
            displayedLighting.merge(change)
            updateModeDebounce(for: change)
            return
        }
        guard !writesBlocked, lightingState.canEdit else { return }
        let targetRGBAllowed = lightingState.showsFixedColor || displayedLighting.colorful == false || change.colorful == false
        if change.rgb != nil && !targetRGBAllowed { return }

        pendingLighting = change
        displayedLighting = change
        lightingTaskActive = true
        updateModeDebounce(for: change)
        lightingState = .writing(baseline)
        let log = self.log
        deviceWriteTask = Task { [weak self] in
            guard let self else { return }
            defer {
                modeDebounce?.cancel()
                modeDebounce = nil
                pendingLighting = LightingChange()
                displayedLighting = LightingChange()
                lightingTaskActive = false
                deviceWriteTask = nil
            }
            var current = baseline
            do {
                while true {
                    // Only coalesce unsent selections. Never cancel a transaction in flight.
                    while let delay = modeDebounce {
                        await delay.value
                        if delay == modeDebounce { modeDebounce = nil }
                    }
                    guard isCurrent(selected, snapshotID: snapshotID) else { return }
                    let queued = pendingLighting
                    pendingLighting = LightingChange()
                    let net = queued.effective(over: current.profile)
                    guard !net.isEmpty else {
                        if pendingLighting.isEmpty { break }
                        continue
                    }
                    let verified = try await writers.lighting(selected.interfaces, net.lightingEdit,
                        current, { log.info("\($0, privacy: .public)") })
                    guard isCurrent(selected, snapshotID: snapshotID) else { return }
                    current = verified
                    if pendingLighting.isEmpty { break }
                    lightingState = .writing(current)
                }
                lightingState = .verified(current)
            } catch {
                guard isCurrent(selected, snapshotID: snapshotID) else { return }
                lightingState = .failed(current, String(describing: error))
                log.error("Wired lighting update failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func uploadScreen(slot: ScreenSlot, snapshotID: UUID, pack: @escaping @Sendable () throws -> Data) {
        guard canUploadScreen, let selected, state.snapshotID == snapshotID else { return }
        screenState = .packing(slot)
        let log = self.log
        deviceWriteTask = Task { [weak self] in
            guard let self else { return }
            defer { self.deviceWriteTask = nil }
            do {
                let bytes = try await Task.detached(priority: .userInitiated, operation: pack).value
                guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
                self.screenState = .connecting(slot)
                let receipt = try await HIDTransport.uploadScreen(selected.interfaces, bytes: bytes, slot: slot,
                    progress: { progress in
                        await self.recordScreenProgress(progress, slot: slot, device: selected, snapshotID: snapshotID)
                    }, log: { log.info("\($0, privacy: .public)") })
                UserDefaults.standard.removeObject(forKey: Self.pendingScreenUploadKey)
                guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
                self.screenState = .uploaded(slot, receipt)
            } catch {
                let reason = String(describing: error)
                if let failure = error as? ScreenUploadFailure, failure.requiresPowerCycle {
                    UserDefaults.standard.set(reason, forKey: Self.pendingScreenUploadKey)
                    self.screenRestart = ScreenRestart(device: selected, reason: reason)
                } else {
                    UserDefaults.standard.removeObject(forKey: Self.pendingScreenUploadKey)
                }
                log.error("Wired screen upload failed: \(reason, privacy: .private)")
                guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
                self.screenState = .uploadFailed(slot, reason)
            }
        }
    }

    func syncScreenClock(_ intent: ScreenClockIntent, snapshotID: UUID) {
        guard canWriteScreen, let selected, state.snapshotID == snapshotID,
              let configuration = state.configuration, displayFormats?.isKnown == true else { return }
        screenState = .syncingClock
        let log = self.log
        deviceWriteTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.deviceWriteTask = nil
                self.scanRecovery()
            }
            guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
            do {
                let receipt = try await HIDTransport.syncScreenClock(selected.interfaces, intent: intent,
                    configuration: configuration, log: { log.info("\($0, privacy: .public)") })
                guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
                self.state = .ready(configuration.replacingGeneralSettings(receipt.verifiedSettings), snapshotID)
                self.screenState = .clockSynced(receipt)
            } catch {
                log.error("Wired screen clock sync failed: \(String(describing: error), privacy: .public)")
                guard self.isCurrent(selected, snapshotID: snapshotID) else { return }
                self.screenState = .clockFailed(String(describing: error))
            }
        }
    }

    private func isCurrent(_ target: USBPresence.Device, snapshotID: UUID) -> Bool {
        selected == target && state.snapshotID == snapshotID
    }

    private func recordScreenProgress(_ progress: ScreenUploadProgress, slot: ScreenSlot,
                                      device: USBPresence.Device, snapshotID: UUID) {
        if case .sending(completed: 0, total: _) = progress {
            UserDefaults.standard.set("上一次第 \(slot.rawValue) 槽的传输未确认完成。", forKey: Self.pendingScreenUploadKey)
        }
        guard isCurrent(device, snapshotID: snapshotID) else { return }
        screenState = .uploading(slot, progress)
    }

    private func resetProfileWrites() {
        keymapState = .idle
        macroState = .idle
        layoutState = .idle
        keyboardSettingsState = .idle
    }

    private func resetScreen() {
        screenState = .idle
    }

    private func resetLighting() {
        modeDebounce?.cancel()
        modeDebounce = nil
        pendingLighting = LightingChange()
        displayedLighting = LightingChange()
        lightingTaskActive = false
        lightingState = .unavailable
    }
}
