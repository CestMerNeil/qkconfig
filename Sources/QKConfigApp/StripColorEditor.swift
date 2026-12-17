import SwiftUI

struct StripColor: Equatable {
    static let presets: [UInt32] = [
        0xff0000, 0xff00fc, 0x7e00ff, 0x0000ff, 0x0089fd, 0x00fcff, 0x339933, 0x00ff00
    ]

    var hue: Double
    var saturation: Double
    var value: Double

    init(rgb: [UInt8]) {
        let c = rgb.map { Double($0) / 255 }
        let peak = c.max()!
        let span = peak - c.min()!
        value = peak
        saturation = peak == 0 ? 0 : span / peak
        if span == 0 { hue = 0 }
        else if peak == c[0] { hue = (c[1] - c[2]) / span / 6 }
        else if peak == c[1] { hue = ((c[2] - c[0]) / span + 2) / 6 }
        else { hue = ((c[0] - c[1]) / span + 4) / 6 }
        if hue < 0 { hue += 1 }
    }

    init(preset: UInt32) {
        self.init(rgb: [16, 8, 0].map { UInt8(truncatingIfNeeded: preset >> $0) })
    }

    var rgb: [UInt8] {
        let sector = hue * 6
        let low = value * (1 - saturation)
        let mid = value - (value - low) * abs(sector.truncatingRemainder(dividingBy: 2) - 1)
        let channels: [Double]
        switch Int(sector) {
        case 1: channels = [mid, value, low]
        case 2: channels = [low, value, mid]
        case 3: channels = [low, mid, value]
        case 4: channels = [mid, low, value]
        case 5: channels = [value, low, mid]
        default: channels = [value, mid, low]
        }
        return channels.map { UInt8(clamping: Int(($0 * 255).rounded())) }
    }

    var hex: String { "#" + rgb.map { String(format: "%02X", $0) }.joined() }
    var color: Color {
        let c = rgb.map { Double($0) / 255 }
        return Color(.sRGB, red: c[0], green: c[1], blue: c[2])
    }
}

@available(macOS 26, *)
struct StripColorEditor: View {
    private let original: [UInt8]
    private let save: (String) -> Void
    @State private var selection: StripColor
    @State private var fields: [String]
    @State private var hexInput: String
    @FocusState private var channel: Int?
    @FocusState private var editingHex: Bool

    init(rgb: [UInt8], save: @escaping (String) -> Void) {
        original = rgb
        self.save = save
        let initial = StripColor(rgb: rgb)
        _selection = State(initialValue: initial)
        _fields = State(initialValue: rgb.map(String.init))
        _hexInput = State(initialValue: initial.hex)
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                ForEach(StripColor.presets, id: \.self) { code in
                    let preset = StripColor(preset: code)
                    let active = selection.rgb == preset.rgb
                    Button { commit(preset) } label: {
                        Circle().fill(preset.color)
                            .overlay(Circle().strokeBorder(.primary.opacity(active ? 0.4 : 0.14), lineWidth: active ? 1.5 : 1))
                            .overlay {
                                if active {
                                    Image(systemName: "checkmark")
                                        .font(.caption.bold())
                                        .foregroundStyle(preset.prefersDarkGlyph ? Color.black.opacity(0.82) : Color.white)
                                        .shadow(color: .black.opacity(preset.prefersDarkGlyph ? 0 : 0.35), radius: 1.5)
                                }
                            }
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: preset.hex))
                    .accessibilityIdentifier("lighting-preset-\(preset.hex.dropFirst())")
                }
                Spacer()
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selection.color)
                    .frame(width: 30, height: 24)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.primary.opacity(0.14)))
                TextField("#RRGGBB", text: $hexInput)
                    .textFieldStyle(.roundedBorder)
                    .monospaced()
                    .frame(width: 88)
                    .focused($editingHex)
                    .onSubmit(submitHex)
                    .accessibilityLabel(Text(verbatim: "Hex"))
                    .accessibilityIdentifier("lighting-rgb")
            }
            HStack(spacing: 22) {
                VStack(spacing: 14) {
                    spectrum(hue: false).frame(height: 120)
                    spectrum(hue: true).frame(height: 16)
                }
                VStack(spacing: 11) {
                    ForEach(0..<3, id: \.self) { index in
                        let label = ["R", "G", "B"][index]
                        HStack {
                            Text(verbatim: label).font(.callout.monospaced().weight(.medium))
                                .frame(width: 14, alignment: .leading)
                            TextField("", text: $fields[index])
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                                .monospacedDigit()
                                .frame(width: 62)
                                .focused($channel, equals: index)
                                .onSubmit(submit)
                                .accessibilityLabel(Text(verbatim: label))
                                .accessibilityIdentifier("lighting-\(label)")
                        }
                    }
                }
            }
        }
        .padding(.vertical, 6)
        .onChange(of: channel) { old, new in
            if old != nil && new == nil { submit() }
        }
        .onChange(of: editingHex) { old, new in
            if old && !new { submitHex() }
        }
    }

    private func submit() {
        let bytes = fields.compactMap { UInt8($0) }
        guard bytes.count == 3 else {
            fields = selection.rgb.map(String.init)
            return
        }
        commit(StripColor(rgb: bytes))
    }

    private func submitHex() {
        let cleaned = hexInput.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            hexInput = selection.hex
            return
        }
        commit(StripColor(preset: value))
    }

    private func commit(_ color: StripColor) {
        selection = color
        fields = color.rgb.map(String.init)
        hexInput = color.hex
        if color.rgb != original { save(color.hex) }
    }

    private func spectrum(hue: Bool) -> some View {
        GeometryReader { space in
            let size = space.size
            let knobRadius: CGFloat = 8
            let insetX = min(knobRadius, size.width / 2)
            let insetY = hue ? size.height / 2 : min(knobRadius, size.height / 2)
            let usableW = max(1, size.width - insetX * 2)
            let usableH = max(1, size.height - insetY * 2)
            let x = insetX + (hue ? selection.hue : selection.saturation) * usableW
            let y = hue ? size.height / 2 : insetY + (1 - selection.value) * usableH
            let tint = Color(hue: selection.hue, saturation: 1, brightness: 1)
            let colors = hue ? (0...6).map { Color(hue: Double($0) / 6, saturation: 1, brightness: 1) } : [.white, tint]
            LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
                .overlay {
                    if !hue { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom) }
                }
                .clipShape(RoundedRectangle(cornerRadius: hue ? 8 : 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: hue ? 8 : 10, style: .continuous)
                        .strokeBorder(.primary.opacity(0.10), lineWidth: 0.75)
                )
                .overlay(alignment: .topLeading) {
                    Circle().fill(hue ? tint : selection.color)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                        .frame(width: knobRadius * 2, height: knobRadius * 2)
                        .shadow(color: .black.opacity(0.42), radius: 2, y: 1)
                        .position(x: x, y: y)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        selection = color(at: drag.location, in: size, hue: hue)
                        fields = selection.rgb.map(String.init)
                        hexInput = selection.hex
                    }
                    .onEnded { drag in commit(color(at: drag.location, in: size, hue: hue)) })
        }
    }

    private func color(at point: CGPoint, in size: CGSize, hue: Bool) -> StripColor {
        var result = selection
        let knobRadius: CGFloat = 8
        let insetX = min(knobRadius, size.width / 2)
        let insetY = min(knobRadius, size.height / 2)
        let usableW = max(1, size.width - insetX * 2)
        let usableH = max(1, size.height - insetY * 2)
        let x = min(1, max(0, (point.x - insetX) / usableW))
        if hue {
            result.hue = x
        } else {
            result.saturation = x
            result.value = 1 - min(1, max(0, (point.y - insetY) / usableH))
        }
        return result
    }
}

private extension StripColor {
    var prefersDarkGlyph: Bool {
        let c = rgb.map { Double($0) / 255 }
        let luminance = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
        return luminance > 0.68
    }
}
