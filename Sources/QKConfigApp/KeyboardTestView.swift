import AppKit
import QKCore
import SwiftUI

@available(macOS 26, *)
struct KeyboardTestView: View {
    let isActive: () -> Bool

    // Each key observes only its own visual state. Repeats and unsupported
    // events leave SwiftUI untouched, including the board geometry.
    @Observable fileprivate final class KeyState {
        enum Status { case idle, pressed, checked }
        var status = Status.idle
    }

    private final class TestBoard {
        private var session = KeyboardTestSession()
        lazy var keys = Dictionary(uniqueKeysWithValues: KeyboardTestSession.keyCodes.map { ($0, KeyState()) })
        var lastPressedCode: UInt8?
        var checkedCount = 0

        func update(_ change: (inout KeyboardTestSession) -> Void) {
            let old = session
            change(&session)
            checkedCount = session.checked.count
            if let newlyPressed = session.pressed.subtracting(old.pressed).first {
                lastPressedCode = newlyPressed
            } else if session.checked.isEmpty && session.pressed.isEmpty {
                lastPressedCode = nil
            }
            guard old.pressed != session.pressed || old.checked != session.checked else { return }
            let changed = old.pressed.symmetricDifference(session.pressed)
                .union(old.checked.symmetricDifference(session.checked))
            for code in changed {
                keys[code]?.status = session.pressed.contains(code) ? .pressed :
                    session.checked.contains(code) ? .checked : .idle
            }
        }
    }

    @State private var board = TestBoard()
    @State private var lastCode: UInt8?
    @State private var checkedCount = 0
    @Environment(\.locale) private var locale

    static let rows: [[UInt8]] = [
        [0x29, 0, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f, 0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0xc7, 0xb5, 0xba, 0xb9],
        [0x35, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2d, 0x2e, 0x2a, 0x49, 0x4a, 0x4b, 0x53, 0x54, 0x55, 0x56],
        [0x2b, 0x14, 0x1a, 0x08, 0x15, 0x17, 0x1c, 0x18, 0x0c, 0x12, 0x13, 0x2f, 0x30, 0x31, 0x4c, 0x4d, 0x4e, 0x5f, 0x60, 0x61, 0x57],
        [0x39, 0x04, 0x16, 0x07, 0x09, 0x0a, 0x0b, 0x0d, 0x0e, 0x0f, 0x33, 0x34, 0x28, 0, 0, 0, 0, 0x5c, 0x5d, 0x5e, 0],
        [0xa1, 0x1d, 0x1b, 0x06, 0x19, 0x05, 0x11, 0x10, 0x36, 0x37, 0x38, 0, 0, 0xa5, 0, 0x52, 0, 0x59, 0x5a, 0x5b, 0x58],
        [0xa0, 0xa2, 0xa3, 0, 0, 0, 0x2c, 0, 0, 0xa7, 0xa6, 0xe6, 0x65, 0xa4, 0x50, 0x51, 0x4f, 0x62, 0, 0x63, 0],
        [0x64, 0x89]
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Text(appLocalized("已测试 \(checkedCount) / 111"))
                            .font(.callout.weight(.medium))
                            .monospacedDigit()
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.06), in: Capsule())

                        if let lastCode {
                            let name = lastCode == 0xe6 ? "Fn" : KeyActionCatalog.name(for: lastCode)
                            Text(verbatim: "\(ActionName.label(name, locale: locale)) · 0x\(String(format: "%02X", lastCode))")
                                .font(.callout.monospaced())
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        } else {
                            Text(appLocalized("在键盘上按键即可开始检测"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 0)
                    Button(appLocalized("清除测试记录"), systemImage: "arrow.counterclockwise") {
                        board.update { $0.clearChecks() }
                        checkedCount = board.checkedCount
                        lastCode = board.lastPressedCode
                    }
                    .buttonStyle(.bordered)
                    .fixedSize()
                    .accessibilityIdentifier("keyboard-test-clear")
                }
                GeometryReader { proxy in
                    let pitch = proxy.size.width / 22.8
                    let height = proxy.size.height / 6.32
                    ZStack(alignment: .topLeading) {
                        ForEach(0..<6, id: \.self) { row in
                            ForEach(Self.rows[row].indices, id: \.self) { column in
                                let code = Self.rows[row][column]
                                if let state = board.keys[code] {
                                    let rect = keyFrame(row: row, column: column, pitch: pitch, height: height)
                                    Indicator(code: code, state: state)
                                        .frame(width: rect.width, height: rect.height)
                                        .position(x: rect.midX, y: rect.midY)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .aspectRatio(22.8 / 7.4, contentMode: .fit)
                .keyboardDeck()
                .accessibilityElement(children: .contain)
                .accessibilityLabel(appLocalized("按键测试"))
                .accessibilityIdentifier("keyboard-test-board")

                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 20) {
                            Label {
                                Text(appLocalized("按下"))
                            } icon: {
                                Image(systemName: "circle.fill").foregroundStyle(.blue)
                            }
                            Label {
                                Text(appLocalized("已测试"))
                            } icon: {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            }
                            Label {
                                Text(appLocalized("未测试"))
                            } icon: {
                                Image(systemName: "circle").foregroundStyle(.secondary)
                            }
                        }
                        .font(.callout.weight(.medium))

                        Text(appLocalized("部分系统键和 Fn 键由系统或键盘处理，可能不会显示。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 12)

                    HStack(spacing: 8) {
                        Text(appLocalized("国际扩展键"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(Self.rows[6], id: \.self) { code in
                            if let state = board.keys[code] {
                                Indicator(code: code, state: state)
                                    .frame(width: 34, height: 28)
                            }
                        }
                    }
                }
            }
            .workspacePage()
        }
        .background {
            KeyboardTestEventView(capture: { event in
                guard isActive() else { return false }
                board.update { session in
                    session.setActive(true)
                    session.handle(event)
                }
                checkedCount = board.checkedCount
                lastCode = board.lastPressedCode
                return true
            }, pause: { board.update { $0.setActive(false) } })
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    private func keyFrame(row: Int, column: Int, pitch: CGFloat, height: CGFloat) -> CGRect {
        var x = CGFloat(column)
        var width: CGFloat = 1
        var rows: CGFloat = 1
        if column >= 17 {
            x += 1.8
            if row == 5 && column == 17 { width = 2 }
            if (row == 2 || row == 4) && column == 20 { rows = 2 }
        } else if column >= 14 {
            x += 1.4
        } else {
            switch row {
            case 0:
                if column >= 6 { x += 0.5 }
                if column >= 10 { x += 0.5 }
            case 1:
                if column == 13 { width = 2 }
            case 2:
                if column > 0 { x += 0.5 }
                if column == 0 || column == 13 { width = 1.5 }
            case 3:
                if column > 0 { x += 0.75 }
                if column == 0 { width = 1.75 }
                if column == 12 { width = 2.25 }
            case 4:
                if column > 0 { x += 1.25 }
                if column == 0 { width = 2.25 }
                if column == 13 { x = 12.25; width = 2.75 }
            default:
                if column < 3 { x *= 1.25; width = 1.25 }
                else if column == 6 { x = 3.75; width = 6.25 }
                else { x += 1 }
            }
        }
        let y = CGFloat(row) + (row == 0 ? 0 : 0.32)
        return CGRect(x: x * pitch, y: y * height, width: width * pitch, height: rows * height)
            .insetBy(dx: 2, dy: 2.5)
    }

    private struct Indicator: View {
        let code: UInt8
        let state: KeyState
        @Environment(\.locale) private var locale

        var body: some View {
            let name = code == 0xe6 ? "Fn" : KeyActionCatalog.name(for: code)
            let label = ActionName.label(name, locale: locale)
            let pressed = state.status == .pressed
            let checked = state.status == .checked
            let fill = pressed ? Color.accentColor : Color(nsColor: .controlBackgroundColor)
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            let caption: String
            switch code {
            case 0x4b: caption = "⇞"
            case 0x4e: caption = "⇟"
            case 0xb9: caption = "Vol+"
            case 0xba: caption = "Vol−"
            default: caption = ActionName.compact(name).replacingOccurrences(of: "Keypad ", with: "")
            }
            return Text(verbatim: caption)
                .font(.system(size: caption.count < 3 ? 13 : 11, weight: .medium, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .padding(.horizontal, 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(pressed ? Color.white : Color.primary)
                .background {
                    shape.fill(Color.black.opacity(0.18)).offset(y: pressed ? 0 : 2)
                    shape.fill(fill)
                    if checked { shape.fill(Color.green.opacity(0.18)) }
                    shape.strokeBorder(checked ? Color.green.opacity(0.8) : Color.primary.opacity(0.12))
                }
                .overlay(alignment: .topTrailing) {
                    if checked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(.green)
                            .padding(3)
                            .accessibilityHidden(true)
                    }
                }
                .offset(y: pressed ? 2 : 0)
                .help(Text(verbatim: label))
                .accessibilityLabel(Text(verbatim: label))
                .accessibilityValue(appLocalized(pressed ? "按下" : checked ? "已测试" : "未测试"))
                .accessibilityIdentifier(String(format: "keyboard-test-code-%02X", code))
        }
    }
}

private struct KeyboardTestEventView: NSViewRepresentable {
    let capture: @MainActor (NSEvent) -> Bool
    let pause: @MainActor () -> Void

    func makeNSView(context: Context) -> EventView {
        let view = EventView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: EventView, context: Context) {
        view.capture = capture
        view.pause = pause
    }

    static func dismantleNSView(_ view: EventView, coordinator: ()) {
        view.stop()
    }

    final class EventView: NSView {
        var capture: ((NSEvent) -> Bool)?
        var pause: (() -> Void)?
        private var monitor: Any?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            stop()
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }

            NotificationCenter.default.addObserver(self, selector: #selector(windowResigned),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                let consumed = MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.isKeyWindow, window.attachedSheet == nil,
                          event.window == nil || event.window === window else { return false }
                    return self.capture?(event) == true
                }
                return consumed ? nil : event
            }
        }

        func stop() {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        @objc private func windowResigned(_ notification: Notification) {
            pause?()
        }
    }
}
