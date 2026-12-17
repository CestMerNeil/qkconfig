import AppKit
import Carbon.HIToolbox
import QKCore
import SwiftUI

@available(macOS 26, *)
struct MacroWorkspaceHost: NSViewRepresentable {
    let workspace: MacroWorkspaceView

    struct Content: View {
        let workspace: MacroWorkspaceView
        let locale: Locale

        var body: some View {
            workspace.environment(\.locale, locale)
        }
    }

    func makeNSView(context: Context) -> NSHostingView<Content> {
        let host = NSHostingView(rootView: Content(workspace: workspace, locale: context.environment.locale))
        host.sizingOptions = []
        host.isHidden = !workspace.visible
        return host
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSHostingView<Content>, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateNSView(_ host: NSHostingView<Content>, context: Context) {
        let previous = host.rootView.workspace
        guard workspace.visible || previous.visible || previous.snapshotID != workspace.snapshotID else { return }
        if !workspace.visible, let window = host.window,
           let responder = window.firstResponder as? NSView, responder.isDescendant(of: host) {
            window.makeFirstResponder(nil)
        }
        host.rootView = Content(workspace: workspace, locale: context.environment.locale)
        host.isHidden = !workspace.visible
    }
}

@available(macOS 26, *)
struct MacroWorkspaceView: View {
    @Environment(\.locale) private var locale

    private struct Presentation: Equatable {
        let visible: Bool
        let departures: Int
    }

    private struct RecordingOptions {
        let slot: UInt8
        let timing: MacroRecordingMode
        let milliseconds: UInt16?
    }

    private struct DelayEdit: Identifiable {
        let slot: UInt8
        let row: Int
        var id: Int { row }
    }

    private struct InsertEdit: Identifiable {
        let slot: UInt8
        let snapshotID: UUID?
        let records: [MacroRecord]
        var id: UInt8 { slot }
    }

    struct Draft {
        let snapshotID: UUID
        let slot: UInt8
        let editor: MacroEditDraft.Editor?
        let timing: MacroRecordingMode
        let interval: UInt16
    }

    let isActive: () -> Bool
    let visible: Bool
    let departures: Int
    let configuration: WiredConfiguration?
    @Binding var draft: Draft?
    let live: WiredDeviceModel.KeymapState
    let snapshotID: UUID?
    let canWrite: Bool
    let apply: (MacroSlotEdit) -> Void
    let reread: () -> Void

    @State private var editor: MacroEditDraft.Editor?
    @State private var profiles: [MacroProfileLibrary.Slot] = []
    @State private var selected: UInt8 = 1
    @State private var name = ""
    @State private var timing = MacroRecordingMode.recorded
    @State private var interval: UInt16 = 10
    @State private var recording = MacroRecordingSession()
    @State private var recordingOptions: RecordingOptions?
    @State private var errorMessage: String?
    @State private var showingError = false
    @State private var status: String?
    @State private var confirmingClear = false
    @State private var pendingSlotSwitch: UInt8?
    @State private var delayEdit: DelayEdit?
    @State private var delayValue = ""
    @State private var insertEdit: InsertEdit?
    @FocusState private var editingProfileName: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            slotList
                .frame(minWidth: 152, idealWidth: 178, maxWidth: 204)
            VStack(alignment: .leading, spacing: 14) {
                editorHeader
                profileEditor
                deviceRecords
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .workspacePage()
        .onAppear { if visible { restoreEdits() } }
        .onChange(of: Presentation(visible: visible, departures: departures)) { previous, current in
            if previous.visible { leaveWorkspace() }
            if current.visible { restoreEdits() }
        }
        .onChange(of: live.isWriting) { previous, writing in
            if previous && !writing, case .verified = live { discardEdits() }
        }
        .onChange(of: snapshotID) {
            discardEdits()
            confirmingClear = false
            pendingSlotSwitch = nil
            delayEdit = nil
            insertEdit = nil
        }
        .onChange(of: editingProfileName) { old, new in
            if old && !new { saveProfileNameIfNeeded() }
        }
        .onDisappear { if visible { leaveWorkspace() } }
        .alert(appLocalized("宏操作失败"), isPresented: $showingError) {
            Button(appLocalized("好"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .confirmationDialog(appLocalized("切换宏槽将放弃未保存的修改？"), isPresented: Binding(
            get: { pendingSlotSwitch != nil },
            set: { if !$0 { pendingSlotSwitch = nil } }
        ), titleVisibility: .visible) {
            Button(appLocalized("放弃并切换"), role: .destructive) {
                if let target = pendingSlotSwitch {
                    pendingSlotSwitch = nil
                    selected = target
                    discardEdits()
                }
            }
            Button(appLocalized("取消"), role: .cancel) { pendingSlotSwitch = nil }
        } message: {
            Text(appLocalized("当前宏槽的未保存改动不会被保留。"))
        }
        .confirmationDialog(appLocalized("清空宏槽 \(Int(selected))？"), isPresented: $confirmingClear, titleVisibility: .visible) {
            Button(appLocalized("清空"), role: .destructive) {
                if canWrite { stage(.clear(slot: selected)) }
            }
            .accessibilityIdentifier("macro-clear-confirm")
            Button(appLocalized("取消"), role: .cancel) {}
        } message: {
            Text(appLocalized("绑定到这个宏槽的键位将保留，宏动作会被清空。"))
        }
        .sheet(item: $insertEdit) { edit in
            MacroInsertForm(
                rowLabels: edit.records.map(label(for:)),
                canWrite: canInsert(edit),
                cancel: { insertEdit = nil },
                insert: { before, event in
                    guard canInsert(edit) else { return }
                    stage(.insert(slot: edit.slot, before: before, event: event))
                    insertEdit = nil
                }
            )
            .environment(\.locale, locale)
        }
    }

    private var slotList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(appLocalized("宏槽")).font(.headline)
                Spacer()
                Text("16").monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 42)
            Divider()
            ScrollViewReader { proxy in
                List {
                    ForEach(UInt8(1)...16, id: \.self) { slot in
                        slotButton(slot)
                            .id(slot)
                            .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                            .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .disabled(recording.state == .recording || live.isWriting)
                .accessibilityLabel(appLocalized("宏槽列表"))
                .onChange(of: selected, initial: true) { _, slot in
                    if visible { proxy.scrollTo(slot) }
                }
                .onChange(of: visible) {
                    if visible { proxy.scrollTo(selected) }
                }
            }
            .padding(.vertical, 5)
        }
        .workspacePanel()
    }

    private func slotButton(_ slot: UInt8) -> some View {
        let active = selected == slot
        let count = deviceSlot(slot)?.recordCount ?? 0
        return Button {
            guard isActive(), slot != selected else { return }
            if hasChanges {
                pendingSlotSwitch = slot
            } else {
                selected = slot
                discardEdits()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: count > 0 ? "rectangle.stack.fill" : "rectangle.stack")
                    .frame(width: 18)
                    .foregroundStyle(active ? Color.white : count > 0 ? Color.accentColor : Color.secondary)
                Text(slotTitle(slot))
                    .lineLimit(1)
                    .fontWeight(active ? .semibold : .regular)
                Spacer(minLength: 2)
                if count > 0 {
                    Text(String(count))
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.primary.opacity(0.09), in: Capsule())
                }
            }
            .foregroundStyle(active ? Color.white : Color.primary)
            .padding(.horizontal, 9)
            .frame(height: 32)
            .contentShape(Rectangle())
            .background(active ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help(Text(slotTitle(slot)))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityValue(active ? Text(appLocalized("已选中")) : Text(""))
        .accessibilityIdentifier("macro-slot-\(slot)")
    }

    private var editorHeader: some View {
        HStack(spacing: 10) {
            Text(slotTitle(selected))
                .font(.title2.weight(.semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            if hasChanges && live.canEdit {
                Label(appLocalized("有未保存的宏修改"), systemImage: "circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.orange)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.12), in: Capsule())
                    .accessibilityIdentifier("macro-unsaved")
            }
            Spacer(minLength: 0)
            if hasChanges {
                Button(appLocalized("放弃修改"), action: discardEdits)
                    .buttonStyle(.bordered)
                    .disabled(recording.state == .recording || live.isWriting)
                    .accessibilityIdentifier("macro-discard")
            }
            Button(action: saveMacro) {
                Label(appLocalized("保存宏"), systemImage: "checkmark")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canEditRecords || !hasChanges)
            .accessibilityIdentifier("macro-write")
        }
        .frame(minHeight: 34)
    }

    private var profileEditor: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Text(appLocalized("本机名称"))
                    .foregroundStyle(.secondary)
                TextField(appLocalized("宏名称"), text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($editingProfileName)
                    .onSubmit { saveProfileNameIfNeeded() }
                    .accessibilityIdentifier("macro-profile-name")
                if let status {
                    Label(appLocalized(key: status), systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("macro-workspace-status")
                }
                Button(appLocalized("保存名称")) {
                    saveProfileNameIfNeeded(force: true)
                }
                .buttonStyle(.bordered)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("macro-save-name")
            }
            Divider()
            HStack(spacing: 10) {
                Text(appLocalized("录制间隔")).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Picker(appLocalized("录制间隔"), selection: $timing) {
                    Text(appLocalized("原始间隔")).tag(MacroRecordingMode.recorded)
                    Text(appLocalized("固定间隔")).tag(MacroRecordingMode.fixed)
                    Text(appLocalized("无额外间隔")).tag(MacroRecordingMode.noDelay)
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("macro-timing")
                if timing == .fixed {
                    TextField(appLocalized("固定间隔（毫秒）"), value: $interval, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 66)
                        .accessibilityIdentifier("macro-interval-ms")
                    Text(verbatim: "ms").foregroundStyle(.secondary)
                }
            }
            .disabled(!canWrite)
        }
        .padding(14)
        .workspacePanel()
        .disabled(recording.state == .recording || live.isWriting)
    }

    private func saveProfileNameIfNeeded(force: Bool = false) {
        guard isActive() else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let current = profiles.first { $0.slot == selected }?.displayName ?? ""
        guard force || trimmed != current else { return }
        perform {
            let saved = try library(writing: true).rename(slot: selected, to: trimmed)
            updateProfile(saved)
            name = saved.displayName ?? ""
            status = "已保存宏名称"
        }
    }

    @ViewBuilder
    private var recorder: some View {
        if recording.state == .recording {
            MacroKeyCapture(isActive: isActive, onEvent: capture, onStop: stopRecording)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            Button(action: stopRecording) {
                Label(appLocalized("停止录制"), systemImage: "stop.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .accessibilityIdentifier("macro-record-stop")
        } else {
            Button(action: startRecording) {
                HStack(spacing: 6) {
                    Image(systemName: "record.circle")
                        .foregroundStyle(canWrite ? Color.red : Color.secondary)
                    Text(appLocalized(recording.state == .ready ? "重新录制" : "开始录制"))
                }
            }
            .buttonStyle(.bordered)
            .disabled(!canWrite)
            .accessibilityIdentifier("macro-record-start")
        }
    }

    private var deviceRecords: some View {
        let slot = deviceSlot(selected)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(appLocalized("宏动作")).font(.headline)
                if recording.state != .idle {
                    Text(appLocalized("宏槽 \(recordingOptions?.slot ?? selected) · \(recording.eventCount) 个键事件"))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                        .accessibilityIdentifier("macro-record-count")
                }
                Spacer(minLength: 0)
                recorder
                    .disabled(live.isWriting)
                Button {
                    insertEdit = InsertEdit(slot: selected, snapshotID: snapshotID, records: slot?.records ?? [])
                } label: {
                    Label(appLocalized("插入动作"), systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .disabled(recording.state == .recording || live.isWriting)
                .accessibilityIdentifier("macro-insert")
                if slot?.state == .hasRecords {
                    Button { confirmingClear = true } label: {
                        Label(appLocalized("清空宏槽"), systemImage: "trash")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .help(Text(appLocalized("清空宏槽")))
                    .disabled(!canEditRecords)
                    .accessibilityIdentifier("macro-clear")
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 50)
            Divider()
            if recording.state == .recording {
                recordPlaceholder(icon: "record.circle", title: appLocalized("录制中"),
                                  detail: appLocalized("在本窗口按键录制。松开所有键后按 Esc 或点「停止录制」。"))
            } else if let records = slot?.records, !records.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(records.enumerated()), id: \.offset) { index, record in
                            if index > 0 { Divider().padding(.leading, 40) }
                            recordRow(record, row: index + 1, count: records.count)
                                .frame(minHeight: 38)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .id(selected)
                Divider()
                Text(appLocalized("绑定到键位时，在「键位」选择一个键，再选「宏 \(selected)」。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .accessibilityIdentifier("macro-bind-help")
            } else {
                recordPlaceholder(icon: slot == nil ? "keyboard" : "rectangle.stack",
                                  title: deviceRecordStatus(slot),
                                  detail: appLocalized(slot == nil ? "连接键盘后即可录制和编辑宏。" : "在这里录制按键，或逐个插入动作。"))
            }
        }
        .workspacePanel()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("macro-device-records")
    }

    private func recordPlaceholder(icon: String, title: LocalizedStringResource, detail: LocalizedStringResource) -> some View {
        VStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(recording.state == .recording ? Color.red : Color.secondary)
                .padding(.bottom, 4)
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var canEditRecords: Bool { canWrite && recording.state != .recording }

    private func canInsert(_ edit: InsertEdit) -> Bool {
        guard canEditRecords, edit.slot == selected,
              let snapshotID, edit.snapshotID == snapshotID,
              let slot = deviceSlot(edit.slot) else { return false }
        switch slot.state {
        case .empty: return edit.records.isEmpty
        case .hasRecords: return slot.records == edit.records
        case .unrecognized: return false
        }
    }

    private func symbol(for record: MacroRecord) -> String {
        switch record.action {
        case .key(_, let pressed): pressed ? "arrow.down.to.line" : "arrow.up.to.line"
        case .mouseButton, .mouseWheel: "computermouse"
        case .delay: "clock"
        case .unknown: "questionmark.circle"
        }
    }

    private func symbolColor(for record: MacroRecord) -> Color {
        switch record.action {
        case .key(_, let pressed), .mouseButton(_, let pressed):
            pressed ? .blue : .teal
        case .mouseWheel:
            .indigo
        case .delay:
            .orange
        case .unknown:
            .secondary
        }
    }

    private func recordRow(_ record: MacroRecord, row: Int, count: Int) -> some View {
        let editingThisDelay = delayEdit?.slot == selected && delayEdit?.row == row
        return HStack(spacing: 8) {
            Text(String(row))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 26, alignment: .trailing)
            Image(systemName: symbol(for: record))
                .foregroundStyle(symbolColor(for: record))
                .frame(width: 20)
            Text(label(for: record))
                .font(.body)
            Spacer()
            if case .delay(let ticks) = record.action {
                Button {
                    delayValue = String(ticks)
                    delayEdit = DelayEdit(slot: selected, row: row)
                } label: {
                    Label(appLocalized("修改第 \(row) 行间隔"), systemImage: "clock")
                }
                .accessibilityIdentifier("macro-row-delay-\(row)")
                .popover(isPresented: Binding(
                    get: { editingThisDelay },
                    set: { if !$0 { delayEdit = nil } }
                ), arrowEdge: .leading) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(appLocalized("修改间隔")).font(.headline)
                        TextField(appLocalized("毫秒"), text: $delayValue)
                            .textFieldStyle(.roundedBorder)
                            .monospacedDigit()
                            .accessibilityIdentifier("macro-delay-input")
                        HStack {
                            Spacer()
                            Button(appLocalized("取消")) { delayEdit = nil }
                                .keyboardShortcut(.cancelAction)
                            Button(appLocalized("确定")) {
                                guard canWrite, let value = UInt16(delayValue) else { return }
                                stage(.changeDelay(slot: selected, row: row, milliseconds: value))
                                delayEdit = nil
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canWrite || UInt16(delayValue) == nil)
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("macro-delay-apply")
                        }
                    }
                    .padding(16)
                    .frame(width: 240)
                    .environment(\.locale, locale)
                }
            }
            Button { stage(.moveUp(slot: selected, row: row)) } label: {
                Label(appLocalized("上移第 \(row) 行"), systemImage: "chevron.up")
            }
            .disabled(row == 1)
            .accessibilityIdentifier("macro-row-up-\(row)")
            Button { stage(.moveDown(slot: selected, row: row)) } label: {
                Label(appLocalized("下移第 \(row) 行"), systemImage: "chevron.down")
            }
            .disabled(row == count)
            .accessibilityIdentifier("macro-row-down-\(row)")
            Button { stage(.remove(slot: selected, row: row)) } label: {
                Label(appLocalized("移除第 \(row) 行"), systemImage: "minus.circle")
            }
            .accessibilityIdentifier("macro-row-remove-\(row)")
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .disabled(!canEditRecords)
    }

    private func deviceSlot(_ slot: UInt8) -> MacroSlot? {
        if slot == selected, let editor { return editor.preview }
        return configuration?.macros.slots.first { $0.slot == Int(slot) }
    }

    private func deviceRecordStatus(_ slot: MacroSlot?) -> LocalizedStringResource {
        guard let slot else { return appLocalized("尚未读取键盘。") }
        return appLocalized(slot.state == .unrecognized ? "这个宏槽的记录格式未知。" : "这个宏槽为空。")
    }

    private func slotTitle(_ slot: UInt8) -> LocalizedStringResource {
        let title = profiles.first { $0.slot == slot }?.displayName
        guard let title, !title.isEmpty else { return appLocalized("宏 \(slot)") }
        return appLocalized("\(slot) · \(title)")
    }

    private func loadProfile() {
        let profile = profiles.first { $0.slot == selected }
        name = profile?.displayName ?? ""
        timing = profile?.timingMode ?? .recorded
        interval = profile?.intervalMilliseconds ?? 10
    }

    private func updateProfile(_ profile: MacroProfileLibrary.Slot) {
        if let index = profiles.firstIndex(where: { $0.slot == profile.slot }) {
            profiles[index] = profile
        }
    }

    private func startRecording() {
        guard isActive() else { return }
        status = nil
        recordingOptions = RecordingOptions(slot: selected, timing: timing, milliseconds: timing == .fixed ? interval : nil)
        recording.start()
    }

    private func stopRecording() {
        guard recording.state == .recording, let options = recordingOptions else { return }
        recording.stop()
        guard recording.eventCount > 0 else { return }
        perform {
            let recipe = try recording.localRecipe(slot: options.slot, timing: options.timing, milliseconds: options.milliseconds)
            stage(.recording(recipe))
        }
    }

    private func capture(_ event: NSEvent) -> Bool {
        recording.handle(event)
    }

    private var hasChanges: Bool { editor != nil || timingChanged }

    private var timingChanged: Bool {
        let profile = profiles.first { $0.slot == selected }
        return timing != (profile?.timingMode ?? .recorded) ||
            (timing == .fixed && interval != (profile?.intervalMilliseconds ?? 10))
    }

    private func leaveWorkspace() {
        stopRecording()
        if let snapshotID, hasChanges, !live.isWriting {
            draft = Draft(snapshotID: snapshotID, slot: selected, editor: editor, timing: timing, interval: interval)
        }
        editor = nil
        if recording.state != .idle { recording.discard() }
        recordingOptions = nil
        selected = 1
        loadProfile()
        status = nil
        confirmingClear = false
        delayEdit = nil
        insertEdit = nil
        showingError = false
        errorMessage = nil
    }

    private func restoreEdits() {
        perform {
            let loaded = try library().list()
            if profiles != loaded { profiles = loaded }
            guard let draft, draft.snapshotID == snapshotID, let configuration,
                  draft.editor?.matches(configuration) != false else {
                discardEdits()
                return
            }
            selected = draft.slot
            loadProfile()
            editor = draft.editor
            timing = draft.timing
            interval = draft.interval
            self.draft = nil
        }
    }

    private func discardEdits() {
        draft = nil
        editor = nil
        if recording.state != .idle { recording.discard() }
        recordingOptions = nil
        loadProfile()
        status = nil
    }

    private func stage(_ edit: MacroSlotEdit) {
        guard canEditRecords, let configuration else { return }
        perform {
            var next = try editor ?? MacroEditDraft.Editor(configuration: configuration, slot: selected)
            try next.append(edit)
            editor = next.changed ? next : nil
            status = nil
        }
    }

    private func saveMacro() {
        guard isActive(), canEditRecords, hasChanges else { return }
        perform {
            if timingChanged {
                let saved = try library(writing: true).setTiming(slot: selected, mode: timing,
                                                                 milliseconds: timing == .fixed ? interval : nil)
                updateProfile(saved)
            }
            status = nil
            if let editor { apply(.saved(editor)) }
            else { discardEdits() }
        }
    }

    private func library(writing: Bool = false) throws -> MacroProfileLibrary {
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: writing)
        let directory = support.appendingPathComponent("QK65 Config", isDirectory: true)
        if writing { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        return MacroProfileLibrary(at: directory.appendingPathComponent("macro-profiles.sqlite3"))
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation() }
        catch {
            errorMessage = String(describing: error)
            showingError = true
        }
    }

    private func label(for record: MacroRecord) -> LocalizedStringResource {
        switch record.action {
        case .key(let code, let pressed):
            let key = record.keyName ?? String(format: "0x%02X", code)
            return appLocalized(pressed ? "按下 \(key)" : "松开 \(key)")
        case .mouseButton(let mask, let pressed):
            let button = [UInt8(1): "左键", 2: "右键", 4: "中键"][mask] ?? "鼠标键"
            return appLocalized(pressed ? "按下\(button)" : "松开\(button)")
        case .mouseWheel(let delta): return appLocalized("滚轮 \(Int(delta))")
        case .delay(let ticks): return appLocalized("间隔 \(Int(ticks)) ms")
        case .unknown: return appLocalized("未知动作")
        }
    }
}

@available(macOS 26, *)
private struct MacroInsertForm: View {
    private enum ActionType {
        case key, mouseButton, delay
    }

    private static let keys = KeyActionCatalog().groups.flatMap(\.entries).filter {
        let code = $0.code
        return (0x04...0x73).contains(code) || (0x87...0x8b).contains(code)
            || (0x90...0x91).contains(code) || (0xa0...0xa7).contains(code)
    }.sorted { $0.code < $1.code }

    let rowLabels: [LocalizedStringResource]
    let canWrite: Bool
    let cancel: () -> Void
    let insert: (Int?, MacroSlotEdit.Event) -> Void

    @Environment(\.locale) private var locale
    @State private var before: Int?
    @State private var actionType = ActionType.key
    @State private var keyCode: UInt8 = 0x04
    @State private var mouseButton = MacroSlotEdit.MouseButton.left
    @State private var pressed = true
    @State private var delay = "10"
    @State private var keyFilter = ""

    private var filteredKeys: [KeyActionCatalog.Entry] {
        let query = keyFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return Self.keys }
        return Self.keys.filter {
            $0.name.lowercased().contains(query) ||
            ActionName.label($0.name, locale: locale).lowercased().contains(query)
        }
    }

    private var event: MacroSlotEdit.Event? {
        switch actionType {
        case .key: return .key(code: keyCode, pressed: pressed)
        case .mouseButton: return .mouseButton(button: mouseButton, pressed: pressed)
        case .delay: return UInt16(delay).map { .delay(milliseconds: $0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(appLocalized("插入动作")).font(.headline)
            Form {
                Picker(selection: $before) {
                    Text(appLocalized("追加到末尾")).tag(Optional<Int>.none)
                    ForEach(rowLabels.indices, id: \.self) { index in
                        Text(appLocalized("第 \(index + 1) 行前 · \(rowLabel(at: index))")).tag(Optional(index + 1))
                    }
                } label: {
                    Text(appLocalized("插入位置"))
                }
                .accessibilityIdentifier("macro-insert-position")
                Picker(selection: $actionType) {
                    Text(appLocalized("键盘按键")).tag(ActionType.key)
                    Text(appLocalized("鼠标按钮")).tag(ActionType.mouseButton)
                    Text(appLocalized("延时")).tag(ActionType.delay)
                } label: {
                    Text(appLocalized("动作类型"))
                }
                .accessibilityIdentifier("macro-insert-type")
                switch actionType {
                case .key:
                    TextField(appLocalized("筛选按键"), text: $keyFilter)
                        .accessibilityIdentifier("macro-insert-key-filter")
                    Picker(selection: $keyCode) {
                        let choices = filteredKeys.contains(where: { $0.code == keyCode })
                            ? filteredKeys
                            : (Self.keys.first(where: { $0.code == keyCode }).map { [$0] } ?? []) + filteredKeys
                        ForEach(choices, id: \.code) { key in
                            Text(key.name).tag(key.code)
                        }
                    } label: {
                        Text(appLocalized("键盘按键"))
                    }
                    .accessibilityIdentifier("macro-insert-key")
                case .mouseButton:
                    Picker(selection: $mouseButton) {
                        Text(appLocalized("左键")).tag(MacroSlotEdit.MouseButton.left)
                        Text(appLocalized("中键")).tag(MacroSlotEdit.MouseButton.middle)
                        Text(appLocalized("右键")).tag(MacroSlotEdit.MouseButton.right)
                    } label: {
                        Text(appLocalized("鼠标按钮"))
                    }
                    .accessibilityIdentifier("macro-insert-mouse-button")
                case .delay:
                    TextField(appLocalized("毫秒"), text: $delay)
                        .accessibilityIdentifier("macro-insert-delay")
                }
                if actionType != .delay {
                    Picker(selection: $pressed) {
                        Text(appLocalized("按下")).tag(true)
                        Text(appLocalized("松开")).tag(false)
                    } label: {
                        Text(appLocalized("按键状态"))
                    }
                    .accessibilityIdentifier("macro-insert-edge")
                }
            }
            if !canWrite {
                Text(appLocalized("当前无法写入宏槽。")).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(appLocalized("取消"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(appLocalized("插入")) {
                    guard canWrite, let event else { return }
                    insert(before, event)
                }
                .disabled(!canWrite || event == nil)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("macro-insert-write")
            }
        }
        .padding(22)
        .frame(width: 390)
    }

    private func rowLabel(at index: Int) -> String {
        var label = rowLabels[index]
        label.locale = locale
        return String(localized: label)
    }
}

private struct MacroKeyCapture: NSViewRepresentable {
    let isActive: () -> Bool
    let onEvent: (NSEvent) -> Bool
    let onStop: () -> Void

    func makeNSView(context: Context) -> RecorderView {
        let view = RecorderView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: RecorderView, context: Context) {
        view.isActive = isActive
        view.onEvent = onEvent
        view.onStop = onStop
    }

    final class RecorderView: NSView {
        var isActive: () -> Bool = { false }
        var onEvent: (NSEvent) -> Bool = { _ in false }
        var onStop: () -> Void = {}

        override var acceptsFirstResponder: Bool { true }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.window === window, self.isActive() else { return }
                if !window.makeFirstResponder(self) { onStop() }
            }
        }

        @objc private func windowResignedKey() { onStop() }

        override func resignFirstResponder() -> Bool {
            Task { @MainActor [weak self] in self?.onStop() }
            return super.resignFirstResponder()
        }

        override func keyDown(with event: NSEvent) {
            guard isActive() else { return super.keyDown(with: event) }
            if event.keyCode == UInt16(kVK_Escape) { onStop() }
            else if !forward(event) { super.keyDown(with: event) }
        }

        override func keyUp(with event: NSEvent) {
            if event.keyCode != UInt16(kVK_Escape), !forward(event) { super.keyUp(with: event) }
        }

        override func flagsChanged(with event: NSEvent) {
            if !forward(event) { super.flagsChanged(with: event) }
        }

        private func forward(_ event: NSEvent) -> Bool {
            isActive() && window?.isKeyWindow == true && onEvent(event)
        }
    }
}
