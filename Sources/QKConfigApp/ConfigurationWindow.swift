import QKCore
import SwiftUI
import UniformTypeIdentifiers

@available(macOS 26, *)
struct ConfigurationWindow: View {
    @Binding var language: AppLanguage
    @Environment(\.locale) private var locale
    private let offline = CommandLine.arguments.contains("--offline")

    private enum Page: String, CaseIterable, Identifiable {
        case keys = "键位"
        case test = "按键测试"
        case macros = "宏"
        case lighting = "灯带"
        case screen = "TFT 屏幕"
        case settings = "设备信息"

        var id: Self { self }

        var tint: Color {
            switch self {
            case .keys: .blue
            case .test: .teal
            case .macros: .indigo
            case .lighting: .orange
            case .screen: .purple
            case .settings: .gray
            }
        }

        var icon: String {
            switch self {
            case .keys: "keyboard"
            case .test: "waveform"
            case .macros: "command"
            case .lighting: "lightbulb.led"
            case .screen: "display"
            case .settings: "gearshape.fill"
            }
        }

        var overlayPage: FloatingActivityOverlay.Page {
            switch self {
            case .keys: .keys
            case .test: .test
            case .macros: .macros
            case .lighting: .lighting
            case .screen: .screen
            case .settings: .settings
            }
        }
    }

    enum ScreenTab: String, CaseIterable, Hashable {
        case library = "素材"
        case clock = "时钟"

        var overlayTab: FloatingActivityOverlay.ScreenTab {
            switch self {
            case .library: .library
            case .clock: .clock
            }
        }
    }

    private struct Workspace {
        enum Source {
            case device(WiredConfiguration, UUID)
            case file(KeymapProfile, String)

            func layout(_ value: Int32?) -> Result<PhysicalKeyLayout, Error> {
                Result {
                    switch self {
                    case .device(let configuration, _):
                        try PhysicalKeyLayout.prepare(configuration: configuration, layoutValue: value)
                    case .file(let profile, _):
                        try profile.physicalLayout(layoutValue: value)
                    }
                }
            }
        }

        struct EditState: Equatable {
            let layoutValue: Int32?
            let draft: KeymapDraft
        }

        let id = UUID()
        // Draft changes are drawn over the layout. Only the source and physical
        // switches affect the underlying positions and layer assignments.
        private(set) var layout: Result<PhysicalKeyLayout, Error>
        var source: Source {
            didSet { layout = source.layout(layoutValue) }
        }
        let recovered: Bool
        var layoutValue: Int32? {
            didSet {
                if oldValue != layoutValue { layout = source.layout(layoutValue) }
            }
        }
        var draft = KeymapDraft()
        var lastSaved: EditState?

        init(source: Source, recovered: Bool = false) {
            self.source = source
            self.recovered = recovered
            let value: Int32? = if case .file(let profile, _) = source { profile.layoutValue } else { nil }
            layoutValue = value
            layout = source.layout(value)
        }

        init?(_ state: WiredDeviceModel.State) {
            guard case .ready(let configuration, let id) = state else { return nil }
            self.init(source: .device(configuration, id))
        }

        var edits: EditState { EditState(layoutValue: layoutValue, draft: draft) }

        var showsFile: Bool {
            if case .file = source { return true }
            return false
        }

        var name: String {
            switch source {
            case .device: "QK65 V2"
            case .file(_, let name): name
            }
        }

        var hasEdits: Bool {
            if draft.count != 0 { return true }
            switch source {
            case .device: return layoutValue != nil
            case .file(let profile, _): return layoutValue != profile.layoutValue
            }
        }

        var hasUnsavedEdits: Bool {
            lastSaved.map { $0 != edits } ?? (recovered || hasEdits)
        }

        func xml(includingMacros: Bool = true) throws -> Data {
            switch source {
            case .device(let configuration, _):
                try DeviceLayoutExport.xml(configuration: configuration, layoutValue: layoutValue, draft: draft, includingMacros: includingMacros)
            case .file(let profile, _):
                try profile.xml(layoutValue: layoutValue, draft: draft)
            }
        }
    }

    struct LayoutApplication {
        let workspaceID: UUID
        let snapshotID: UUID
        let xml: Data
        let disabledKeyCount: Int

        init(workspaceID: UUID, snapshotID: UUID, xml: Data, configuration: WiredConfiguration) throws {
            self.workspaceID = workspaceID
            self.snapshotID = snapshotID
            self.xml = xml
            disabledKeyCount = try OfficialLayout.inspect(xml).newDisablesFromCode256(in: configuration)
        }

        @MainActor
        func apply(to device: WiredDeviceModel, confirmed: Bool = false) -> Bool {
            guard confirmed || disabledKeyCount == 0,
                  device.state.snapshotID == snapshotID, device.canApplyLayout else { return false }
            device.applyProfile(.layout(xml), snapshotID: snapshotID)
            return true
        }
    }

    private enum WorkspaceAction {
        case openFile
        case readDevice
        case selectDevice(USBPresence.Device)
        case returnToDevice
    }

    @AppStorage("keymap.recoveryXML") private var recoveryXML: Data?
    @StateObject private var device = WiredDeviceModel()
    @State private var selection: Page? = .keys
    @State private var page: Page = .keys
    @State private var keymapDepartures = 0
    @State private var discoveryAttempt = 0
    @State private var macroDraft: MacroWorkspaceView.Draft?
    @State private var hasOpenedMacros = false
    @State private var macroDepartures = 0
    @State private var clockDraft: ScreenFormatView.SnapshotDraft?
    @State private var screenTab: ScreenTab = .library
    @State private var workspace: Workspace?
    @State private var pendingAction: WorkspaceAction?
    @State private var confirmingDiscard = false
    @State private var exporting = false
    @State private var exportDocument: LayoutDocument?
    @State private var exportedEdits: Workspace.EditState?
    @State private var offeringKeysOnly = false
    @State private var fileMessage: LocalizedStringResource?
    @State private var appliedWorkspaceID: UUID?
    @State private var pendingLayout: LayoutApplication?
    @State private var showingFileError = false
    @State private var fileError = ""

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            pageContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    FloatingActivityOverlay(
                        device: device,
                        activePage: activePage?.overlayPage,
                        screenTab: screenTab.overlayTab,
                        fileMessage: fileMessage,
                        showLayoutFeedback: (workspace?.showsFile == true) || appliedWorkspaceID == workspace?.id,
                        dismissFileMessage: { fileMessage = nil }
                    )
                }
                .navigationTitle(Text(verbatim: localizedPageTitle))
                .toolbar { toolbar }
                .safeAreaInset(edge: .top) {
                    if device.recoveryRequired {
                        HStack(spacing: 12) {
                            Label(recoveryMessage, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Spacer()
                            Button(appLocalized("查看恢复目录")) {
                                do { NSWorkspace.shared.open(try WriteRecoveryRecord.directory()) }
                                catch { fileError = String(describing: error); showingFileError = true }
                            }
                            .buttonStyle(.bordered)
                            Button(appLocalized("重新检查")) { device.scanRecovery() }
                                .buttonStyle(.borderedProminent)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial)
                    }
                }

        }
        .focusedSceneValue(\.windowCommands, windowCommandActions)
        .navigationSplitViewStyle(.balanced)
        .onAppear { restoreUnsavedWorkspace(overlaying: device.state.configuration) }
        .task(id: discoveryAttempt) {
            if !offline { await device.watch() }
        }
        .onReceive(device.$state, perform: updateWorkspace)
        .onReceive(device.$layoutState) { state in
            guard case .verified = state, let current = workspace, current.showsFile,
                  appliedWorkspaceID == current.id, !current.hasUnsavedEdits,
                  var updated = Workspace(device.state) else { return }
            updated.layoutValue = current.layoutValue
            updated.lastSaved = updated.edits
            workspace = updated
            appliedWorkspaceID = updated.id
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .xml,
                      defaultFilename: "QK65V2-Layout", onCompletion: finishExport)
        .alert(appLocalized("禁用这些键并应用布局？"), isPresented: Binding(
            get: { pendingLayout != nil }, set: { if !$0 { pendingLayout = nil } }
        ), presenting: pendingLayout) { request in
            Button(appLocalized("禁用并应用"), role: .destructive) {
                if activePage == .keys, workspace?.id == request.workspaceID, request.apply(to: device, confirmed: true) {
                    appliedWorkspaceID = request.workspaceID
                }
            }
            Button(appLocalized("取消"), role: .cancel) {}
        } message: { request in
            Text(appLocalized("按原厂导入规则，XML 中的 256 表示禁用。此布局将禁用 \(request.disabledKeyCount) 个键位，可能涉及整层。"))
        }
        .alert(appLocalized("布局文件操作失败"), isPresented: $showingFileError) {
            Button(appLocalized("好"), role: .cancel) {}
        } message: {
            Text(fileError)
        }
        .alert(appLocalized("宏无法保存到布局文件"), isPresented: $offeringKeysOnly) {
            Button(appLocalized("只保存键位")) { exportLayout(includingMacros: false) }
            Button(appLocalized("取消"), role: .cancel) {}
        } message: {
            Text(appLocalized("只保存四层键位。生成的 XML 不含宏，板上的配置仍然保留。"))
        }
        .confirmationDialog(appLocalized("放弃未保存的编辑？"), isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button(appLocalized("放弃并继续"), role: .destructive) {
                if let pendingAction { perform(pendingAction) }
                pendingAction = nil
            }
            Button(appLocalized("取消"), role: .cancel) { pendingAction = nil }
        } message: {
            Text(appLocalized("先将改动保存到布局文件，之后还可以重新打开。"))
        }
    }

    private var recoveryMessage: LocalizedStringResource {
        if device.recoveryScanFailed {
            return appLocalized("无法检查恢复文件，已暂停设备写入。")
        }
        if device.recoveryRecords.contains(where: { $0.operation == .generalSettings }) {
            return appLocalized("通用设置写入未确认。记录仅含原页和目标页，不含九区备份。请核对后移出恢复目录，再重新检查。")
        }
        return appLocalized("发现未完成的写入记录。请核对备份并移出恢复目录，再重新检查。")
    }

    private var localizedPageTitle: String {
        var resource = appLocalized(key: page.rawValue)
        resource.locale = locale
        return String(localized: resource)
    }

    private var activePage: Page? {
        (selection ?? .keys) == page ? page : nil
    }

    private func select(_ target: Page?) {
        if (selection ?? .keys) == .keys, (target ?? .keys) != .keys {
            keymapDepartures += 1
        }
        if selection == .macros, target != .macros { macroDepartures += 1 }
        selection = target
    }

    private func show(_ target: Page) {
        select(target)
        page = target
    }

    private var windowCommandActions: WindowCommandActions {
        let canSave = activePage == .keys && workspace != nil && !device.layoutState.isWriting &&
            !(workspace.map(isCurrentDevice) == true && device.keymapState.isWriting)
        return WindowCommandActions(
            openLayout: { request(.openFile) },
            canOpenLayout: !device.layoutState.isWriting,
            saveLayout: canSave ? { exportLayout() } : nil,
            rereadDevice: { request(.readDevice) },
            canRereadDevice: !(offline || device.state.isReading || device.writeInProgress)
        )
    }

    private var sidebar: some View {
        List(selection: Binding<Page?>(get: { selection }, set: { target in select(target) })) {
            Section(appLocalized("键盘")) {
                sidebarRows([.keys, .test])
            }
            Section(appLocalized("自定义")) {
                sidebarRows([.macros, .lighting, .screen])
            }
            Section(appLocalized("设备")) {
                sidebarRows([.settings])
            }
        }
        .task(id: selection) {
            let target = selection ?? .keys
            guard target != page else { return }
            await Task.yield()
            guard !Task.isCancelled, target == (selection ?? .keys) else { return }
            if target == .macros { hasOpenedMacros = true }
            page = target
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 184, ideal: 206, max: 248)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                deviceStatus
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Divider().padding(.horizontal, 14)
            }
        }
    }

    private func sidebarRows(_ pages: [Page]) -> some View {
        ForEach(pages) { page in
            HStack(spacing: 10) {
                SymbolTile(icon: page.icon, tint: page.tint)
                Text(appLocalized(key: page.rawValue)).lineLimit(1)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .tag(page)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if activePage == .screen {
            ToolbarItem(placement: .principal) {
                NativeSegmentedControl(
                    selection: $screenTab,
                    options: ScreenTab.allCases.map { ($0, localized($0.rawValue)) },
                    compact: true
                )
                .frame(width: 200)
                .accessibilityLabel(appLocalized("TFT 页面"))
                .accessibilityIdentifier("tft-tab")
            }
        }

        if activePage == .keys {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    request(.openFile)
                } label: {
                    Label(appLocalized("打开布局"), systemImage: "folder")
                }
                .accessibilityIdentifier("open-layout-file")
                .help(appLocalized("打开本地 QK 布局 XML"))
                .keyboardShortcut("o", modifiers: .command)
                .disabled(device.layoutState.isWriting)

                if let workspace {
                    Button {
                        exportLayout()
                    } label: {
                        Label(appLocalized("保存到文件"), systemImage: "square.and.arrow.down")
                    }
                    .help(appLocalized("将当前编辑的布局保存为 XML"))
                    .keyboardShortcut("s", modifiers: .command)
                    .accessibilityIdentifier("save-layout-file")
                    .disabled(device.layoutState.isWriting || (isCurrentDevice(workspace) && device.keymapState.isWriting))
                }
            }

            ToolbarSpacer(.fixed, placement: .primaryAction)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                request(.readDevice)
            } label: {
                Label(appLocalized("重新读取"), systemImage: "arrow.clockwise")
            }
            .help(appLocalized("重新读取键盘"))
            .keyboardShortcut("r", modifiers: .command)
            .disabled(offline || device.state.isReading || device.writeInProgress)
            .accessibilityIdentifier("read-device-keymap")
        }
    }

    private func localized(_ key: String) -> String {
        var resource = appLocalized(key: key)
        resource.locale = locale
        return String(localized: resource)
    }

    @ViewBuilder
    private func keyEditor(_ current: Workspace) -> some View {
        switch current.layout {
        case .success(let layout):
            let snapshotID = isCurrentDevice(current) ? device.state.snapshotID : nil
            let liveLayers = snapshotID == nil ? [] : device.state.configuration.map(HIDTransport.writableKeymapLayers) ?? []
            KeymapView(departures: keymapDepartures, layout: layout,
                       snapshotID: snapshotID,
                       liveLayers: liveLayers,
                       live: snapshotID == nil ? .idle : device.keymapState,
                       deviceWritesBlocked: activePage != .keys ||
                           (snapshotID != nil && (liveLayers.isEmpty ? device.writeInProgress : device.keymapWritesBlocked)),
                       apply: { key, layer, code in
                           if activePage == .keys, let snapshotID { device.applyKeymap(code, to: key, layer: layer, snapshotID: snapshotID) }
                       },
                       layoutValue: Binding(get: { workspace?.layoutValue }, set: {
                           guard activePage == .keys else { return }
                           workspace?.layoutValue = $0
                           workspaceDidChange()
                       }),
                       draft: Binding(get: { workspace?.draft ?? KeymapDraft() }, set: {
                           guard activePage == .keys else { return }
                           workspace?.draft = $0
                           workspaceDidChange()
                       })) {
                if current.showsFile || !isCurrentDevice(current) {
                    HStack(spacing: 12) {
                        workspaceHeading(current)
                        Spacer(minLength: 0)
                        workspaceActions(current)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .workspacePanel()
                }
            }
            .id(current.id)
            .disabled(current.showsFile && device.layoutState.isWriting)
        case .failure(let error):
            message("布局无法打开", icon: "exclamationmark.circle", description: String(describing: error))
        }
    }

    private func applyLayout(_ current: Workspace) {
        guard current.showsFile, case .ready(let configuration, let snapshotID) = device.state,
              device.canApplyLayout else { return }
        do {
            let request = try LayoutApplication(workspaceID: current.id, snapshotID: snapshotID,
                                                xml: current.xml(), configuration: configuration)
            if request.disabledKeyCount > 0 {
                pendingLayout = request
            } else if request.apply(to: device) {
                appliedWorkspaceID = current.id
            }
        } catch {
            showFileError(error)
        }
    }

    private func workspaceHeading(_ current: Workspace) -> some View {
        let title = current.recovered ? Text(appLocalized("未保存的布局草稿")) : Text(verbatim: current.name)
        return HStack(spacing: 6) {
            if current.showsFile {
                Image(systemName: "doc")
                    .accessibilityLabel(appLocalized("本地布局文件"))
                title.font(.headline).lineLimit(1).truncationMode(.middle)
            } else {
                Text(appLocalized("之前读取的键盘快照 · 改动保存到文件"))
            }
            if current.hasUnsavedEdits && !current.recovered {
                Circle().fill(.secondary).frame(width: 7, height: 7)
                    .accessibilityLabel(appLocalized("有未保存的改动"))
                    .help(appLocalized("有未保存的改动"))
            }
        }
    }

    @ViewBuilder
    private func workspaceActions(_ current: Workspace) -> some View {
        if current.showsFile || !isCurrentDevice(current) {
            HStack(spacing: 8) {
                Button(appLocalized("返回键盘")) { request(.returnToDevice) }
                    .buttonStyle(.bordered)
                    .disabled(device.layoutState.isWriting)
                if current.showsFile {
                    Button {
                        if activePage == .keys { applyLayout(current) }
                    } label: {
                        Label(appLocalized("应用到键盘"), systemImage: "keyboard")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!device.canApplyLayout)
                    .help(appLocalized("只向键盘写入 XML 中列出的键位和宏槽。空宏槽会清除对应的宏。物理布局选项仅用于预览和导出。"))
                    .accessibilityIdentifier("apply-layout")
                }
            }
            .fixedSize()
        }
    }

    private func isCurrentDevice(_ current: Workspace) -> Bool {
        guard case .device(_, let id) = current.source else { return false }
        return device.state.snapshotID == id
    }

    private var deviceStatus: some View {
        HStack(spacing: 10) {
            if let icon = QKConfigApp.brandIcon {
                BrandMarkView(image: icon)
            }
            VStack(alignment: .leading, spacing: 2) {
                if device.devices.count > 1 {
                    Menu {
                        ForEach(device.devices, id: \.usb.locationID) { target in
                            Button("QK65V2 · \(String(format: "%08X", target.usb.locationID))") {
                                if target != device.selected { request(.selectDevice(target)) }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: "QK65 V2").font(.title3.weight(.semibold))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .disabled(device.writeInProgress)
                } else {
                    Text(verbatim: "QK65 V2").font(.title3.weight(.semibold))
                }
                Group {
                    if offline {
                        Label(appLocalized("离线模式"), systemImage: "circle")
                            .foregroundStyle(.secondary)
                    } else if let configuration = device.state.configuration {
                        HStack(spacing: 5) {
                            Circle().fill(.green).frame(width: 7, height: 7)
                            Text(appLocalized("有线 · \(version(configuration.firmware.flashRelease))"))
                        }
                        .foregroundStyle(.secondary)
                    } else if device.state.isReading || device.connecting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(appLocalized(device.state.isReading ? "正在读取配置…" : "正在连接…"))
                        }
                        .foregroundStyle(.secondary)
                    } else if case .error = device.state {
                        Label(appLocalized("配置读取失败"), systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    } else {
                        Label(appLocalized("未连接"), systemImage: "circle").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .lineLimit(1)
                .frame(height: 18, alignment: .leading)
            }
        }
        .accessibilityIdentifier("device-connection")
    }

    @ViewBuilder
    private var connectionState: some View {
        if offline {
            connectionWelcome
        } else {
            switch device.state {
            case .discovering:
                ProgressView(appLocalized("正在查找 QK65V2"))
            case .disconnected:
                connectionWelcome
            case .reading:
                ProgressView(appLocalized("正在读取键盘配置"))
            case .error(let error):
                if device.connecting {
                    ProgressView(appLocalized("正在连接…"))
                } else {
                    connectionFailure(error)
                }
            case .ready:
                EmptyView()
            }
        }
    }

    private var connectionWelcome: some View {
        VStack(spacing: 18) {
            KeyboardIllustration().frame(width: 206).padding(.bottom, 10)
            VStack(spacing: 8) {
                Text(appLocalized(offline ? "离线编辑" : "连接 QK65 V2")).font(.largeTitle.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(appLocalized(offline ? "打开 QK 布局 XML 即可编辑键位。" : "通过 USB 读取键盘配置。离线时可以打开本地布局。"))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 10) {
                Button {
                    request(.openFile)
                } label: {
                    Label(appLocalized("打开布局文件"), systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("offline-open-layout")

                Button {
                    show(.test)
                } label: {
                    Label(appLocalized("按键测试"), systemImage: "waveform")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("offline-keyboard-test")
            }
            .controlSize(.large)
        }
        .padding(32)
    }

    private var pageContent: some View {
        ZStack {
            if let workspace {
                keyEditor(workspace)
                    .opacity(page == .keys ? 1 : 0)
                    .allowsHitTesting(activePage == .keys)
                    .accessibilityHidden(activePage != .keys)
                    .disabled(activePage != .keys)
            }
            if hasOpenedMacros {
                let snapshotID = device.state.snapshotID
                let generation = macroDepartures
                let active = { activePage == .macros && generation == macroDepartures }
                MacroWorkspaceHost(
                    workspace: MacroWorkspaceView(
                        isActive: active, visible: activePage == .macros, departures: generation,
                        configuration: device.state.configuration, draft: $macroDraft,
                        live: device.macroState, snapshotID: snapshotID, canWrite: activePage == .macros && device.canWriteMacro,
                        apply: { edit in
                            if active(), let snapshotID {
                                device.applyProfile(.macro(edit), snapshotID: snapshotID)
                            }
                        }, reread: {
                            if active() { device.refresh() }
                        }
                    )
                )
                .allowsHitTesting(activePage == .macros)
                .accessibilityHidden(activePage != .macros)
            }
            otherContent
                .allowsHitTesting(activePage != nil)
                .accessibilityHidden(activePage == nil)
                .disabled(activePage == nil)
        }
    }

    @ViewBuilder
    private var otherContent: some View {
        let configuration = device.state.configuration
        switch page {
        case .keys:
            if workspace == nil { connectionState }
        case .test:
            KeyboardTestView(isActive: { activePage == .test })
        case .macros:
            EmptyView()
        case .lighting:
            if device.state.isReading {
                ProgressView(appLocalized("正在读取键盘配置"))
            } else if case .error(let reason) = device.state {
                if device.connecting { ProgressView(appLocalized("正在连接…")) }
                else { connectionFailure(reason) }
            } else {
                let snapshotID = device.state.snapshotID
                LightingView(profile: configuration?.savedPages.storedLightingProfile,
                             live: device.lightingState, pending: device.displayedLighting,
                             deviceWritesBlocked: device.lightingBlockedByOtherWork,
                             apply: { change in
                                 if activePage == .lighting, let snapshotID { device.applyLighting(change, snapshotID: snapshotID) }
                             }, reread: { request(.readDevice) })
                    .id(snapshotID)
            }
        case .screen:
            TFTScreenView(device: device, tab: $screenTab, clockDraft: $clockDraft)
        case .settings:
            DeviceSettingsView(device: device, language: $language)
                .id(device.state.snapshotID)
        }
    }

    private func updateWorkspace(_ state: WiredDeviceModel.State) {
        if case .ready(let configuration, let id) = state {
            restoreUnsavedWorkspace(overlaying: configuration)
            switch workspace?.source {
            case .device(_, let workspaceID) where workspaceID == id:
                workspace?.source = .device(configuration, id)
                workspaceDidChange()
                return
            case .file(let profile, let name):
                do {
                    let xml = try profile.xml(layoutValue: profile.layoutValue, draft: .init())
                    workspace?.source = .file(try KeymapProfile(xml: xml, overlaying: configuration), name)
                } catch {
                    showFileError(error)
                }
                return
            default: break
            }
        }
        if let workspace, workspace.showsFile || workspace.hasEdits { return }
        workspace = Workspace(state)
        fileMessage = nil
    }

    private func request(_ action: WorkspaceAction) {
        if workspace?.hasUnsavedEdits == true {
            pendingAction = action
            confirmingDiscard = true
        } else {
            perform(action)
        }
    }

    private func perform(_ action: WorkspaceAction) {
        switch action {
        case .openFile:
            openLayout()
        case .readDevice:
            recoveryXML = nil
            workspace = nil
            if device.selected?.configurationCandidate != true { discoveryAttempt += 1 }
            else { device.refresh() }
        case .selectDevice(let target):
            recoveryXML = nil
            workspace = nil
            show(.keys)
            device.select(target)
        case .returnToDevice:
            recoveryXML = nil
            workspace = Workspace(device.state)
            fileMessage = nil
            show(.keys)
        }
    }

    private func openLayout() {
        guard let window = NSApp.keyWindow else { return }
        let target = device.canApplyLayout ? device.state.snapshotID : nil
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.xml]
        if target != nil {
            var prompt = appLocalized("载入并写入键盘")
            var message = appLocalized("只向键盘写入 XML 中列出的键位和宏槽。空宏槽会清除对应的宏。物理布局选项仅用于预览和导出。")
            prompt.locale = locale
            message.locale = locale
            panel.prompt = String(localized: prompt)
            panel.message = String(localized: message)
        }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            importLayout(url, target: target)
        }
    }

    private func importLayout(_ url: URL, target: UUID?) {
        do {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let profile = try KeymapProfile(xml: Data(contentsOf: url), overlaying: device.state.configuration)
            recoveryXML = nil
            let loaded = Workspace(source: .file(profile, url.lastPathComponent))
            workspace = loaded
            fileMessage = nil
            show(.keys)
            if let target, target == device.state.snapshotID, device.canApplyLayout {
                applyLayout(loaded)
            }
        } catch {
            showFileError(error)
        }
    }

    private func exportLayout(includingMacros: Bool = true) {
        guard activePage == .keys, let workspace else { return }
        do {
            exportDocument = LayoutDocument(data: try workspace.xml(includingMacros: includingMacros))
            exportedEdits = workspace.edits
            exporting = true
        } catch {
            if includingMacros,
               (try? workspace.xml(includingMacros: false)) != nil {
                offeringKeysOnly = true
            } else {
                showFileError(error)
            }
        }
    }

    private func finishExport(_ result: Result<URL, any Error>) {
        switch result {
        case .success(let url):
            if let exportedEdits, workspace?.edits == exportedEdits {
                workspace?.lastSaved = exportedEdits
                recoveryXML = nil
                fileMessage = appLocalized("已保存 \(url.lastPathComponent)")
            }
        case .failure(let error):
            showFileError(error)
        }
    }

    private func workspaceDidChange() {
        if workspace?.showsFile == true { appliedWorkspaceID = nil }
        fileMessage = nil
        guard let workspace, workspace.hasUnsavedEdits else {
            recoveryXML = nil
            return
        }
        recoveryXML = (try? workspace.xml()) ?? (try? workspace.xml(includingMacros: false))
    }

    private func restoreUnsavedWorkspace(overlaying configuration: WiredConfiguration?) {
        guard workspace == nil, let recoveryXML else { return }
        do {
            let profile = try KeymapProfile(xml: recoveryXML, overlaying: configuration)
            workspace = Workspace(source: .file(profile, "未保存的布局草稿"), recovered: true)
        } catch {
            if offline || configuration != nil { showFileError(error) }
        }
    }

    private func showFileError(_ error: any Error) {
        fileError = String(describing: error)
        showingFileError = true
    }

    private func connectionFailure(_ reason: String) -> some View {
        ContentUnavailableView {
            Label(appLocalized("配置读取失败"), systemImage: "exclamationmark.circle")
        } description: {
            Text(appLocalized(key: reason))
        } actions: {
            Button(appLocalized("重新读取键盘")) { request(.readDevice) }
                .buttonStyle(.borderedProminent)
                .disabled(device.writeInProgress)
        }
    }

    private func message(_ title: String.LocalizationValue, icon: String, description: String) -> some View {
        ContentUnavailableView {
            Label(appLocalized(title), systemImage: icon)
        } description: {
            Text(appLocalized(key: description))
        }
    }
}

func version(_ bcd: Int) -> String {
    "\((bcd >> 12) * 10 + (bcd >> 8 & 0xf)).\(String(format: "%02X", bcd & 0xff))"
}

private struct LayoutDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.xml]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
