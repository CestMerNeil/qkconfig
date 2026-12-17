import CryptoKit
import Foundation

package struct LightingEdit: Codable, Sendable {
    package let mode: UInt8?
    package let rgb: String?
    let colorful: Bool?
    let brightness: UInt8?
    let speed: UInt8?

    package init(mode: UInt8? = nil, rgb: String? = nil, colorful: Bool? = nil,
                 brightness: UInt8? = nil, speed: UInt8? = nil) {
        self.mode = mode
        self.rgb = rgb
        self.colorful = colorful
        self.brightness = brightness
        self.speed = speed
    }
}

package struct SettingsEditDraft: Encodable, Sendable {
    struct Edit: Decodable {
        struct Keyboard: Decodable {
            enum DateOrder: String, Decodable {
                case monthDay = "month/day", dayMonth = "day/month"
            }

            var sleepMinutes: Int?
            var debounce: UInt8?
            var clockHours: UInt8?
            var dateOrder: DateOrder?
        }

        let keyboard: Keyboard?
        let lighting: LightingEdit?
    }

    struct Page: Encodable, Sendable {
        let region: String
        let flashAddress: UInt32
        let previousSHA256: String
        let proposedSHA256: String
        let changedOffsets: [Int]
        let reports: [FF13WriteReport]
        private let readSelector: ReadSelector
        private let writeCommand: UInt8
        private let selectorByte: UInt8
        private let originalPage: Data
        private let proposedPage: Data

        init(region: BackedUpRegion, old: Data, proposed: Data, selector: ReadSelector,
             write: UInt8, selectorByte: UInt8) {
            self.region = region.name
            flashAddress = region.flashAddress
            previousSHA256 = SHA256.hash(data: old).hex
            proposedSHA256 = SHA256.hash(data: proposed).hex
            changedOffsets = old.indices.filter { old[$0] != proposed[$0] }
            readSelector = selector
            writeCommand = write
            self.selectorByte = selectorByte
            originalPage = old
            proposedPage = proposed
            reports = changedOffsets.isEmpty ? [] : FF13WriteReport.pagedWrite(proposed, command: write, selection: selectorByte)
        }

        private enum CodingKeys: String, CodingKey {
            case region, flashAddress, previousSHA256, proposedSHA256, changedOffsets, reports
        }

        func writeStep(original: BackedUpRegion) throws -> ConfigurationWriteTransaction.Step {
            try .init(original: original, selector: readSelector,
                      write: .pages(command: writeCommand, selection: selectorByte), payload: proposedPage)
        }

        // Exercised against the isolated firmware channel. The CLI only emits the draft.
        func applyAndRead(via channel: some ReadChannel, send: (Data, Int) async throws -> Void) async throws -> Data {
            let before = try await PagedRead.fetch(readSelector, via: channel)
            guard before.bytes == originalPage else { throw QKError("\(region) 的当前页与草稿的备份不符") }
            if reports.isEmpty { return before.bytes }
            for report in reports { try await report.exchange(send: send, get: channel.get) }
            let read = try await PagedRead.fetch(readSelector, via: channel)
            guard read.bytes == proposedPage else {
                throw QKError("\(region) 的整页读回与草稿不符")
            }
            return read.bytes
        }
    }

    let pages: [Page]

    package static func prepare(backup: Data, edits: Data) throws -> Self {
        let edit = try decodeEdit(edits)
        return try prepare(backup: ConfigurationBackup.validated(backup), edit: edit)
    }

    static func decodeEdit(_ edits: Data) throws -> Edit {
        do { return try JSONDecoder().decode(Edit.self, from: edits) }
        catch { throw QKError("无法读取灯带或通用设置的编辑 JSON") }
    }

    static func prepare(backup: ConfigurationBackup, edit: Edit) throws -> Self {
        var pages: [Page] = []
        if let keyboard = edit.keyboard {
            let region = try bank(named: "generalSettings", in: backup)
            let old = Data(region.bytes.prefix(64))
            let proposed = try editKeyboard(keyboard, over: old)
            // A displayed format edit uses the variant seen in manual time sync.
            let target: SettingsPageWrite.Target = keyboard.clockHours == nil && keyboard.dateOrder == nil
                ? .keyboardSettings : .screenFormats
            pages.append(Page(region: region, old: old, proposed: proposed, selector: .generalSettings,
                              write: target.region.command, selectorByte: target.selection))
        }
        if let lighting = edit.lighting {
            let region = try bank(named: "lightingProfile", in: backup)
            let old = Data(region.bytes.prefix(64))
            let proposed = try editLighting(lighting, over: old)
            pages.append(Page(region: region, old: old, proposed: proposed, selector: .lightingProfile,
                              write: 0x13, selectorByte: 0))
        }
        guard !pages.isEmpty else { throw QKError("请提供 keyboard 或 lighting 的编辑") }
        return Self(pages: pages)
    }

    private static func bank(named name: String, in backup: ConfigurationBackup) throws -> BackedUpRegion {
        guard let region = backup.regions.first(where: { $0.name == name }), region.bytes.count >= 64 else {
            throw QKError("备份缺少 \(name) 的 64 字节页")
        }
        return region
    }

    static func editKeyboard(_ edit: Edit.Keyboard, over old: Data) throws -> Data {
        guard edit.sleepMinutes != nil || edit.debounce != nil || edit.clockHours != nil || edit.dateOrder != nil else {
            throw QKError("keyboard 至少需要一个设置项")
        }
        var page = old
        if let minutes = edit.sleepMinutes {
            guard let index = KeyboardSettingsEdit.sleepMinutes.firstIndex(of: minutes) else {
                throw QKError("无线休眠需为 1、2、5 或 10 分钟")
            }
            page[6] = UInt8(index)
        }
        if let debounce = edit.debounce {
            guard DebounceSetting(code: debounce).requiredStableScans != nil else { throw QKError("消抖档须为 1 到 5") }
            page[8] = debounce
        }
        if let hours = edit.clockHours {
            guard hours == 12 || hours == 24 else { throw QKError("时制须为 12 或 24") }
            page[9] = hours == 12 ? 1 : 0
        }
        if let order = edit.dateOrder { page[10] = order == .monthDay ? 0 : 1 }
        if page != old { page.replaceSubrange(62..<64, with: [0xaa, 0x55]) }
        return page
    }

    static func editLighting(_ edit: LightingEdit, over old: Data) throws -> Data {
        guard edit.mode != nil || edit.rgb != nil || edit.colorful != nil || edit.brightness != nil || edit.speed != nil else {
            throw QKError("lighting 至少需要一个设置项")
        }
        let mode = edit.mode ?? old[0]
        guard let fields = LightingProfile.modes[mode]?.fields else { throw QKError("灯带模式须为 0 到 5") }
        var page = old
        page[0] = mode
        if let brightness = edit.brightness {
            guard fields.contains(.brightness), brightness <= 5 else { throw QKError("当前灯带模式的亮度设置无效") }
            page[9] = brightness
        }
        if let speed = edit.speed {
            guard fields.contains(.speed), speed <= 5 else { throw QKError("当前灯带模式的速度设置无效") }
            page[10] = speed
        }
        if edit.rgb != nil || edit.colorful != nil {
            guard fields.contains(.color) else { throw QKError("当前灯带模式没有颜色设置") }
            if let rgb = edit.rgb {
                let hex = rgb.hasPrefix("#") ? String(rgb.dropFirst()) : rgb
                guard hex.utf8.count == 6, hex.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                      let value = UInt32(hex, radix: 16) else { throw QKError("颜色须为六位十六进制 RGB") }
                page[1] = UInt8(truncatingIfNeeded: value >> 16)
                page[2] = UInt8(truncatingIfNeeded: value >> 8)
                page[3] = UInt8(truncatingIfNeeded: value)
            }
            if let colorful = edit.colorful { page[8] = colorful ? 1 : 0 }
        }
        page.replaceSubrange(14..<16, with: [0xaa, 0x55])
        return page
    }
}
