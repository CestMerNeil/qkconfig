import SwiftUI

struct SymbolTile: View {
    let icon: String
    let tint: Color

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 24, height: 24)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.white.opacity(0.16)))
            .accessibilityHidden(true)
    }
}

struct BrandMarkView: View {
    let image: NSImage
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFit()
            .frame(width: 30, height: 30)
            .padding(2)
            .background(
                scheme == .dark ? Color.white.opacity(0.92) : Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.primary.opacity(scheme == .dark ? 0.14 : 0.10), lineWidth: 0.75)
            )
            .accessibilityHidden(true)
    }
}

extension View {
    func workspacePage(maxWidth: CGFloat = 1080) -> some View {
        frame(maxWidth: maxWidth, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .top)
    }

    func workspacePanel() -> some View {
        modifier(WorkspacePanelModifier())
    }

    func keyboardDeck() -> some View {
        modifier(KeyboardDeckModifier())
    }
}

private struct WorkspacePanelModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .background(
                Color(nsColor: .controlBackgroundColor).opacity(scheme == .dark ? 0.65 : 0.92),
                in: shape
            )
            .overlay {
                shape
                    .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.10 : 0.08), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

private struct KeyboardDeckModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        content
            .padding(12)
            .background {
                shape
                    .fill(
                        .linearGradient(
                            colors: scheme == .dark
                                ? [Color(white: 0.16), Color(white: 0.12)]
                                : [Color(white: 0.89), Color(white: 0.83)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .shadow(color: .black.opacity(scheme == .dark ? 0.30 : 0.10), radius: 6, y: 3)
            }
            .overlay {
                shape
                    .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.14 : 0.10), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

struct KeyboardIllustration: View {
    var body: some View {
        Canvas { context, size in
            let unit = size.width / 16.6
            let body = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: unit * 0.46)
            context.fill(body, with: .linearGradient(Gradient(colors: [Color(white: 0.47), Color(white: 0.22)]),
                                                    startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            let rows: [[Double]] = [
                Array(repeating: 1, count: 13) + [2, 1],
                [1.5] + Array(repeating: 1, count: 12) + [1.5, 1],
                [1.75] + Array(repeating: 1, count: 11) + [2.25, 1],
                [2.25] + Array(repeating: 1, count: 10) + [1.75, 1, 1],
                [1.25, 1.25, 1.25, 6.25, 1, 1, 1, 1, 1, 1]
            ]
            for (row, widths) in rows.enumerated() {
                var x = 0.35
                for (index, width) in widths.enumerated() {
                    let rect = CGRect(x: unit * x, y: unit * (0.35 + Double(row)),
                                      width: unit * (width - 0.10), height: unit * 0.88)
                    let key = Path(roundedRect: rect, cornerRadius: unit * 0.15)
                    let tint: Color = row == 0 && index == 0 ? .orange :
                        (width > 1 && width < 5 || x > 14 ? Color(white: 0.68) : Color(white: 0.95))
                    context.fill(key, with: .color(tint))
                    context.stroke(key, with: .color(.white.opacity(0.4)), lineWidth: unit * 0.04)
                    x += width
                }
            }
        }
        .aspectRatio(16.6 / 5.6, contentMode: .fit)
        .shadow(color: .black.opacity(0.20), radius: 5, y: 4)
        .accessibilityHidden(true)
    }
}

/// High-contrast macOS segmented control preserving AXButton semantics for automation.
@available(macOS 26, *)
struct NativeSegmentedControl<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(Value, String)]
    var compact: Bool = false

    @State private var hover: Value?
    @Namespace private var highlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let trackFill = scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.065)
        let activeFill = scheme == .dark ? Color.white.opacity(0.18) : Color(nsColor: .controlBackgroundColor)
        let activeStroke = scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)

        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, label in
                let active = selection == value
                Button {
                    if !active { selection = value }
                } label: {
                    Text(verbatim: label)
                        .font((compact ? Font.callout : Font.body).weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, compact ? 10 : 12)
                        .frame(minWidth: 44, maxWidth: .infinity, minHeight: compact ? 26 : 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background {
                    if active {
                        Capsule()
                            .fill(activeFill)
                            .overlay(Capsule().strokeBorder(activeStroke, lineWidth: 0.75))
                            .shadow(color: .black.opacity(scheme == .dark ? 0.24 : 0.08), radius: 2, y: 1)
                            .matchedGeometryEffect(id: "selection", in: highlight)
                    } else if hover == value && enabled {
                        Capsule().fill(Color.primary.opacity(0.05))
                    }
                }
                .onHover { inside in hover = inside ? value : nil }
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(3)
        .background(trackFill, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(scheme == .dark ? 0.10 : 0.06), lineWidth: 0.75))
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: selection)
        .accessibilityElement(children: .contain)
    }
}

@available(macOS 26, *)
typealias NativeGlassPicker<Value: Hashable> = NativeSegmentedControl<Value>
