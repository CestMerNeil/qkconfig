struct USBHIDDriverBinding: Encodable {
    let userClass: String?
    let bundleIdentifier: String?
    let serverName: String?
    let codeDirectoryHash: String?
    let usbExclusiveOwner: String?
}

struct ScreenUSBEndpoints: Encodable {
    let input: USBEndpoint
    let output: USBEndpoint

    init(_ configuration: ConfigurationDescriptor) throws {
        guard let interface = configuration.interfaces.first(where: { $0.number == 2 && $0.alternate == 0 }),
              interface.endpoints.count == 2,
              let input = interface.endpoints.first(where: { $0.address == 0x84 }),
              let output = interface.endpoints.first(where: { $0.address == 0x03 }),
              [input, output].allSatisfy({ $0.attributes & 3 == 3 && $0.maxPacketSize == 64 }) else {
            throw QKError("IF2 缺少已核实的 64 字节 USB 中断端点")
        }
        self.input = input
        self.output = output
    }
}

package struct ScreenTransportObservation: Encodable {
    let descriptorFingerprint: String
    let interface: Int
    let usage: Usage
    let maxReportBytes: Sizes
    let endpoints: ScreenUSBEndpoints
    let driver: USBHIDDriverBinding
}

package struct ScreenInputObservation: Encodable {
    let descriptorFingerprint: String
    let requestedSeconds: UInt32
    let input: HIDInputCounts
}

package struct ScreenPreflightObservation: Encodable {
    let descriptorFingerprint: String
    let firmware: FirmwareHeader
    let savedPages: SavedStatusPages
    let boardHostLayout: HostLayout?
    let screenInput: HIDInputCounts
}

struct VerifiedScreenInterface {
    let interface: Interface
    let configuration: Interface
    let fingerprint: String
    let endpoints: ScreenUSBEndpoints

    fileprivate init(interface: Interface, configuration: Interface, fingerprint: String, endpoints: ScreenUSBEndpoints) {
        self.interface = interface
        self.configuration = configuration
        self.fingerprint = fingerprint
        self.endpoints = endpoints
    }
}

extension Interface {
    var isKnownScreenEndpoint: Bool {
        usb.product == USBProduct.keyboard.rawValue && usb.manufacturer == "SONiX" && usb.vendorID == 0x05ac &&
        usb.productID == 0x024f && usb.bcdDevice == StockWiredFirmware.ansi116.rawValue && transport == "USB" &&
        number == 2 && primaryUsage == Usage(page: 0xff68, usage: 0x61) &&
        registryMaxBytes == Sizes(input: 64, output: 4096, feature: 0) &&
        reportDescriptor.hex == "0668ff0961a1010962150026ff009540750881020963150026ff0096001075089102c0"
    }
}

extension HIDTransport {
    static func verifiedScreenInterface(_ interfaces: [Interface], log: (String) -> Void) throws -> VerifiedScreenInterface {
        let board = try verifiedBoardDescriptors(interfaces, log: log)
        guard let screen = interfaces.first(where: \.isKnownScreenEndpoint) else {
            throw QKError("IORegistry 中缺少已核实的 FF68/61 屏幕接口")
        }
        return try VerifiedScreenInterface(interface: screen, configuration: board.configuration, fingerprint: board.fingerprint,
                                           endpoints: ScreenUSBEndpoints(board.usb.configurationDescriptor))
    }

    package static func screenTransport(_ interfaces: [Interface], log: (String) -> Void) throws -> ScreenTransportObservation {
        let verified = try verifiedScreenInterface(interfaces, log: log)
        let screen = verified.interface
        return try ScreenTransportObservation(descriptorFingerprint: verified.fingerprint, interface: screen.number,
            usage: screen.primaryUsage, maxReportBytes: screen.registryMaxBytes, endpoints: verified.endpoints,
            driver: DeviceRegistry.usbHIDDriver(for: screen))
    }

    package static func observeScreenInput(_ interfaces: [Interface], seconds: UInt32, log: (String) -> Void) async throws
        -> ScreenInputObservation {
        guard (1...60).contains(seconds) else { throw QKError("screen watch 的观察时间须为 1 到 60 秒") }
        try Task.checkCancellation()
        let verified = try verifiedScreenInterface(interfaces, log: log)
        let port = try ScreenHIDPort(verified, access: .observe)
        defer { port.close() }
        log("RX FF68 interface=2 input armed for \(seconds) s")
        try await Task.sleep(for: .seconds(seconds), clock: .suspending)
        let counts = try await port.closeAfterObservation()
        let current = try DeviceRegistry.interfaces().filter { $0.usb.locationID == verified.interface.usb.locationID }
        guard current == interfaces else { throw QKError("观察期间屏幕接口已断开或重新枚举") }
        return ScreenInputObservation(descriptorFingerprint: verified.fingerprint, requestedSeconds: seconds, input: counts)
    }
}
