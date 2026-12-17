import Foundation

/// This policy is only used at the hardware boundary. Offline images and
/// successful replays cannot establish that a connected board is recoverable.
package enum LiveWritePolicy {
    enum Sector: String {
        case lighting = "灯效"

        // No live session currently carries independent whole-sector evidence.
        var allowed: Bool { false }

        func requireCoverage() throws {
            guard allowed else {
                throw QKError("未确认当前键盘的完整扇区可恢复，已停用\(rawValue)写入")
            }
        }
    }
}
