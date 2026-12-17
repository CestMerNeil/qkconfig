import QKCore
import SwiftUI

enum KeymapSelection {
    case unchanged, write, confirm

    init(current: UInt8, selected: UInt8) {
        if current == selected {
            self = .unchanged
        } else if selected == 0 || selected == 0xf8 || current == 0xe6 || current == 0xf0 {
            self = .confirm
        } else {
            self = .write
        }
    }
}

@available(macOS 26, *)
struct KeymapView<Header: View>: View {
    private struct WriteTarget: Equatable {
        let snapshotID: UUID
        let layout: Int32
        let key: Int
        let layer: UInt8
        let originalCode: UInt8
    }

    private struct PendingAction: Equatable {
        let target: WriteTarget
        let code: UInt8
        let name: String
    }

    let departures: Int
    let layout: PhysicalKeyLayout
    let snapshotID: UUID?
    let liveLayers: Set<UInt8>
    let live: WiredDeviceModel.KeymapState
    let deviceWritesBlocked: Bool
    let apply: (PhysicalKeyLayout.Key, UInt8, UInt8) -> Void
    @Binding var layoutValue: Int32?
    @Binding var draft: KeymapDraft
    @ViewBuilder let header: () -> Header

    @State private var layer: UInt8 = 0
    @State private var selectedIndex: Int?
    @State private var pendingAction: PendingAction?
    @State private var category = KeyActionCatalog.Group.Category.keyboard
    @State private var searchQuery = ""
    @Environment(\.locale) private var locale
    @State private var showingLayout = false

    private var selectedKey: PhysicalKeyLayout.Key? {
        layout.keys.first { $0.index == selectedIndex }
    }

    private var selectedAssignment: PhysicalKeyLayout.Assignment? {
        selectedKey?.assignments.first { $0.layer == layer }
    }

    private var writesToDevice: Bool { draft.count == 0 && liveLayers.contains(layer) }

    private var writeTarget: WriteTarget? {
        guard writesToDevice, let snapshotID, let selectedKey, let selectedAssignment else { return nil }
        return WriteTarget(snapshotID: snapshotID, layout: layout.layoutValue, key: selectedKey.index,
                           layer: selectedAssignment.layer, originalCode: selectedAssignment.code)
    }

    private var activeAction: PendingAction? {
        guard let pendingAction, pendingAction.target == writeTarget else { return nil }
        return pendingAction
    }

    private var canEdit: Bool { !deviceWritesBlocked && (!writesToDevice || live.canEdit) }

    var body: some View {
        GeometryReader { viewport in
            let compact = viewport.size.height < 640
            let availableWidth = max(320, min(viewport.size.width - 72, 1076))
            let deckHeight = max(190, min(availableWidth * 5 / 16, viewport.size.height * 0.42))
            let deckWidth = min(availableWidth, deckHeight * 16 / 5)
            VStack(alignment: .leading, spacing: compact ? 10 : 12) {
                header()
                boardControls
                KeyboardLayoutView(layout: layout, layer: layer, draft: draft, selectedIndex: $selectedIndex)
                    .frame(width: deckWidth, height: deckHeight)
                    .keyboardDeck()
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(appLocalized("QK65 V2 键盘布局"))
                inspector
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: 1100, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 24)
            .padding(.vertical, compact ? 12 : 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onChange(of: departures) {
            showingLayout = false
            pendingAction = nil
            selectedIndex = nil
            layer = 0
            category = .keyboard
            searchQuery = ""
        }
        .onChange(of: selectedIndex) { locateAssignment() }
        .onChange(of: layer) { locateAssignment() }
        .onChange(of: layout.layoutValue) {
            if selectedKey == nil { selectedIndex = nil }
        }
        .onChange(of: writeTarget) { pendingAction = nil }
        .onChange(of: category) { pendingAction = nil }
    }

    private var boardControls: some View {
        HStack(spacing: 12) {
            NativeSegmentedControl(selection: $layer, options: Self.layerNames.enumerated().map {
                (UInt8($0.offset), localized($0.element))
            }, compact: true)
            .frame(maxWidth: 340, alignment: .leading)
            .accessibilityLabel(appLocalized("键位层"))
            .accessibilityIdentifier("keymap-layers")

            if !writesToDevice && snapshotID != nil {
                Label(appLocalized("编辑本地草稿"), systemImage: "doc.text")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.quaternary.opacity(0.6), in: Capsule())
                    .accessibilityIdentifier("keymap-local-only")
            } else if deviceWritesBlocked && writesToDevice && live.canEdit {
                Label(appLocalized("键盘正在执行其他操作"), systemImage: "hourglass")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("keymap-busy")
            }

            Spacer(minLength: 4)
            if draft.count > 0 {
                Text(appLocalized("\(draft.count) 处改动"))
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                    .accessibilityIdentifier("keymap-draft-count")
            }

            Button {
                showingLayout.toggle()
            } label: {
                Label(appLocalized("物理布局"), systemImage: "slider.horizontal.3")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .accessibilityIdentifier("keymap-layout-options")
            .disabled(deviceWritesBlocked)
            .popover(isPresented: $showingLayout, arrowEdge: .bottom) { [locale] in
                layoutControls.environment(\.locale, locale)
            }
        }
    }

    private static var layerNames: [String] { ["主层", "Fn 1", "Fn 2", "Fn 3"] }

    private func localized(_ key: String) -> String {
        var resource = appLocalized(key: key)
        resource.locale = locale
        return String(localized: resource)
    }

    private var layoutControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: localized("物理布局"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Picker(localized("回车布局"), selection: layoutBit(0x02)) {
                Text(verbatim: localized("横向回车（ANSI）")).tag(false)
                Text(verbatim: localized("倒 L 形回车（ISO）")).tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .accessibilityIdentifier("keymap-physical-layout")

            Toggle(localized("拆分退格键"), isOn: layoutBit(0x04))
                .accessibilityIdentifier("keymap-split-backspace")
            Toggle(localized("拆分左上档键"), isOn: layoutBit(0x08))
                .accessibilityIdentifier("keymap-split-left-shift")
        }
        .toggleStyle(.checkbox)
        .frame(width: 296, alignment: .leading)
        .padding(16)
    }

    private func locateAssignment() {
        guard let key = selectedKey, let assignment = selectedAssignment else { return }
        let code = draft.code(for: key, assignment: assignment)
        if let group = actionCatalog.groups.first(where: { $0.entries.contains { $0.code == code } }) {
            category = group.category
        }
    }

    @ViewBuilder
    private var inspector: some View {
        if let key = selectedKey, let assignment = selectedAssignment {
            let code = draft.code(for: key, assignment: assignment)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text(verbatim: ActionName.label(key.position, locale: locale))
                        .font(.headline)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 38, minHeight: 28)
                        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .accessibilityIdentifier("keymap-compact-selection")
                    Image(systemName: "arrow.right")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    HStack(spacing: 8) {
                        Text(appLocalized("当前动作"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(verbatim: ActionName.label(assignment.actionName, locale: locale))
                            .font(.headline)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("keymap-device-assignment")

                    if code != assignment.code {
                        HStack(spacing: 6) {
                            Text(appLocalized("草稿"))
                                .font(.caption.weight(.medium))
                            Text(verbatim: ActionName.label(KeyActionCatalog.name(for: code), locale: locale))
                                .font(.callout.weight(.semibold))
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("keymap-draft-assignment")
                    }

                    Spacer()

                    if code != assignment.code {
                        Button(appLocalized("恢复此键")) { draft.assign(assignment.code, to: key, assignment: assignment) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(deviceWritesBlocked)
                            .accessibilityIdentifier("keymap-restore-key")
                    }
                }
                if let action = activeAction {
                    HStack(spacing: 10) {
                        Label(ActionName.label(action.name, locale: locale), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("keymap-pending-action")
                        Spacer()
                        Button(appLocalized("取消")) { pendingAction = nil }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .keyboardShortcut(.cancelAction)
                        Button(appLocalized("写入键盘")) {
                            guard canEdit, activeAction == action else { return }
                            pendingAction = nil
                            apply(key, assignment.layer, action.code)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!canEdit)
                        .accessibilityIdentifier("keymap-commit-action")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                actionList(for: key, assignment: assignment, code: code)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .workspacePanel()
        } else {
            ContentUnavailableView {
                Label(appLocalized("选择一个键位"), systemImage: "keyboard")
            } description: {
                Text(appLocalized("点击上方键盘上的任意按键以查看或更改动作。"))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .workspacePanel()
        }
    }

    private func actionList(for key: PhysicalKeyLayout.Key, assignment: PhysicalKeyLayout.Assignment, code: UInt8) -> some View {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !trimmed.isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                NativeSegmentedControl(selection: $category, options: actionCatalog.groups.map {
                    ($0.category, localized(categoryName($0.category)))
                }, compact: true)
                .accessibilityLabel(appLocalized("动作类别"))
                .accessibilityIdentifier("keymap-action-category")
                .disabled(searching)
                .opacity(searching ? 0.55 : 1)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                    TextField(appLocalized("搜索动作"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("keymap-action-search")
                    if searching {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(appLocalized("清除搜索"))
                    }
                }
                .padding(.horizontal, 9)
                .frame(width: 190, height: 30)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }

            if searching {
                let matches = filteredActions(query: trimmed)
                if matches.isEmpty {
                    ContentUnavailableView.search(text: trimmed)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)], spacing: 6) {
                            ForEach(matches, id: \.entry.selectionID) { item in
                                actionButton(item.entry, key: key, assignment: assignment, code: code, group: item.category)
                            }
                        }
                        .padding(3)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let group = actionCatalog.groups.first(where: { $0.category == category }) {
                let width: CGFloat = category == .keyboard ? 72 : category == .macros ? 88 : 156
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: 6)], spacing: 6) {
                            ForEach(group.entries, id: \.selectionID) { entry in
                                actionButton(entry, key: key, assignment: assignment, code: code, group: group.category)
                                    .id(entry.code)
                            }
                        }
                        .padding(3)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear {
                        if group.entries.contains(where: { $0.code == code }) {
                            reader.scrollTo(code, anchor: .center)
                        }
                    }
                }
                .id(group.category)
                .id(key.index)
                .id(assignment.layer)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func filteredActions(query: String) -> [(category: KeyActionCatalog.Group.Category, entry: KeyActionCatalog.Entry)] {
        let lower = query.lowercased()
        var results: [(KeyActionCatalog.Group.Category, KeyActionCatalog.Entry)] = []
        for group in actionCatalog.groups {
            for entry in group.entries {
                let localizedName = ActionName.label(entry.name, locale: locale).lowercased()
                let rawName = entry.name.lowercased()
                let hex = String(format: "0x%02x", entry.code)
                if localizedName.contains(lower) || rawName.contains(lower) || hex.contains(lower) {
                    results.append((group.category, entry))
                }
            }
        }
        return results
    }

    private func actionButton(_ entry: KeyActionCatalog.Entry, key: PhysicalKeyLayout.Key,
                              assignment: PhysicalKeyLayout.Assignment, code: UInt8,
                              group: KeyActionCatalog.Group.Category) -> some View {
        let pending = activeAction?.code == entry.code
        let current = code == entry.code
        let label = ActionName.label(entry.name, locale: locale)
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Button {
            guard canEdit, selectedIndex == key.index, layer == assignment.layer, isSearching || category == group else { return }
            pendingAction = nil
            guard writesToDevice else {
                draft.assign(entry.code, to: key, assignment: assignment)
                return
            }
            guard let writeTarget, writeTarget.originalCode == code else { return }
            switch KeymapSelection(current: code, selected: entry.code) {
            case .unchanged:
                return
            case .write:
                apply(key, assignment.layer, entry.code)
            case .confirm:
                if !pending { pendingAction = PendingAction(target: writeTarget, code: entry.code, name: entry.name) }
            }
        } label: {
            HStack(spacing: 3) {
                if current || pending {
                    Image(systemName: pending ? "circle.inset.filled" : "checkmark")
                        .font(.caption.weight(.bold))
                        .accessibilityHidden(true)
                }
                Text(verbatim: label)
                    .lineLimit(2)
                    .minimumScaleFactor(0.78)
                    .multilineTextAlignment(.center)
            }
            .font(.callout.weight(current || pending ? .semibold : .regular))
            .foregroundStyle(current || pending ? Color.accentColor : Color.primary)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(current || pending ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canEdit)
        .help(label)
        .accessibilityValue(Text(appLocalized(pending ? "待写入" : current ? "当前动作" : "")))
        .accessibilityIdentifier(String(format: "keymap-action-%@-%02X", group.rawValue, entry.code))
    }

    private func layoutBit(_ bit: Int32) -> Binding<Bool> {
        Binding(get: { (layoutValue ?? layout.layoutValue) & bit != 0 }, set: { enabled in
            let current = layoutValue ?? layout.layoutValue
            layoutValue = enabled ? current | bit : current & ~bit
        })
    }

    private func categoryName(_ category: KeyActionCatalog.Group.Category) -> String {
        switch category {
        case .keyboard: "标准键"
        case .media: "媒体"
        case .layers: "层"
        case .advanced: "高级"
        case .lightingAndScreen: "灯光与屏幕"
        case .macros: "宏"
        }
    }
}

private let actionCatalog = KeyActionCatalog()

private struct KeyboardLayoutView: View {
    let layout: PhysicalKeyLayout
    let layer: UInt8
    let draft: KeymapDraft
    @Binding var selectedIndex: Int?

    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { proxy in
            let pitch = proxy.size.width / 16
            let rowHeight = proxy.size.height / 5
            ZStack(alignment: .topLeading) {
                ForEach(layout.keys, id: \.index) { key in
                    if let assignment = key.assignments.first(where: { $0.layer == layer }) {
                        keycap(key, assignment: assignment, pitch: pitch, rowHeight: rowHeight)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func keycap(_ key: PhysicalKeyLayout.Key, assignment: PhysicalKeyLayout.Assignment,
                        pitch: Double, rowHeight: Double) -> some View {
        let gap = min(5, pitch * 0.1)
        let rects = key.rects.map {
            CGRect(x: $0.x * pitch + gap / 2, y: Double($0.y) * rowHeight + gap / 2,
                   width: pitch * $0.width - gap, height: rowHeight * Double($0.height) - gap)
        }
        let bounds = rects.reduce(CGRect.null) { $0.union($1) }
        let segments = rects.map { $0.offsetBy(dx: -bounds.minX, dy: -bounds.minY) }
        let shape = KeycapOutline(segments: segments)
        let selected = selectedIndex == key.index
        let code = draft.code(for: key, assignment: assignment)
        let changed = code != assignment.code
        let name = changed ? KeyActionCatalog.name(for: code) : assignment.actionName
        let position = key.positionCode == 0xe6 ? "Fn" : ActionName.compact(key.position)
        let label = ActionName.label(name, locale: locale)
        let caption = key.positionCode == 0xe6 && code == 0xe6 ? "Fn" : ActionName.keycap(name, label: label)

        let special = key.positionCode > 0x27 && key.positionCode != 0x2c && !(0x2d...0x38).contains(key.positionCode)
        let base = Color(nsColor: .controlBackgroundColor)
        let selectedFill = Color.accentColor.opacity(scheme == .dark ? 0.28 : 0.16)
        return Button {
            selectedIndex = key.index
        } label: {
            VStack(spacing: 2) {
                Text(verbatim: caption)
                    .font(.system(size: caption.count <= 2 ? 15 : 12, weight: selected ? .semibold : .medium, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)

                if caption != position {
                    Text(verbatim: position)
                        .font(.system(size: 10))
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                }
            }
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 2)
            .frame(width: bounds.width, height: bounds.height)
            .background {
                shape.fill(Color.black.opacity(scheme == .dark ? 0.45 : 0.14)).offset(y: 2)
                shape.fill(base)
                if selected {
                    shape.fill(selectedFill)
                } else if special {
                    shape.fill(Color.primary.opacity(scheme == .dark ? 0.08 : 0.05))
                }
                shape.fill(.linearGradient(colors: [.white.opacity(scheme == .dark ? 0.06 : 0.22), .clear],
                                           startPoint: .top, endPoint: .bottom))
                shape.stroke(selected ? Color.accentColor : (changed ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.14)),
                             lineWidth: selected ? 2 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if changed {
                    Circle().fill(Color.accentColor)
                        .frame(width: 5, height: 5)
                        .padding(4)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .modifier(KeyHover(shape: shape))
        .position(x: bounds.midX, y: bounds.midY)
        .help(label)
        .accessibilityLabel(Text(verbatim: "\(ActionName.label(key.position, locale: locale)) · \(label)"))
        .accessibilityValue(Text(appLocalized(changed ? "有草稿改动" : "")))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("key-\(key.index)")
    }
}

// Hover state belongs to the key, so moving the mouse does not rebuild the entire board.
private struct KeyHover: ViewModifier {
    let shape: KeycapOutline
    @State private var hovered = false

    func body(content: Content) -> some View {
        content.overlay {
            if hovered {
                shape.fill(Color.accentColor.opacity(0.14))
                    .overlay(shape.stroke(Color.accentColor, lineWidth: 1.5))
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovered = $0 }
    }
}

enum ActionName {
    private static let chinese = labels(for: .simplifiedChinese)
    private static let english = labels(for: .english)

    static func label(_ name: String, locale: Locale) -> String {
        let labels = locale.language.languageCode?.identifier == "zh" ? chinese : english
        return labels[name] ?? name
    }

    // Include actions already stored on the keyboard even if absent from the picker.
    private static func labels(for language: AppLanguage) -> [String: String] {
        var labels: [String: String] = [:]
        for code in UInt8.min...UInt8.max {
            let name = KeyActionCatalog.name(for: code)
            if name.count == 1 || name.hasPrefix("0x") { continue }
            if name.hasPrefix("Shift + "), name != "Shift + Grave" {
                labels[name] = language == .simplifiedChinese ? "⇧ + " + name.suffix(1) : name
                continue
            }
            var resource: LocalizedStringResource
            if name.hasPrefix("Macro "), let slot = UInt8(name.dropFirst(6)) {
                resource = appLocalized("宏 \(slot)")
            } else {
                resource = appLocalized(key: key(name))
            }
            resource.locale = language.locale
            labels[name] = String(localized: resource)
        }
        return labels
    }

    private static func key(_ name: String) -> String {
        switch name {
        case "Volume Increment": "音量加"
        case "Volume Decrement": "音量减"
        case "Mute": "静音"
        case "Transparent": "透明（沿用下层）"
        case "Disabled": "禁用"
        case "Factory Reset (hold)": "按住恢复出厂设置"
        default: name
        }
    }

    static func keycap(_ name: String, label: String) -> String {
        let legend = compact(name)
        if legend != name || ["Esc", "Tab"].contains(name) { return legend }
        if name.hasPrefix("Bluetooth Slot ") { return "BT" + name.suffix(1) }
        if name.hasPrefix("Shift + ") { return name == "Shift + Grave" ? "⇧`" : "⇧" + name.suffix(1) }
        return label
    }

    static func compact(_ name: String) -> String {
        if name.hasPrefix("Hold Layer ") { return "Fn " + String(name.suffix(1)) }
        if name.hasPrefix("Toggle Layer ") { return "⇪ " + String(name.suffix(1)) }
        if name.hasPrefix("Macro ") { return "M" + String(name.dropFirst(6)) }
        return switch name {
        case "Left GUI", "Right GUI": "⌘"
        case "Left Control", "Right Control": "⌃"
        case "Left Alt", "Right Alt": "⌥"
        case "Left Shift", "Right Shift": "⇧"
        case "Delete Forward": "Del"
        case "Caps Lock": "Caps"
        case "Backspace": "⌫"
        case "International 3": "¥"
        case "Non-US #/~": "# / ~"
        case "Non-US Backslash": "\\"
        case "Up Arrow": "↑"
        case "Down Arrow": "↓"
        case "Left Arrow": "←"
        case "Right Arrow": "→"
        case "Grave": "`"
        case "Print Screen": "Prt"
        case "Scroll Lock": "Scr"
        case "Pause": "Pau"
        case "Calculator": "Calc"
        case "Cycle Connection Mode": "⇄"
        case "Toggle Win/Mac Layout": "Win/Mac"
        case "2.4 GHz Pairing": "2.4G"
        case "Toggle LED Strip": "☀"
        case "Next LED Effect": "☀ →"
        case "Previous LED Effect": "☀ ←"
        case "Increase LED Brightness": "☀ +"
        case "Decrease LED Brightness": "☀ −"
        case "Increase LED Effect Speed": "» +"
        case "Decrease LED Effect Speed": "» −"
        case "Next LED Color": "◉ →"
        case "Previous LED Color": "◉ ←"
        case "Toggle Screen": "▣"
        case "Next Screen Page": "▣ →"
        case "Previous Screen Page": "▣ ←"
        case "Next Screen Mode": "▣ ↓"
        case "Previous Screen Mode": "▣ ↑"
        case "Hold Timer Only": "◷"
        case "Factory Reset (hold)": "↺"
        case "Play/Pause": "▶︎Ⅱ"
        case "Previous Track": "⏮"
        case "Next Track": "⏭"
        case "Home": "↖"
        case "End": "↘"
        case "Page Up": "PgUp"
        case "Page Down": "PgDn"
        case "Application": "☰"
        case "Num Lock": "Num"
        case "Insert": "Ins"
        case "Keypad Enter", "Enter": "↩"
        case "Space": "␣"
        case "Volume Increment": "Vol +"
        case "Volume Decrement": "Vol −"
        case "Disabled": "—"
        case "Transparent": "▽"
        default: name
        }
    }
}
private struct KeycapOutline: Shape {
    let segments: [CGRect]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard segments.count == 2 else {
            for segment in segments {
                path.addRoundedRect(in: segment, cornerSize: CGSize(width: 6, height: 6))
            }
            return path
        }

        let upper = segments[0]
        let lower = segments[1]
        let shoulder = (upper.maxY + lower.minY) / 2
        let shoulderRadius = min(6, (lower.minX - upper.minX) / 2)
        let corners = [
            CGPoint(x: upper.maxX, y: upper.minY),
            CGPoint(x: lower.maxX, y: lower.maxY),
            CGPoint(x: lower.minX, y: lower.maxY),
            CGPoint(x: lower.minX, y: shoulder),
            CGPoint(x: upper.minX, y: shoulder),
            CGPoint(x: upper.minX, y: upper.minY),
        ]
        path.move(to: CGPoint(x: upper.midX, y: upper.minY))
        for (index, corner) in corners.enumerated() {
            path.addArc(tangent1End: corner, tangent2End: corners[(index + 1) % corners.count],
                        radius: corner.y == shoulder ? shoulderRadius : 6)
        }
        path.closeSubpath()
        return path
    }
}
