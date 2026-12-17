#!/usr/bin/env swift
import AppKit
import ApplicationServices
import ScreenCaptureKit

func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value as? T
}

func find(_ element: AXUIElement, _ predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    if predicate(element) { return element }
    let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
    for child in children { if let found = find(child, predicate) { return found } }
    return nil
}
func name(_ item: AXUIElement) -> String {
    for key in ["AXTitle","AXValue","AXDescription"] {
        if let text: String = attribute(item,key), !text.isEmpty {return text}
    }
    return ""
}
func rect(_ element: AXUIElement) -> CGRect {
    var position = CGPoint.zero, size = CGSize.zero
    guard let origin: AXValue = attribute(element, "AXPosition"),
          let dimensions: AXValue = attribute(element, "AXSize"),
          AXValueGetValue(origin, .cgPoint, &position),
          AXValueGetValue(dimensions, .cgSize, &size) else { return .zero }
    return CGRect(origin: position, size: size)
}

func log(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

struct Frame {
    let time: Double
    let pixels: [UInt32]
    let width: Int
    let cost: Double
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

final class Recorder: NSObject, SCStreamOutput {
    let queue = DispatchQueue(label: "offline.capture")
    var frames: [Frame] = []
    var incomplete = 0

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let start = now()
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int, let stamp = info[.displayTime] as? UInt64 else {
            incomplete += 1
            return
        }
        let time = CMClockMakeHostTimeFromSystemUnits(stamp).seconds * 1000
        if status == SCFrameStatus.idle.rawValue, let prior = frames.last {
            frames.append(Frame(time: time, pixels: prior.pixels, width: prior.width, cost: now() - start))
            return
        }
        guard status == SCFrameStatus.complete.rawValue, let buffer = sample.imageBuffer else {
            incomplete += 1
            return
        }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            incomplete += 1
            return
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { incomplete += 1; return }
        var pixels = [UInt32]()
        pixels.reserveCapacity(((width + 3) / 4) * ((height + 3) / 4))
        for y in stride(from: 0, to: height, by: 4) {
            let row = (base + y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt32.self)
            for x in stride(from: 0, to: width, by: 4) { pixels.append(row[x]) }
        }
        frames.append(Frame(time: time, pixels: pixels, width: (width + 3) / 4, cost: now() - start))
    }

    func reset() {
        queue.sync { frames = Array(frames.suffix(1)); incomplete = 0 }
    }
}

func delta(_ a: UInt32, _ b: UInt32) -> Int {
    abs(Int(a & 255) - Int(b & 255)) + abs(Int(a >> 8 & 255) - Int(b >> 8 & 255))
        + abs(Int(a >> 16 & 255) - Int(b >> 16 & 255))
}

func emit(_ frames: [Frame], _ incomplete: Int, _ target: CGRect, _ started: Double,
          _ scenario: String, _ metric: String, _ round: Int, _ cycle: Int, _ correct: Bool) throws -> Bool {
    var status = correct ? "missing" : "wrong"
    var lower = 0.0, upper = 0.0, points = [Double](), progress = [Double]()
    var changed = 0
    if let first = frames.last(where: { $0.time < started }), let final = frames.last,
       final.time >= started, frames.allSatisfy({ $0.pixels.count == first.pixels.count }) {
        let roi = first.pixels.indices.filter { i in
            target.contains(CGPoint(x: i % first.width * 4, y: i / first.width * 4))
                && delta(first.pixels[i], final.pixels[i]) > 48
        }
        changed = roi.count
        if changed >= 8 {
            var previous = 0.0
            for frame in frames where frame.time >= started {
                let matched = roi.reduce(0) { count, i in
                    count + (delta(frame.pixels[i], final.pixels[i]) <= delta(first.pixels[i], final.pixels[i]) / 2 ? 1 : 0)
                }
                let ratio = Double(matched) / Double(changed)
                let elapsed = frame.time - started
                points.append(elapsed)
                progress.append(ratio)
                if upper == 0 && ratio >= (metric == "feedback" ? 0.15 : 0.90) {
                    lower = previous
                    upper = elapsed
                    if correct && incomplete == 0 { status = "ok" }
                }
                previous = elapsed
            }
        }
    }
    let firstChange = progress.firstIndex(where: { $0 > 0 }).map { points[$0] }
    let record: [String: Any] = [
        "scenario": scenario, "round": round, "metric": metric, "status": status,
        "cycle": cycle, "phase": cycle == 1 ? "first" : "hot",
        "firstMatchMs": firstChange as Any,
        "maxFrameGapMs": zip([0.0] + points, points).map { $1 - $0 }.max() ?? 0,
        "lowerMs": lower, "upperMs": upper, "changed": changed, "frameMs": points,
        "progress": progress, "incomplete": incomplete, "eventMs": started,
        "maxProbeMs": frames.map(\.cost).max() ?? 0
    ]
    let data = try JSONSerialization.data(withJSONObject: record, options: .sortedKeys)
    FileHandle.standardOutput.write(data + Data([10]))
    log("\(scenario) \(metric) \(status) \(Int(lower))..\(Int(upper)) ms, changed \(changed), incomplete \(incomplete)")
    return status == "ok"
}

struct Page {
    let id: String
    let labels: [String]
    let control: String
    init(_ id: String, _ cn: String, _ en: String, _ control: String) {
        self.id = id
        labels = [cn, en]
        self.control = control
    }
}

@MainActor
func run() async throws -> Bool {
    let args = CommandLine.arguments
    if args.dropFirst() == ["--fixture"] {
        let frames = [(0, 0), (25, 1), (65, 2), (95, 10)].map { time, lit in
            Frame(time: Double(time), pixels: (0..<10).map { $0 < lit ? 255 : 0 }, width: 10, cost: 0)
        }
        let area = CGRect(x: 0, y: 0, width: 40, height: 4)
        let first = try emit(frames, 0, area, 5, "keys", "feedback", 1, 1, true)
        let hot = try emit(frames, 0, area, 5, "keys", "content", 1, 2, true)
        let lost = try emit(frames, 1, area, 5, "keys", "feedback", 1, 2, true)
        let wrong = try emit(frames, 0, area, 5, "keys", "feedback", 1, 2, false)
        return first && hot && !lost && !wrong
    }
    let rapid = args.count == 3 && args[2] == "--rapid"
    let macro = args.count == 3 && args[2] == "--macro"
    guard rapid || macro || args.count == 4, let round = rapid || macro ? 1 : Int(args[2]), round > 0,
          let count = rapid || macro ? 1 : Int(args[3]), count > 0 else {
        log("Usage: scripts/check-interaction.sh 'path/QK65 Config.app' (ROUND CYCLES | --rapid | --macro)")
        return false
    }
    guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
        log("Accessibility and screen capture access required.")
        return false
    }
    let appURL = URL(fileURLWithPath: args[1]).standardizedFileURL
    guard Bundle(url: appURL)?.executableURL?.lastPathComponent == "QK65Config" else { return false }
    let options = NSWorkspace.OpenConfiguration()
    options.createsNewApplicationInstance = true
    options.arguments = ["--offline"]
    let proc = try await NSWorkspace.shared.openApplication(at: appURL, configuration: options)
    defer { proc.terminate() }
    let pid = proc.processIdentifier
    let app = AXUIElementCreateApplication(pid)
    func readyWindow() async throws -> (AXUIElement, SCWindow)? {
        var requestedFocus = false
        let deadline = ContinuousClock.now + .seconds(8)
        while !proc.isTerminated && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
            guard let win = (attribute(app, "AXWindows") as [AXUIElement]?)?.first,
                  rect(win).width >= 900 else { continue }
            if !requestedFocus {
                requestedFocus = true
                proc.activate(options: [.activateAllWindows])
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                continue
            }
            guard proc.isActive else { continue }
            let shareable = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            if let capture = shareable.windows.first(where: { $0.owningApplication?.processID == pid && $0.frame == rect(win) }) {
                return (win, capture)
            }
        }
        return nil
    }
    guard let (win, capture) = try await readyWindow() else { log("Missing offline window"); return false }
    let bounds = capture.frame
    log("offline pid=\(pid), window=\(bounds)")
    let recorder = Recorder()
    let config = SCStreamConfiguration()
    config.width = Int(bounds.width)
    config.height = Int(bounds.height)
    config.showsCursor = false
    config.ignoreShadowsSingleWindow = true
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
    config.queueDepth = 6
    let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: capture), configuration: config, delegate: nil)
    try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: recorder.queue)
    try await stream.startCapture()
    try await Task.sleep(for: .milliseconds(1600))
    let cursor = CGEvent(source: nil)?.location
    defer { if let cursor, proc.isActive { CGWarpMouseCursorPosition(cursor) } }

    func byID(_ id: String) -> AXUIElement? {
        find(win, { attribute($0, "AXIdentifier") as String? == id })
    }
    func row(_ page: Page) -> AXUIElement? {
        find(win, { attribute($0, "AXRole") as String? == "AXRow" && find($0, {page.labels.contains(name($0))}) != nil })
    }
    func layer(_ labels: [String]) -> AXUIElement? {
        guard let layers = byID("keymap-layers") else { return nil }
        return find(layers, { labels.contains(name($0)) })
    }
    func dispatchClick(_ point: CGPoint, page: Bool) -> Double? {
        let screenPoint = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        guard proc.isActive, bounds.contains(point),
              NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0) == Int(capture.windowID),
              let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        else { log("Window no longer under target"); return nil }
        recorder.reset()
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            event.post(tap: .cghidEventTap)
        }
        return Double(page ? down.timestamp : up.timestamp) / 1e6
    }
    func post(_ scenario: String, _ target: CGRect, page: Bool,
              matches: (AXUIElement) -> Bool = { _ in true }) -> Double? {
        let point = CGPoint(x: target.midX, y: target.midY)
        var hit: AXUIElement?, owner: pid_t = 0
        guard bounds.contains(point), proc.isActive, rect(win) == bounds,
            AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
            let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid, matches(hit)
        else { log("Unsafe or unavailable target \(scenario), active=\(proc.isActive) owner=\(owner) point=\(point)"); return nil }
        return dispatchClick(point, page: page)
    }
    var complete = true
    func click(_ scenario: String, _ element: AXUIElement?, page: Bool, cycle: Int, verify: () -> Bool) async throws -> Bool {
        guard let element else { log("Missing target: \(scenario)"); return false }
        let target = rect(element)
        guard let start = post(scenario, target, page: page) else { return false }
        try await Task.sleep(for: .milliseconds(400))
        guard proc.isActive, rect(win) == bounds else { log("Window changed during \(scenario)"); return false }
        let correct = verify()
        let (frames, incomplete) = recorder.queue.sync { (recorder.frames, recorder.incomplete) }
        let local = target.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        if try !emit(frames, incomplete, local, start, scenario, "feedback", round, cycle, correct) { complete = false }
        if page {
            let detail = CGRect(x: local.maxX + 24, y: 60, width: bounds.width - local.maxX - 40, height: bounds.height - 80)
            if try !emit(frames, incomplete, detail, start, scenario, "content", round, cycle, correct) { complete = false }
        }
        return correct
    }

    let pages = [
        Page("screen", "TFT 屏幕", "TFT Display", "tft-tab"),
        Page("keys", "键位", "Keymap", "keymap-layers"),
        Page("test", "按键测试", "Key Test", "keyboard-test-board"),
        Page("macros", "宏", "Macros", "macro-write"),
        Page("lighting", "灯带", "Lighting", "lighting-mode"),
        Page("settings", "设备信息", "Device Info", "app-language")
    ]
    if macro {
        func report(_ scenario: String, _ cycle: Int, _ status: String,
                    _ from: Double? = nil, _ to: Double? = nil) -> Bool {
            var result: [String: Any] = ["scenario": scenario, "cycle": cycle, "status": status]
            if let from { result["eventMs"] = from }
            if let to, let from {
                result["secondEventMs"] = to
                result["intervalMs"] = to - from
            }
            guard let data = try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys) else { return false }
            FileHandle.standardOutput.write(data + Data([10]))
            if status != "ok" { log("\(scenario) #\(cycle): \(status)") }
            return status == "ok"
        }
        func selected(_ item: AXUIElement) -> Bool {
            attribute(item, "AXSelected") as Bool? == true || attribute(item, "AXValue") as Int? == 1
        }
        func navigate(_ item: AXUIElement) -> Double? {
            post("sidebar", rect(item), page: true) { hit in
                var node = hit
                for _ in 0..<6 {
                    if CFEqual(node, item) { return true }
                    guard let parent: AXUIElement = attribute(node, "AXParent") else { break }
                    node = parent
                }
                return false
            }
        }
        guard let test = row(pages[2]), let macros = row(pages[3]),
              let read = byID("read-device-keymap"), attribute(read, "AXEnabled") as Bool? == false,
              navigate(macros) != nil else { return report("macro-open", 0, "missing offline controls") }
        try await Task.sleep(for: .milliseconds(500))
        guard let slot = byID("macro-slot-2") else { return report("macro-open", 0, "missing slot 2") }
        let area = rect(slot)
        let point = CGPoint(x: area.midX, y: area.midY)
        func hitPath() -> [String] {
            var hit: AXUIElement?
            guard proc.isActive, rect(win) == bounds,
                  AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
                  var node = hit else { return [] }
            var ids: [String] = []
            for _ in 0..<12 {
                var owner: pid_t = 0
                guard AXUIElementGetPid(node, &owner) == .success, owner == pid else { return [] }
                ids.append(attribute(node, "AXIdentifier") ?? "")
                guard let parent: AXUIElement = attribute(node, "AXParent") else { break }
                node = parent
            }
            return ids
        }
        func currentSlot() -> Int? {
            guard hitPath().contains("macro-slot-2"), selected(macros),
                  let write = byID("macro-write"), attribute(write, "AXEnabled") as Bool? == false,
                  let first = byID("macro-slot-1"), let second = byID("macro-slot-2"),
                  attribute(second, "AXEnabled") as Bool? == true else { return nil }
            let one = selected(first), two = selected(second)
            return one == two ? nil : one ? 1 : 2
        }
        func safeTestPage() -> Bool {
            let path = hitPath()
            return selected(test) && path.contains(where: { $0 == "keyboard-test-board" || $0.hasPrefix("keyboard-test-code-") })
                && find(win, { (attribute($0, "AXIdentifier") as String? ?? "").hasPrefix("macro-") }) == nil
        }
        guard currentSlot() == 1 else { return report("macro-open", 0, "expected slot 1 and disabled write") }
        for cycle in 1...20 {
            guard navigate(test) != nil else { return report("macro-early", cycle, "test unavailable") }
            try await Task.sleep(for: .milliseconds(400))
            guard safeTestPage(), let start = navigate(macros) else {
                return report("macro-early", cycle, "unsafe test target or exposed macro controls")
            }
            try await Task.sleep(for: .milliseconds(80))
            guard let end = dispatchClick(point, page: false) else {
                return report("macro-early", cycle, "window lost", start)
            }
            try await Task.sleep(for: .milliseconds(400))
            guard let value = currentSlot() else {
                return report("macro-early", cycle, "unexpected target, selection or write state", start, end)
            }
            let status = value != 2 ? "missed slot 2" : end - start > 100 ? "dispatch over 100 ms" : "ok"
            if !report("macro-early", cycle, status, start, end) { complete = false }
        }
        for fast in [false, true] {
            let scenario = fast ? "macro-rapid-return" : "macro-return"
            if currentSlot() == 1 {
                guard dispatchClick(point, page: false) != nil else { return report(scenario, 0, "window lost") }
                try await Task.sleep(for: .milliseconds(400))
            }
            let target = rect(macros)
            guard currentSlot() == 2, let start = navigate(test) else { return report(scenario, 0, "slot 2 precondition failed") }
            try await Task.sleep(for: .milliseconds(fast ? 80 : 400))
            guard fast || safeTestPage(), let end = dispatchClick(CGPoint(x: target.midX, y: target.midY), page: true)
            else { return report(scenario, 0, "unsafe return or exposed macro controls", start) }
            try await Task.sleep(for: .milliseconds(500))
            let status = currentSlot() != 1 ? "slot 1 not restored" : fast && end - start > 100 ? "return over 100 ms" : "ok"
            if !report(scenario, 0, status, start, end) { complete = false }
        }
        try await stream.stopCapture()
        return complete
    }
    if rapid {
        var samples = [Double]()
        var failure = "offline layout unavailable"
        var fnDelay: Double?
        var attemptDelay: Double?
        defer {
            let result: [String: Any] = ["scenario": "rapid", "eventMs": samples,
                                        "intervalMs": zip(samples, samples.dropFirst()).map { $1 - $0 },
                                        "fnDelayMs": fnDelay as Any, "fnCheckMs": attemptDelay as Any,
                                        "status": failure.isEmpty ? "ok" : failure]
            if let data = try? JSONSerialization.data(withJSONObject: result, options: .sortedKeys) {
                FileHandle.standardOutput.write(data + Data([10]))
            }
        }
        var targets = [String: (AXUIElement, CGRect)]()
        for page in pages {
            guard let item = row(page) else { return false }
            targets[page.id] = (item, rect(item))
        }
        func selected(_ id: String) -> Bool {
            guard let item = targets[id]?.0 else { return false }
            return attribute(item, "AXSelected") as Bool? == true
        }
        func navigate(_ id: String) -> Double? {
            guard let (item, area) = targets[id] else { return nil }
            return post(id, area, page: true) { hit in
                var node = hit
                for _ in 0..<6 {
                    if CFEqual(node, item) { return true }
                    guard let parent: AXUIElement = attribute(node, "AXParent") else { break }
                    node = parent
                }
                return false
            }
        }
        guard let read = byID("read-device-keymap"), attribute(read, "AXEnabled") as Bool? == false,
              selected("keys"), let fn = layer(["Fn 1"]), byID("save-layout-file") != nil else { return false }
        let fnArea = rect(fn)
        for id in ["screen", "test", "macros", "lighting", "settings", "keys", "test", "macros", "screen", "keys"] {
            if let last = samples.last {
                try await Task.sleep(for: .milliseconds(max(0, last + 80 - now())))
            }
            failure = "missing sidebar hit: \(id)"
            guard let area = targets[id]?.1,
                  let timestamp = dispatchClick(CGPoint(x: area.midX, y: area.midY), page: true) else { return false }
            samples.append(timestamp)
        }
        try await Task.sleep(for: .milliseconds(600))
        failure = "inconsistent final page"
        guard selected("keys"), layer(["Fn 1"]) != nil, byID("save-layout-file") != nil else { return false }
        failure = "TFT not selected"
        guard navigate("screen") != nil else { return false }
        try await Task.sleep(for: .milliseconds(500))
        guard selected("screen"), byID("tft-tab") != nil, byID("save-layout-file") == nil,
              let keys = navigate("keys") else { return false }
        failure = "Fn 1 not available"
        try await Task.sleep(for: .milliseconds(75))
        let clicked = post("Fn 1", fnArea, page: false) { hit in
            var node = hit
            for _ in 0..<3 {
                if attribute(node, "AXRole") as String? == "AXButton" {
                    return name(node) == "Fn 1" && attribute(node, "AXEnabled") as Bool? == true
                }
                guard let parent: AXUIElement = attribute(node, "AXParent") else { break }
                node = parent
            }
            return false
        }
        attemptDelay = now() - keys
        guard let clicked else { return false }
        fnDelay = clicked - keys
        try await Task.sleep(for: .milliseconds(400))
        failure = "Fn 1 not selected"
        guard selected("keys"), let result = layer(["Fn 1"]), attribute(result, "AXSelected") as Bool? == true,
              byID("save-layout-file") != nil else { return false }
        failure = "Fn 1 dispatch exceeded 100 ms"
        guard let fnDelay, fnDelay <= 100 else { return false }
        failure = "sidebar cadence missed"
        guard zip(samples, samples.dropFirst()).allSatisfy({ $1 - $0 <= 100 }) else { return false }
        failure = ""
        try await stream.stopCapture()
        return true
    }
    for cycle in 1...count {
        for page in pages {
            guard try await click(page.id, row(page), page: true, cycle: cycle, verify: {
                guard let selected = row(page) else { return false }
                return attribute(selected, "AXSelected") as Bool? == true && byID(page.control) != nil
            }) else { return false }
            if page.id == "keys" {
                for labels in [["Fn 1"], ["Fn 2"], ["Fn 3"], ["主层", "Base Layer"]] {
                    guard try await click(labels[0], layer(labels), page: false, cycle: cycle, verify: {
                        guard let selected = layer(labels) else { return false }
                        return attribute(selected, "AXSelected") as Bool? == true
                    }) else { return false }
                }
            }
        }
    }
    try await stream.stopCapture()
    return complete
}

do {
    exit(try await run() ? EXIT_SUCCESS : EXIT_FAILURE)
} catch {
    log(String(describing: error))
    exit(EXIT_FAILURE)
}
