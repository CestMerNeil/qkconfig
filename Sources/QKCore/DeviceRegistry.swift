import Foundation
import IOKit
import IOKit.hid

package struct USBInfo: Codable, Equatable, Sendable {
    let product: String
    let manufacturer: String?
    let vendorID: Int
    let productID: Int
    package let bcdDevice: Int
    let bcdUSB: Int?
    let configuration: Int?
    let maxPacketSize0: Int?
    package let locationID: UInt32
}

package struct Sizes: Encodable, Equatable, Sendable {
    let input: Int
    let output: Int
    let feature: Int
}

package struct Interface: Encodable, Equatable, Sendable {
    let registryID: UInt64
    let usbRegistryID: UInt64
    package let usb: USBInfo
    package let number: Int
    let interfaceSubclass: Int?
    let interfaceProtocol: Int?
    let transport: String
    let versionNumber: Int?
    let firmwareVersion: String?
    let primaryUsage: Usage
    let registryMaxBytes: Sizes
    package let reportDescriptor: Data

    // Registry entry IDs are host/session specific. Never export them.
    enum CodingKeys: String, CodingKey {
        case usb, number, interfaceSubclass, interfaceProtocol, transport, versionNumber,
             firmwareVersion, primaryUsage, registryMaxBytes, reportDescriptor
    }

    func sharesUSBDevice(with other: Interface) -> Bool {
        usbRegistryID == other.usbRegistryID && usb == other.usb
    }

    var stockWiredFirmware: StockWiredFirmware? {
        guard usb.product == USBProduct.keyboard.rawValue, usb.manufacturer == "SONiX",
              usb.vendorID == 0x05ac, usb.productID == 0x024f,
              transport == "USB", number == 3, primaryUsage == Usage(page: 0xff13, usage: 1),
              registryMaxBytes == Sizes(input: 64, output: 64, feature: 64),
              reportDescriptor.hex == "0613ff0901a101150026ff007508954009028102090391020a00ffb102c0" else { return nil }
        return StockWiredFirmware(rawValue: usb.bcdDevice)
    }

    // Keep the physical-sample predicate for the separate hardware probes.
    var isKnownFeatureEndpoint: Bool { stockWiredFirmware == .ansi116 }
}

package enum USBProduct: String, CaseIterable, Encodable, Sendable {
    case keyboard = "QK65V2"
    case receiver = "QK65V2 2.4G"
}

package enum DeviceRegistry {
    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func integer(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        (property(entry, key) as? NSNumber)?.intValue
    }

    // Return a retained ancestor in the IOService plane.
    private static func ancestor(_ entry: io_registry_entry_t, ofClass name: String) throws -> io_registry_entry_t {
        var current = entry
        IOObjectRetain(current)
        while IOObjectConformsTo(current, name) == 0 {
            var parent: io_registry_entry_t = 0
            let result = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            guard result == KERN_SUCCESS else { throw QKError("设备已断开或缺少 \(name) 父节点") }
            current = parent
        }
        return current
    }

    private static func read(_ entry: io_registry_entry_t) throws -> Interface {
        let iface = try ancestor(entry, ofClass: "IOUSBHostInterface")
        defer { IOObjectRelease(iface) }
        let device = try ancestor(iface, ofClass: "IOUSBHostDevice")
        defer { IOObjectRelease(device) }
        var registryID: UInt64 = 0
        var usbRegistryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &registryID) == KERN_SUCCESS,
              IORegistryEntryGetRegistryEntryID(device, &usbRegistryID) == KERN_SUCCESS,
              let number = integer(iface, "bInterfaceNumber"),
              let location = property(device, "locationID") as? NSNumber,
              let vendor = integer(device, "idVendor"), let pid = integer(device, "idProduct"),
              let release = integer(device, "bcdDevice"),
              let product = property(device, "USB Product Name") as? String,
              let transport = property(entry, "Transport") as? String,
              let page = property(entry, "PrimaryUsagePage") as? NSNumber,
              let usage = property(entry, "PrimaryUsage") as? NSNumber,
              let input = integer(entry, "MaxInputReportSize"), let output = integer(entry, "MaxOutputReportSize"),
              let feature = integer(entry, "MaxFeatureReportSize"),
              let data = property(entry, "ReportDescriptor") as? Data
        else { throw QKError("无法读取完整的 QK65V2 设备登记信息") }
        let usb = USBInfo(product: product, manufacturer: property(device, "USB Vendor Name") as? String,
            vendorID: vendor, productID: pid, bcdDevice: release, bcdUSB: integer(device, "bcdUSB"),
            configuration: integer(device, "kUSBCurrentConfiguration"), maxPacketSize0: integer(device, "bMaxPacketSize0"),
            locationID: location.uint32Value)
        let firmware = property(entry, "FirmwareVersion")
        return Interface(registryID: registryID, usbRegistryID: usbRegistryID, usb: usb, number: number,
            interfaceSubclass: integer(iface, "bInterfaceSubClass"), interfaceProtocol: integer(iface, "bInterfaceProtocol"),
            transport: transport, versionNumber: integer(entry, "VersionNumber"),
            firmwareVersion: (firmware as? String) ?? (firmware as? NSNumber)?.stringValue,
            primaryUsage: Usage(page: page.uint32Value, usage: usage.uint32Value),
            registryMaxBytes: Sizes(input: input, output: output, feature: feature), reportDescriptor: data)
    }

    static func matchingUSBInterfaces(_ product: USBProduct) -> CFDictionary {
        [
            kIOProviderClassKey: "IOHIDDevice",
            kIOPropertyMatchKey: ["VendorID": 0x05ac, "ProductID": 0x024f, "Product": product.rawValue, "Transport": "USB"] as [String: Any]
        ] as CFDictionary
    }

    package static func interfaces(_ product: USBProduct = .keyboard) throws -> [Interface] {
        try enumerate(product, allowIncomplete: false)
    }

    static func observedInterfaces(_ product: USBProduct) throws -> [Interface] {
        try enumerate(product, allowIncomplete: true)
    }

    static func sonixRecoveryCandidates() throws -> [USBRecoveryInventory.Candidate] {
        typealias Candidate = USBRecoveryInventory.Candidate
        let match = [kIOProviderClassKey: "IOUSBHostDevice", kIOPropertyMatchKey: [
            "idVendor": Candidate.recoveryVendorID, "idProduct": Candidate.recoveryProductID
        ]] as CFDictionary
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator)
        guard result == KERN_SUCCESS else { throw ioFailure("枚举 SONiX 恢复候选设备", result) }
        defer { IOObjectRelease(iterator) }

        var candidates: [Candidate] = []
        while true {
            let device = IOIteratorNext(iterator)
            guard device != 0 else { return candidates }
            defer { IOObjectRelease(device) }
            guard let vendorID = integer(device, "idVendor"), let productID = integer(device, "idProduct"),
                  let location = property(device, "locationID") as? NSNumber else { continue }
            let release = integer(device, "bcdDevice")
            guard let candidate = Candidate(vendorID: vendorID, productID: productID,
                                            locationID: location.uint32Value, bcdDevice: release) else { continue }
            candidates.append(candidate)
        }
    }

    package static func groupsByLocation(_ interfaces: [Interface], location: UInt32? = nil) -> [[Interface]] {
        let groups = Dictionary(grouping: interfaces, by: \.usb.locationID)
        return groups.keys.sorted().filter { location == nil || $0 == location }.compactMap { groups[$0] }
    }

    private static func enumerate(_ product: USBProduct, allowIncomplete: Bool) throws -> [Interface] {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matchingUSBInterfaces(product), &iterator)
        guard result == KERN_SUCCESS else { throw QKError("无法枚举 IORegistry (\(result))") }
        defer { IOObjectRelease(iterator) }
        var found: [Interface] = []
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 { break }
            defer { IOObjectRelease(entry) }
            do {
                let item = try read(entry)
                guard item.usb.product == product.rawValue, item.usb.vendorID == 0x05ac,
                      item.usb.productID == 0x024f, item.transport == "USB" else {
                    throw QKError("HID 节点与其 USB 设备身份不同")
                }
                found.append(item)
            } catch {
                // A notification can race a HID service or its USB parent being removed.
                if !allowIncomplete { throw error }
            }
        }
        return found.sorted { ($0.usb.locationID, $0.number) < ($1.usb.locationID, $1.number) }
    }

    package static func select(_ interfaces: [Interface], location: UInt32?) throws -> [Interface] {
        let matches = interfaces.filter { location == nil || $0.usb.locationID == location }
        guard !matches.isEmpty else { throw QKError("指定范围内没有 USB QK65V2") }
        guard Set(matches.map(\.usb.locationID)).count == 1 else {
            throw QKError("找到多把 QK65V2，请用 --location 选择 devices 列出的端口")
        }
        return matches
    }

    package static func battery(_ interfaces: [Interface]) throws -> BatteryObservation {
        var readings: [Int] = []
        for item in interfaces {
            let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(item.registryID))
            guard entry != 0 else { throw QKError("读取电量属性时设备已断开") }
            defer { IOObjectRelease(entry) }
            let current = try read(entry)
            guard current.sharesUSBDevice(with: item), current.number == item.number else { throw QKError("电量属性的设备已改变") }
            if let raw = property(entry, "BatteryPercent") {
                guard let value = BatteryObservation.integerValue(raw) else { throw QKError("BatteryPercent 类型或精度异常") }
                readings.append(value)
            }
        }
        return BatteryObservation(observed: readings, interfaces: interfaces.map(\.number))
    }

    // Snapshot only attributes already published by macOS for the matching Bluetooth services.
    static func bluetoothRegistrations() throws -> [BluetoothHIDRegistration] {
        var registrations: [(registryID: UInt64, registration: BluetoothHIDRegistration)] = []
        for transport in [kIOHIDTransportBluetoothValue, kIOHIDTransportBluetoothLowEnergyValue] {
            let match: [String: Any] = [kIOProviderClassKey: "IOHIDDevice",
                kIOPropertyMatchKey: ["Transport": transport]]
            var iterator: io_iterator_t = 0
            let result = IOServiceGetMatchingServices(kIOMainPortDefault, match as CFDictionary, &iterator)
            guard result == KERN_SUCCESS else { throw ioFailure("枚举本机蓝牙 HID 服务", result) }
            defer { IOObjectRelease(iterator) }
            while true {
                let service = IOIteratorNext(iterator)
                if service == 0 { break }
                defer { IOObjectRelease(service) }
                guard let name = property(service, "Product") as? String, let model = BluetoothModelName(name) else { continue }
                let usage = property(service, "PrimaryUsage") as? NSNumber
                let page = property(service, "PrimaryUsagePage") as? NSNumber
                let primaryUsage = page.flatMap { page in usage.map { Usage(page: page.uint32Value, usage: $0.uint32Value) } }
                var registryID: UInt64 = 0
                IORegistryEntryGetRegistryEntryID(service, &registryID)
                let reportDescriptor = property(service, kIOHIDReportDescriptorKey) as? Data
                let identity = BluetoothHIDIdentity(vendorIDSource: property(service, kIOHIDVendorIDSourceKey),
                    vendorID: property(service, kIOHIDVendorIDKey), productID: property(service, kIOHIDProductIDKey),
                    versionNumber: property(service, kIOHIDVersionNumberKey), reportDescriptor: reportDescriptor)
                let observation = BluetoothHIDService(transport: transport, model: model, primaryUsage: primaryUsage,
                    batteryProperty: property(service, "BatteryPercent"), reportDescriptor: reportDescriptor,
                    registeredIdentity: identity)
                let address = BluetoothPeerAddress(property(service, "DeviceAddress") as? String)
                registrations.append((registryID, BluetoothHIDRegistration(service: observation, address: address)))
            }
        }
        return registrations.sorted { $0.registryID < $1.registryID }.map(\.registration)
    }

    static func featureDevice(_ selected: Interface) throws -> IOHIDDevice {
        guard let firmware = selected.stockWiredFirmware else { throw QKError("这组型号、USB 版本与 Feature 描述符尚未核实") }
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(selected.registryID))
        guard entry != 0 else { throw QKError("设备已断开") }
        defer { IOObjectRelease(entry) }
        let current = try read(entry)
        guard current.stockWiredFirmware == firmware, current.sharesUSBDevice(with: selected),
              let device = IOHIDDeviceCreate(kCFAllocatorDefault, entry) else {
            throw QKError("配置接口已改变或无法创建 HID 客户端")
        }
        return device
    }

    static func receiverInputDevice(_ selected: Interface) throws -> IOHIDDevice {
        guard selected.knownReceiverInputLength != nil else { throw QKError("接收器厂商输入接口尚未核实") }
        return try receiverHIDDevice(selected)
    }

    static func receiverLinkDevice(_ selected: Interface) throws -> IOHIDDevice {
        guard selected.isKnownReceiverLinkInterface else { throw QKError("接收器链路通知所属的接口尚未核实") }
        return try receiverHIDDevice(selected)
    }

    private static func receiverHIDDevice(_ selected: Interface) throws -> IOHIDDevice {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(selected.registryID))
        guard entry != 0 else { throw QKError("接收器已断开") }
        defer { IOObjectRelease(entry) }
        guard try read(entry) == selected, let device = IOHIDDeviceCreate(kCFAllocatorDefault, entry) else {
            throw QKError("接收器接口已改变或无法创建 HID 客户端")
        }
        return device
    }

    static func screenDevice(_ selected: Interface) throws -> IOHIDDevice {
        guard selected.isKnownScreenEndpoint else { throw QKError("屏幕厂商接口尚未核实") }
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(selected.registryID))
        guard entry != 0 else { throw QKError("屏幕接口已断开") }
        defer { IOObjectRelease(entry) }
        guard try read(entry) == selected, let device = IOHIDDeviceCreate(kCFAllocatorDefault, entry) else {
            throw QKError("屏幕接口已改变或无法创建 HID 客户端")
        }
        return device
    }

    static func usbHIDDriver(for selected: Interface) throws -> USBHIDDriverBinding {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(selected.registryID))
        guard entry != 0 else { throw QKError("读取 USB HID 驱动属性时设备已断开") }
        defer { IOObjectRelease(entry) }
        let current = try read(entry)
        guard current.sharesUSBDevice(with: selected), current.number == selected.number,
              current.reportDescriptor == selected.reportDescriptor,
              current.registryMaxBytes == selected.registryMaxBytes, current.primaryUsage == selected.primaryUsage else {
            throw QKError("读取 USB HID 驱动属性时接口已改变")
        }
        let provider = try ancestor(entry, ofClass: "IOUSBHostInterface")
        defer { IOObjectRelease(provider) }
        let personality = property(entry, "IOMatchedPersonality") as? [String: Any]
        return USBHIDDriverBinding(
            userClass: property(entry, "IOUserClass") as? String,
            bundleIdentifier: property(entry, "CFBundleIdentifier") as? String,
            serverName: property(entry, "IOUserServerName") as? String,
            codeDirectoryHash: personality?["IOUserServerCDHash"] as? String,
            usbExclusiveOwner: property(provider, "UsbExclusiveOwner") as? String)
    }

    // Return a retained USB device to the caller. Recheck the actual ancestor on each open.
    static func usbService(for selected: Interface) throws -> io_service_t {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(selected.registryID))
        guard entry != 0 else { throw QKError("设备已断开") }
        defer { IOObjectRelease(entry) }
        let current = try read(entry)
        guard current.sharesUSBDevice(with: selected), current.number == selected.number else { throw QKError("USB 设备已改变") }
        return try ancestor(entry, ofClass: "IOUSBHostDevice")
    }
}
