import QKCore
import SwiftUI

@available(macOS 26, *)
struct FloatingActivityOverlay: View {
    enum Page {
        case keys, test, macros, lighting, screen, settings
    }

    enum ScreenTab {
        case library, clock
    }

    enum Content: Equatable {
        case spinner(text: LocalizedStringResource, id: String)
        case success(text: LocalizedStringResource, id: String, value: LocalizedStringResource?)
        case failure(title: LocalizedStringResource, detail: String?, id: String, rereadID: String?)
        case progressBar(title: LocalizedStringResource, completed: Int?, total: Int?, id: String)

        var isTransientSuccess: Bool {
            if case .success = self { return true }
            return false
        }

        var isInteractive: Bool {
            if case .failure = self { return true }
            return false
        }

        var signature: String {
            switch self {
            case .spinner(_, let id): "spinner-\(id)"
            case .success(_, let id, _): "success-\(id)"
            case .failure(_, let detail, let id, _): "failure-\(id)-\(detail ?? "")"
            case .progressBar(_, let completed, let total, let id): "bar-\(id)-\(completed ?? -1)-\(total ?? -1)"
            }
        }
    }

    private struct PhaseSnapshot: Equatable {
        let keymapWritingOrIdle: Bool
        let layoutWritingOrIdle: Bool
        let macroWritingOrIdle: Bool
        let lightingReadyOrWriting: Bool
        let settingsWritingOrIdle: Bool
        let screenIdleOrActive: Bool
        let hasFileMessage: Bool
    }

    @ObservedObject var device: WiredDeviceModel
    let activePage: Page?
    let screenTab: ScreenTab
    let fileMessage: LocalizedStringResource?
    let showLayoutFeedback: Bool
    let dismissFileMessage: () -> Void

    @State private var dismissed: Set<String> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var phaseSnapshot: PhaseSnapshot {
        let keymapReset = switch device.keymapState {
        case .idle, .writing: true
        case .verified, .failed: false
        }
        let layoutReset = switch device.layoutState {
        case .idle, .writing: true
        case .verified, .failed: false
        }
        let macroReset = switch device.macroState {
        case .idle, .writing: true
        case .verified, .failed: false
        }
        let lightingReset = switch device.lightingState {
        case .unavailable, .ready, .writing: true
        case .verified, .failed: false
        }
        let settingsReset = switch device.keyboardSettingsState {
        case .idle, .writing: true
        case .verified, .failed: false
        }
        let screenReset = switch device.screenState {
        case .idle, .packing, .connecting, .uploading, .syncingClock: true
        case .uploaded, .uploadFailed, .clockSynced, .clockFailed: false
        }
        return PhaseSnapshot(
            keymapWritingOrIdle: keymapReset,
            layoutWritingOrIdle: layoutReset,
            macroWritingOrIdle: macroReset,
            lightingReadyOrWriting: lightingReset,
            settingsWritingOrIdle: settingsReset,
            screenIdleOrActive: screenReset,
            hasFileMessage: fileMessage != nil
        )
    }

    var body: some View {
        let current = resolvedContent
        let visible = current.flatMap { dismissed.contains($0.signature) ? nil : $0 }
        Group {
            if let visible {
                banner(for: visible)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 18)
                    .allowsHitTesting(visible.isInteractive)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: visible?.signature)
        .task(id: visible?.signature) {
            guard let visible, visible.isTransientSuccess else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            dismissed.insert(visible.signature)
            if case .success(_, let id, _) = visible, id == "layout-save-status" {
                dismissFileMessage()
            }
        }
        .onChange(of: phaseSnapshot) { _, snap in
            if snap.keymapWritingOrIdle {
                dismissed = dismissed.filter { !$0.hasPrefix("success-keymap-") && !$0.hasPrefix("failure-keymap-") }
            }
            if snap.layoutWritingOrIdle {
                dismissed = dismissed.filter { !$0.hasPrefix("success-layout-write-") && !$0.hasPrefix("failure-layout-write-") }
            }
            if !snap.hasFileMessage {
                dismissed.remove("success-layout-save-status")
            }
            if snap.macroWritingOrIdle {
                dismissed = dismissed.filter { !$0.hasPrefix("success-macro-") && !$0.hasPrefix("failure-macro-") }
            }
            if snap.lightingReadyOrWriting {
                dismissed = dismissed.filter { !$0.hasPrefix("failure-lighting-") }
            }
            if snap.settingsWritingOrIdle {
                dismissed = dismissed.filter { !$0.hasPrefix("success-keyboard-settings-") && !$0.hasPrefix("failure-keyboard-settings-") }
            }
            if snap.screenIdleOrActive {
                dismissed = dismissed.filter { !$0.hasPrefix("success-tft-") && !$0.hasPrefix("failure-tft-") }
            }
        }
    }

    var resolvedContent: Content? {
        switch activePage {
        case .keys:
            if showLayoutFeedback {
                switch device.layoutState {
                case .writing:
                    return .progressBar(title: appLocalized("正在写入布局"), completed: nil, total: nil, id: "layout-write-status")
                case .verified:
                    return .success(text: appLocalized("已读回核对键位和宏"), id: "layout-write-status", value: nil)
                case .failed(let reason):
                    return .failure(title: appLocalized("布局写入未确认"), detail: reason, id: "layout-write-status", rereadID: "layout-write-reread")
                case .idle:
                    break
                }
            }
            if let fileMessage {
                return .success(text: fileMessage, id: "layout-save-status", value: nil)
            }
            switch device.keymapState {
            case .writing:
                return .spinner(text: appLocalized("正在写入键位"), id: "keymap-writing")
            case .verified:
                return .success(text: appLocalized("已写入键盘，读回一致"), id: "keymap-verified", value: nil)
            case .failed(let reason):
                return .failure(title: appLocalized("键位写入未确认"), detail: reason, id: "keymap-error", rereadID: "keymap-error-reread")
            case .idle:
                return nil
            }

        case .macros:
            switch device.macroState {
            case .writing:
                return .spinner(text: appLocalized("正在写入宏"), id: "macro-write-status")
            case .verified:
                return .success(text: appLocalized("宏已写入键盘并读回核对"), id: "macro-write-status", value: nil)
            case .failed(let reason):
                return .failure(title: appLocalized("宏写入未确认"), detail: reason, id: "macro-write-status", rereadID: "macro-write-reread")
            case .idle:
                return nil
            }

        case .lighting:
            switch device.lightingState {
            case .failed(_, let reason):
                return .failure(title: appLocalized("灯带更新失败"), detail: reason, id: "lighting-error", rereadID: "lighting-reread")
            case .unavailable, .ready, .writing, .verified:
                return nil
            }

        case .screen:
            switch screenTab {
            case .library:
                switch device.screenState {
                case .packing(let destination):
                    return .progressBar(title: appLocalized("正在编码第 \(destination.rawValue) 槽素材"), completed: nil, total: nil, id: "tft-upload-encoding")
                case .connecting:
                    return .progressBar(title: appLocalized("正在连接键盘屏幕"), completed: nil, total: nil, id: "tft-upload-progress")
                case .uploading(let destination, .syncingClock):
                    return .progressBar(title: appLocalized("正在同步时钟并准备第 \(destination.rawValue) 槽"), completed: nil, total: nil, id: "tft-upload-progress")
                case .uploading(let destination, .sending(let completed, let total)):
                    return .progressBar(title: appLocalized("第 \(destination.rawValue) 槽 · 已收到 \(completed)/\(total) 个数据块回执"),
                                        completed: completed, total: total, id: "tft-upload-progress")
                case .uploading(let destination, .finishing):
                    return .progressBar(title: appLocalized("正在结束第 \(destination.rawValue) 槽传输"), completed: nil, total: nil, id: "tft-upload-progress")
                case .uploaded(let destination, let receipt):
                    return .success(text: appLocalized("第 \(destination.rawValue) 槽传输完成，请看键盘屏幕"),
                                    id: "tft-upload-complete",
                                    value: appLocalized("收到 \(receipt.progressReports) 个数据块回执"))
                case .uploadFailed(let destination, let reason) where device.screenRestartReason == nil:
                    return .failure(title: appLocalized("第 \(destination.rawValue) 槽上传失败"), detail: reason, id: "tft-upload-failed", rereadID: nil)
                default:
                    return nil
                }

            case .clock:
                switch device.screenState {
                case .syncingClock:
                    return .spinner(text: appLocalized("正在同步时钟并读回格式"), id: "tft-clock-progress")
                case .clockSynced(let receipt):
                    let detail = receipt.localDateTime.replacingOccurrences(of: "T", with: " ")
                    return .success(text: appLocalized("时钟格式读回一致 · \(detail)"), id: "tft-clock-complete", value: nil)
                case .clockFailed(let reason):
                    return .failure(title: appLocalized("时钟同步失败"), detail: reason, id: "tft-clock-failed", rereadID: nil)
                default:
                    return nil
                }
            }

        case .settings:
            switch device.keyboardSettingsState {
            case .writing:
                return .spinner(text: appLocalized("正在写入通用设置"), id: "keyboard-settings-writing")
            case .verified:
                return .success(text: appLocalized("通用设置已写入键盘"), id: "keyboard-settings-verified", value: nil)
            case .failed(let reason):
                return .failure(title: appLocalized("通用设置写入失败"), detail: reason, id: "keyboard-settings-error", rereadID: "keyboard-settings-reread")
            case .idle:
                return nil
            }

        case .test, .none:
            return nil
        }
    }

    @ViewBuilder
    private func banner(for content: Content) -> some View {
        switch content {
        case .spinner(let text, let id):
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(text)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(id)

        case .success(let text, let id, let value):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text(text)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
            .accessibilityElement(children: .combine)
            .accessibilityValue(value.map { Text($0) } ?? Text(""))
            .accessibilityIdentifier(id)

        case .progressBar(let title, let completed, let total, let id):
            VStack(alignment: .leading, spacing: 8) {
                if let completed, let total, total > 0 {
                    ProgressView(value: Double(completed), total: Double(total)) {
                        Text(title)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                    .progressViewStyle(.linear)
                    .accessibilityIdentifier(id)
                } else {
                    ProgressView {
                        Text(title)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                    .progressViewStyle(.linear)
                    .accessibilityIdentifier(id)
                }
            }
            .frame(width: 360)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
            .shadow(color: .black.opacity(0.16), radius: 14, y: 6)

        case .failure(let title, let detail, let id, let rereadID):
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(id)

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if let rereadID {
                        Button(appLocalized("重新读取键盘")) {
                            device.refresh()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(device.writeInProgress || device.state.isReading)
                        .accessibilityIdentifier(rereadID)
                    }
                    Button {
                        dismissed.insert(content.signature)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
                    .accessibilityLabel(appLocalized("关闭"))
                }
            }
            .frame(maxWidth: 500)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
            .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        }
    }
}
