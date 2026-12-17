#!/usr/bin/env swift
import AppKit
import ApplicationServices

func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value as? T
}

func find(_ element: AXUIElement, _ predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    if predicate(element) { return element }
    let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
    for child in children {
        if let match = find(child, predicate) { return match }
    }
    return nil
}

func hasLabel(_ element: AXUIElement, _ labels: [String]) -> Bool {
    [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].contains { key in
        labels.contains(attribute(element, key) ?? "")
    }
}

@MainActor
func checkWindow() async throws -> Bool {
    guard AXIsProcessTrusted() else {
        print("Accessibility permission required to inspect the offline window.")
        return false
    }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let options = NSWorkspace.OpenConfiguration()
    options.createsNewApplicationInstance = true
    // ApplePersistenceIgnoreState can leave this SwiftUI app running with no window.
    options.arguments = ["--offline"]
    let process = try await NSWorkspace.shared.openApplication(
        at: root.appendingPathComponent(".build/QK65 Config.app"), configuration: options
    )
    defer { process.terminate() }

    let app = AXUIElementCreateApplication(process.processIdentifier)
    func waitFor(_ id: String) async throws -> AXUIElement? {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline && !process.isTerminated {
            try await Task.sleep(for: .milliseconds(200))
            if let element = find(app, { attribute($0, kAXIdentifierAttribute) as String? == id }) {
                return element
            }
        }
        print("Missing", id)
        return nil
    }

    func clickSidebarRow(_ row: AXUIElement) -> Bool {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position: AXValue = attribute(row, kAXPositionAttribute),
              let dimensions: AXValue = attribute(row, kAXSizeAttribute),
              AXValueGetValue(position, .cgPoint, &origin),
              AXValueGetValue(dimensions, .cgSize, &size) else { return false }
        let point = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        var hit: AXUIElement?
        var owner: pid_t = 0
        guard process.isActive,
              AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              let hit, AXUIElementGetPid(hit, &owner) == .success, owner == process.processIdentifier,
              find(row, { CFEqual($0, hit) }) != nil,
              let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        else { return false }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(owner))
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    guard try await waitFor("device-connection") != nil else { return false }
    // A recovered layout replaces the empty state. Leave that draft intact.
    if let apply = find(app, { attribute($0, kAXIdentifierAttribute) as String? == "apply-layout" }) {
        guard attribute(apply, kAXEnabledAttribute) as Bool? == false,
              let row = find(app, { node in
                  attribute(node, kAXRoleAttribute) as String? == kAXRowRole &&
                      find(node, { hasLabel($0, ["按键测试", "Key Test"]) }) != nil
              }), AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
        else { return false }
        print("Recovered layout is read-only on device")
    } else {
        guard try await waitFor("offline-open-layout") != nil,
              let test = try await waitFor("offline-keyboard-test"),
              AXUIElementPerformAction(test, kAXPressAction as CFString) == .success else { return false }
    }
    guard let board = try await waitFor("keyboard-test-board"),
          find(board, { attribute($0, kAXIdentifierAttribute) as String? == "keyboard-test-code-04" }) != nil,
          find(app, { attribute($0, kAXIdentifierAttribute) as String? == "keyboard-test-toggle" }) == nil,
          let clear = try await waitFor("keyboard-test-clear"),
          AXUIElementPerformAction(clear, kAXPressAction as CFString) == .success else { return false }
    print("Key test and clear passed")
    guard let row = find(app, { node in
        attribute(node, kAXRoleAttribute) as String? == kAXRowRole &&
            find(node, { hasLabel($0, ["TFT 屏幕", "TFT Display"]) }) != nil
    }), AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success,
       let tabs = try await waitFor("tft-tab"),
       let clock = find(tabs, { hasLabel($0, ["时钟", "Clock"]) }),
       AXUIElementPerformAction(clock, kAXPressAction as CFString) == .success,
       let sync = try await waitFor("tft-clock-sync"),
       attribute(sync, kAXEnabledAttribute) as Bool? == false,
       try await waitFor("tft-clock-date-order") != nil,
       try await waitFor("tft-clock-hours") != nil else { return false }
    let removed = ["reset-preview", "tft-factory-clock-preview", "tft-clock-apply"]
    guard find(app, { removed.contains(attribute($0, kAXIdentifierAttribute) ?? "") }) == nil else { return false }
    print("Clock format and offline write guard passed")
    for (titles, id) in [(["宏", "Macros"], "macro-write"),
                         (["灯带", "Lighting"], "lighting-mode"),
                         (["设备信息", "Device Info"], "app-language")] {
        guard let row = find(app, { node in
            attribute(node, kAXRoleAttribute) as String? == kAXRowRole &&
                find(node, { hasLabel($0, titles) }) != nil
        }), clickSidebarRow(row),
            let control = try await waitFor(id),
            attribute(control, kAXEnabledAttribute) as Bool? == (id == "app-language")
        else { print("Unexpected offline state", id); return false }
        print("Verified", id)
    }
    return true
}

exit(try await checkWindow() ? EXIT_SUCCESS : EXIT_FAILURE)
