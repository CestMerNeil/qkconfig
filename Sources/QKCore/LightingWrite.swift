import CryptoKit
import Foundation

struct LightingWrite: Sendable {
    private let write: SettingsPageWrite

    init(_ edit: LightingEdit, baseline: LightingReadback) throws {
        try self.init(edit, observed: baseline.page, expectedPageSHA256: baseline.pageSHA256)
    }

    init(_ edit: LightingEdit, observed: PagedRead, expectedPageSHA256: String) throws {
        guard SHA256.hash(data: observed.bytes).hex == expectedPageSHA256 else {
            throw QKError("灯带配置快照不一致，请重新读取后再调整")
        }
        guard let profile = LightingProfile(page: observed.bytes), profile.modeName != nil else {
            throw QKError("板上灯效页格式无法识别")
        }
        let payload = try SettingsEditDraft.editLighting(edit, over: observed.bytes)
        write = try SettingsPageWrite(.lighting, observed: observed, replacement: payload)
    }

    func apply(via channel: some ReadChannel & Sendable,
               send: @escaping @Sendable (Data, Int) async throws -> Void,
               waitForIdle: @escaping @Sendable () async throws -> Void) async throws -> LightingReadback {
        let page = try await write.apply(via: channel, device: nil, send: send, waitForIdle: waitForIdle)
        guard let result = LightingReadback(page) else { throw QKError("灯效读回格式不匹配") }
        return result
    }
}
