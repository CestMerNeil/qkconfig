import QKCore
import SwiftUI

@available(macOS 26, *)
struct DeviceSettingsView: View {
    @ObservedObject var device: WiredDeviceModel
    @Binding var language: AppLanguage

    var body: some View {
        let configuration = device.state.configuration
        let snapshotID = device.state.snapshotID
        Form {
            Section {
                HStack(spacing: 20) {
                    KeyboardIllustration().frame(width: 146)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "QK65 V2").font(.title2.bold())
                        if let configuration {
                            let hostLayout = ["mac": appLocalized("Mac 模式"), "windows": appLocalized("Windows 模式")][configuration.boardHostLayout?.rawValue ?? ""]
                            HStack(spacing: 12) {
                                Label(appLocalized("固件 \(version(configuration.firmware.flashRelease))"), systemImage: "cpu")
                                if let hostLayout {
                                    Label {
                                        Text(hostLayout)
                                    } icon: {
                                        Image(systemName: "keyboard")
                                    }
                                    .help(appLocalized("「键盘模式」读取自键盘硬件当前所处的 Win/Mac 档位（并非当前 Mac 系统）；若显示为 Windows 模式，说明键盘本身切在 Windows 档。"))
                                } else {
                                    Label(appLocalized("未收到模式通知"), systemImage: "keyboard")
                                }
                            }
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        } else {
                            Text(appLocalized("请通过 USB 连接并读取 QK65 V2。"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .padding(.vertical, 10)
            } header: {
                Text(appLocalized("设备"))
            }

            Section {
                if let configuration, let snapshotID,
                   HIDTransport.supportsKeyboardSettingsWrite(configuration),
                   let minutes = configuration.savedPages.storedWirelessSleep?.idleTimeoutMinutes,
                   let level = configuration.savedPages.storedDebounce?.code {
                    HStack(alignment: .center, spacing: 16) {
                        Text(appLocalized("无线休眠"))
                            .accessibilityIdentifier("keyboard-label-sleep")
                        Spacer(minLength: 12)
                        Picker(appLocalized("无线休眠"), selection: Binding(get: { minutes }, set: { value in
                            device.applyProfile(.keyboardSettings(.init(sleepMinutes: value, debounce: nil)), snapshotID: snapshotID)
                        })) {
                            ForEach(KeyboardSettingsEdit.sleepMinutes, id: \.self) { value in
                                Text(appLocalized("\(value) 分钟")).tag(value)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.large)
                        .frame(minWidth: 280, maxWidth: 380)
                        .accessibilityIdentifier("keyboard-settings-sleep")
                    }
                    .frame(minHeight: 38)
                    .disabled(device.keymapWritesBlocked || !device.keyboardSettingsState.canEdit)

                    HStack(alignment: .center, spacing: 16) {
                        Text(appLocalized("按键消抖"))
                            .accessibilityIdentifier("keyboard-label-debounce")
                        Spacer(minLength: 12)
                        Picker(appLocalized("按键消抖"), selection: Binding(get: { level }, set: { value in
                            device.applyProfile(.keyboardSettings(.init(sleepMinutes: nil, debounce: value)), snapshotID: snapshotID)
                        })) {
                            ForEach(KeyboardSettingsEdit.debounceLevels, id: \.self) { value in
                                Text(appLocalized("第 \(value) 档")).tag(value)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.large)
                        .frame(minWidth: 280, maxWidth: 380)
                        .accessibilityIdentifier("keyboard-settings-debounce")
                    }
                    .frame(minHeight: 38)
                    .disabled(device.keymapWritesBlocked || !device.keyboardSettingsState.canEdit)
                } else {
                    Text(appLocalized("请通过 USB 连接并读取 QK65 V2。"))
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text(appLocalized("键盘设置"))
            } footer: {
                Text(appLocalized("无线休眠控制无线连接空闲后进入低功耗的时间；按键消抖过滤机械触点抖动，档位越高防双击越强，触发延迟略增。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker(appLocalized("应用语言"), selection: $language) {
                    Text(verbatim: "简体中文").tag(AppLanguage.simplifiedChinese)
                    Text(verbatim: "English").tag(AppLanguage.english)
                }
                .accessibilityIdentifier("app-language")
            } header: {
                Text(appLocalized("通用"))
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 800)
    }
}
