import QKCore
import SwiftUI

struct WindowCommandActions {
    let openLayout: () -> Void
    let canOpenLayout: Bool
    let saveLayout: (() -> Void)?
    let rereadDevice: () -> Void
    let canRereadDevice: Bool
}

private struct WindowCommandActionsKey: FocusedValueKey {
    typealias Value = WindowCommandActions
}

extension FocusedValues {
    var windowCommands: WindowCommandActions? {
        get { self[WindowCommandActionsKey.self] }
        set { self[WindowCommandActionsKey.self] = newValue }
    }
}

@main
@MainActor
struct QKConfigApp: App {
    @AppStorage("appearance.appLanguage") private var language: AppLanguage = OfficialAppLanguage.usesChinese(.current) ? .simplifiedChinese : .english

    static let brandIcon = Bundle.main.url(forResource: "logo", withExtension: "icns").flatMap(NSImage.init(contentsOf:))

    var body: some Scene {
        Window("QK65 Config", id: "configuration") {
            if #available(macOS 26, *) {
                ConfigurationWindow(language: $language)
                    .frame(minWidth: 900, minHeight: 600)
                    .environment(\.locale, language.locale)
            } else {
                VStack(spacing: 8) {
                    Text("QK65 Config").font(.title)
                    Text("图形界面需要 macOS 26 或更新版本。")
                }
                .padding(32)
            }
        }
        .defaultSize(width: 1140, height: 760)
        .windowToolbarStyle(.unified)
        .commands { WindowMenuCommands() }
    }
}

private struct WindowMenuCommands: Commands {
    @FocusedValue(\.windowCommands) private var commands

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button(appLocalized("打开布局")) {
                commands?.openLayout()
            }
            .keyboardShortcut("o", modifiers: .command)
            .disabled(commands?.canOpenLayout != true)

            Button(appLocalized("保存到文件")) {
                commands?.saveLayout?()
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(commands?.saveLayout == nil)

            Divider()

            Button(appLocalized("重新读取键盘")) {
                commands?.rereadDevice()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(commands?.canRereadDevice != true)
        }
    }
}
