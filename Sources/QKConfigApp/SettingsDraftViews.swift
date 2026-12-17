import AppKit
import QKCore
import SwiftUI

@available(macOS 26, *)
struct LightingView: View {
    struct Draft: Equatable {
        var mode: UInt8
        var colorful: Bool
        var brightness: UInt8
        var speed: UInt8

        init(_ profile: LightingProfile?, pending: WiredDeviceModel.LightingChange = .init()) {
            mode = pending.mode ?? profile.flatMap { LightingProfile.modes[$0.modeCode] == nil ? nil : $0.modeCode } ?? 4
            colorful = pending.colorful ?? (profile?.colorfulCode == 1)
            brightness = min(pending.brightness ?? profile?.brightnessCode ?? 3, 5)
            speed = min(pending.speed ?? profile?.speedCode ?? 2, 5)
        }
    }

    let profile: LightingProfile?
    let live: WiredDeviceModel.LightingState
    let pending: WiredDeviceModel.LightingChange
    @Environment(\.locale) private var locale
    let deviceWritesBlocked: Bool
    let apply: (WiredDeviceModel.LightingChange) -> Void
    let reread: () -> Void
    @State private var levelPreview: Draft?
    @State private var draggingField: PartialKeyPath<Draft>?
    @State private var lastLevelRelease: TimeInterval?

    private var draft: Draft {
        Draft(live.readback?.profile ?? profile, pending: pending)
    }

    private var liveWriteBlocked: Bool { live.readback == nil || deviceWritesBlocked || live.hasFailed }
    private var controlsBusy: Bool { liveWriteBlocked }

    private func control<Value: Equatable>(_ field: WritableKeyPath<Draft, Value>,
                                           change: @escaping (Value) -> WiredDeviceModel.LightingChange) -> Binding<Value> {
        Binding(get: { draft[keyPath: field] }, set: { value in
            guard !controlsBusy, draft[keyPath: field] != value else { return }
            apply(change(value))
        })
    }

    var body: some View {
        let local = levelPreview ?? draft
        let mode = local.mode
        let fields = LightingProfile.modes[mode]?.fields ?? []
        let showFixedColor = fields.contains(.color) && !local.colorful && live.readback != nil
        Form {
            Section {
                LightingStripPreview(
                    mode: mode,
                    colorful: local.colorful,
                    brightness: local.brightness,
                    speed: local.speed,
                    rgb: parsedPendingRGB ?? live.readback?.profile.rgb ?? [0, 137, 253]
                )
            } header: {
                Text(appLocalized("灯效预览"))
            }

            Section {
                NativeSegmentedControl(selection: Binding(get: { mode }, set: { apply(.init(mode: $0)) }),
                                       options: LightingProfile.modes.keys.sorted().map { code in
                    var label = appLocalized(key: code == 0 ? "灯光关闭" : LightingProfile.modes[code]?.name ?? "")
                    label.locale = locale
                    return (code, String(localized: label))
                })
                .accessibilityLabel(appLocalized("灯效模式"))
                .accessibilityIdentifier("lighting-mode")
                .disabled(controlsBusy)
                if fields.contains(.brightness) {
                    levelSlider("亮度", field: \.brightness, id: "lighting-brightness") { .init(brightness: $0) }
                }
                if fields.contains(.speed) {
                    levelSlider("速度", field: \.speed, id: "lighting-speed") { .init(speed: $0) }
                }
                if fields.contains(.color) {
                    Toggle(appLocalized("彩色模式"), isOn: control(\.colorful) { .init(colorful: $0) })
                        .disabled(controlsBusy)
                        .accessibilityIdentifier("lighting-colorful")
                        .help(appLocalized("关闭彩色模式后可选择固定颜色。"))
                }
            } header: {
                Text(appLocalized("灯效设置"))
            } footer: {
                if case .unavailable = live {
                    Label(appLocalized("灯带设置不可用"), systemImage: "lightbulb.slash")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("lighting-local-only")
                } else {
                    Text(appLocalized("灯带改动会自动写入键盘。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if showFixedColor, let rgb = parsedPendingRGB ?? live.readback?.profile.rgb {
                Section {
                    StripColorEditor(rgb: rgb) { value in
                        apply(.init(rgb: value))
                    }
                    .id(rgb)
                    .disabled(controlsBusy)
                } header: {
                    Text(appLocalized("固定颜色"))
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 840)
    }

    private var parsedPendingRGB: [UInt8]? {
        guard let hex = pending.rgb?.trimmingCharacters(in: CharacterSet(charactersIn: "#")),
              hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        return [16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
    }

    private func levelSlider(_ title: String.LocalizationValue, field: WritableKeyPath<Draft, UInt8>, id: String,
                             change: @escaping (UInt8) -> WiredDeviceModel.LightingChange) -> some View {
        let committed = control(field, change: change)
        let level = Binding(
            get: { Double(levelPreview?[keyPath: field] ?? committed.wrappedValue) },
            set: { position in
                let value = UInt8(position.rounded())
                // A track click can set the binding before Slider reports editing.
                let event = NSApp.currentEvent?.type
                if draggingField == field || event == .leftMouseDown || event == .leftMouseDragged {
                    if levelPreview == nil { levelPreview = draft }
                    levelPreview?[keyPath: field] = value
                } else if committed.wrappedValue != value {
                    committed.wrappedValue = value
                }
            }
        )
        return LabeledContent {
            Slider(value: level, in: 0...5, step: 1, onEditingChanged: { isEditing in
                if isEditing {
                    draggingField = field
                    if levelPreview == nil { levelPreview = draft }
                } else {
                    draggingField = nil
                    if let preview = levelPreview {
                        let value = preview[keyPath: field]
                        self.levelPreview = nil
                        guard committed.wrappedValue != value else { return }
                        // SwiftUI can finish two editing cycles for one mouse-up.
                        if let event = NSApp.currentEvent, event.type == .leftMouseUp {
                            guard lastLevelRelease != event.timestamp else { return }
                            lastLevelRelease = event.timestamp
                        }
                        committed.wrappedValue = value
                    }
                }
            })
            .disabled(controlsBusy)
            .accessibilityLabel(appLocalized(title))
            .accessibilityIdentifier(id)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: field == \.brightness ? "sun.max.fill" : "speedometer")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(appLocalized(title))
                Text(verbatim: String(Int(level.wrappedValue)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct LightingStripPreview: View {
    let mode: UInt8
    let colorful: Bool
    let brightness: UInt8
    let speed: UInt8
    let rgb: [UInt8]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var baseColor: Color {
        let c = rgb.map { Double($0) / 255 }
        return c.count == 3 ? Color(.sRGB, red: c[0], green: c[1], blue: c[2]) : .cyan
    }

    var body: some View {
        let level = mode == 0 ? 0.0 : max(0.18, Double(brightness) / 5.0)
        let interval = reduceMotion || mode == 0 || mode == 4 ? 60.0 : 1.0 / 24.0
        TimelineView(.periodic(from: .now, by: interval)) { context in
            let t = context.date.timeIntervalSinceReferenceDate * (0.45 + Double(speed) * 0.25)
            let pulse = mode == 2 ? (0.35 + 0.65 * (0.5 + 0.5 * sin(t * 2.2))) : 1.0
            let shift = reduceMotion ? 0.0 : t.truncatingRemainder(dividingBy: 1.0)

            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.85))
                if mode == 0 {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                        .frame(height: 10)
                        .padding(.horizontal, 14)
                } else {
                    stripGradient(shift: shift)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .frame(height: 10)
                        .padding(.horizontal, 14)
                        .opacity(level * pulse)
                        .shadow(color: (colorful ? .cyan : baseColor).opacity(0.45 * level * pulse), radius: 8)
                }
            }
            .frame(height: 36)
        }
        .accessibilityHidden(true)
    }

    private func stripGradient(shift: Double) -> LinearGradient {
        if !colorful && mode != 3 {
            if mode == 1 || mode == 5 {
                let offset = shift
                return LinearGradient(
                    stops: [
                        .init(color: baseColor.opacity(0.35), location: max(0, offset - 0.3)),
                        .init(color: baseColor, location: offset),
                        .init(color: baseColor.opacity(0.35), location: min(1, offset + 0.3)),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            }
            return LinearGradient(colors: [baseColor], startPoint: .leading, endPoint: .trailing)
        }
        let palette: [Color] = [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .red]
        return LinearGradient(
            colors: palette,
            startPoint: UnitPoint(x: shift - 0.5, y: 0.5),
            endPoint: UnitPoint(x: shift + 0.5, y: 0.5)
        )
    }
}

@available(macOS 26, *)
struct ScreenFormatView: View {
    struct Draft {
        var hours: UInt8
        var dateOrder: String

        func formatEdit(over formats: DisplayFormats?) -> ScreenClockIntent? {
            guard let formats, formats.isKnown,
                  formats.timeFormat != "\(hours)-hour" || formats.dateOrder != dateOrder else { return nil }
            return .syncAndApply(hours: hours, dateOrder: dateOrder)
        }

        init(_ formats: DisplayFormats?) {
            hours = formats?.timeFormat == "12-hour" ? 12 : 24
            dateOrder = formats?.dateOrder ?? "month/day"
        }
    }

    struct SnapshotDraft {
        let snapshotID: UUID?
        let value: Draft
    }

    let formats: DisplayFormats?
    let snapshotID: UUID?
    let live: WiredDeviceModel.ScreenState
    let canSync: Bool
    let sync: (ScreenClockIntent) -> Void
    @Binding var edited: SnapshotDraft?

    private var draft: Binding<Draft> {
        Binding(get: {
            if let edited, edited.snapshotID == snapshotID { return edited.value }
            return Draft(formats)
        }, set: { edited = SnapshotDraft(snapshotID: snapshotID, value: $0) })
    }

    var body: some View {
        let currentDraft = draft.wrappedValue
        Form {
            Section {
                HStack {
                    Spacer()
                    TFTClockPreviewCard(hours: currentDraft.hours, dateOrder: currentDraft.dateOrder)
                    Spacer()
                }
                .padding(.vertical, 8)
            } header: {
                Text(appLocalized("屏幕预览"))
            }

            Section {
                Picker(appLocalized("日期顺序"), selection: draft.dateOrder) {
                    Text(appLocalized("月/日")).tag("month/day")
                    Text(appLocalized("日/月")).tag("day/month")
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .accessibilityIdentifier("tft-clock-date-order")
                Picker(appLocalized("时间制式"), selection: draft.hours) {
                    Text(appLocalized("12 小时制")).tag(UInt8(12))
                    Text(appLocalized("24 小时制")).tag(UInt8(24))
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .accessibilityIdentifier("tft-clock-hours")
            } header: {
                Text(appLocalized("时间和日期"))
            }
            .disabled(!canSync || formats?.isKnown != true)

            Section {
                HStack(spacing: 14) {
                    SymbolTile(icon: "clock.fill", tint: .blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appLocalized("使用 Mac 的当前时间校正键盘时钟"))
                            .font(.body.weight(.medium))
                        Group {
                            if formats?.isKnown != true {
                                Text(appLocalized("未读取到时钟格式，请连接键盘并重新读取。"))
                            } else if currentDraft.formatEdit(over: formats) != nil {
                                Text(appLocalized("有尚未同步的格式更改"))
                                    .foregroundStyle(Color.accentColor)
                            } else {
                                Text(appLocalized("将同步 Mac 本地时间并应用所选格式。"))
                            }
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(appLocalized("时间校正")) {
                        guard canSync, formats?.isKnown == true else { return }
                        sync(currentDraft.formatEdit(over: formats) ?? .syncOnly)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .help(appLocalized("使用 Mac 的当前时间校正键盘时钟。"))
                    .disabled(!canSync || formats?.isKnown != true)
                    .accessibilityIdentifier("tft-clock-sync")
                }
                .padding(.vertical, 4)
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 760)
    }
}

private struct TFTClockPreviewCard: View {
    let hours: UInt8
    let dateOrder: String

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            let calendar = Calendar.current
            let hour24 = calendar.component(.hour, from: now)
            let minute = calendar.component(.minute, from: now)
            let month = calendar.component(.month, from: now)
            let day = calendar.component(.day, from: now)
            let displayHour = hours == 12 ? ((hour24 % 12 == 0) ? 12 : hour24 % 12) : hour24
            let ampm = hours == 12 ? (hour24 < 12 ? "AM" : "PM") : nil
            let dateText = dateOrder == "day/month"
                ? String(format: "%02d/%02d", day, month)
                : String(format: "%02d/%02d", month, day)

            VStack(spacing: 4) {
                if let ampm {
                    Text(verbatim: ampm)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.cyan.opacity(0.85))
                }
                Text(verbatim: String(format: "%02d:%02d", displayHour, minute))
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text(verbatim: dateText)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .frame(width: 136, height: 136)
            .background(.black, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(8)
            .background(Color(white: 0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.16)))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
        }
        .accessibilityHidden(true)
    }
}
