import Foundation
import IOKit
import IOKit.usb

package struct DeviceDescriptor: Encodable {
    let hex: String
    let bcdUSB: Int
    let vendorID: Int
    let productID: Int
    let bcdDevice: Int
    let maxPacketSize0: Int
    let configurations: Int

    init(_ data: Data, expected usb: USBInfo) throws {
        let bytes = Array(data)
        guard bytes.count == 18, bytes[0] == 18, bytes[1] == 1 else { throw QKError("无效的 USB Device Descriptor") }
        func word(_ offset: Int) -> Int { Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8) }
        hex = data.hex
        bcdUSB = word(2)
        vendorID = word(8)
        productID = word(10)
        bcdDevice = word(12)
        maxPacketSize0 = Int(bytes[7])
        configurations = Int(bytes[17])
        guard vendorID == usb.vendorID, productID == usb.productID, bcdDevice == usb.bcdDevice else {
            throw QKError("USB 控制读的 VID、PID 或 bcdDevice 与已匹配设备不一致")
        }
    }
}

package struct LiveInfo: Encodable {
    let registry: USBInfo
    let standardDeviceDescriptor: DeviceDescriptor
    let configurationDescriptor: ConfigurationDescriptor
    let productString: USBProductString?
}

struct USBProductString: Encodable {
    let index: UInt8
    let languageID: UInt16
    let supportedLanguageIDs: [UInt16]
    let value: String
    let hex: String

    static func descriptorLength(_ header: Data) throws -> Int {
        let bytes = Array(header)
        guard bytes.count >= 2, bytes[1] == 3, bytes[0] >= 4, bytes[0].isMultiple(of: 2) else {
            throw QKError("无效的 USB 字符串描述符头")
        }
        return Int(bytes[0])
    }

    static func languageIDs(_ data: Data) throws -> [UInt16] {
        guard try descriptorLength(data) == data.count else { throw QKError("USB 语言描述符长度不符") }
        let bytes = Array(data)
        let languages = stride(from: 2, to: bytes.count, by: 2).map { offset in
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }
        guard languages.allSatisfy({ $0 != 0 }) else { throw QKError("USB 语言描述符含有保留的语言 ID") }
        return languages
    }

    init(_ data: Data, index: UInt8, languageID: UInt16, languages: [UInt16], expected: String) throws {
        guard index != 0, languages.contains(languageID),
              try Self.descriptorLength(data) == data.count,
              let value = String(data: Data(data.dropFirst(2)), encoding: .utf16LittleEndian),
              value == expected else {
            throw QKError("USB 产品字符串与已匹配设备不一致")
        }
        self.index = index
        self.languageID = languageID
        self.supportedLanguageIDs = languages
        self.value = value
        self.hex = data.hex
    }
}

struct USBEndpoint: Encodable {
    let address: Int
    let attributes: Int
    let maxPacketSize: Int
    let interval: Int
}

struct USBAlternate: Encodable {
    let number: Int
    let alternate: Int
    let declaredEndpoints: Int
    var reportDescriptorLength: Int?
    var endpoints: [USBEndpoint] = []
}

struct ConfigurationDescriptor: Encodable {
    let hex: String
    let value: Int
    let interfaces: [USBAlternate]

    static func totalLength(_ bytes: [UInt8]) throws -> Int {
        guard bytes.count >= 9, bytes[0] == 9, bytes[1] == 2 else { throw QKError("无效的 USB 配置描述符头") }
        let length = Int(bytes[2]) | (Int(bytes[3]) << 8)
        guard length >= 9 else { throw QKError("无效的 wTotalLength") }
        return length
    }
    init(_ data: Data) throws {
        let bytes = Array(data)
        guard try Self.totalLength(bytes) == bytes.count else { throw QKError("USB 配置描述符长度不符") }
        value = Int(bytes[5])
        hex = data.hex
        var interfaces: [USBAlternate] = []
        var i = 9
        var interfaceClass: UInt8?
        while i < bytes.count {
            let n = Int(bytes[i])
            guard n >= 2, n <= bytes.count - i else { throw QKError("USB 子描述符截断") }
            switch bytes[i + 1] {
            case 4:
                guard n >= 9 else { throw QKError("USB 接口描述符截断") }
                interfaceClass = bytes[i + 5]
                interfaces.append(USBAlternate(number: Int(bytes[i + 2]), alternate: Int(bytes[i + 3]),
                                               declaredEndpoints: Int(bytes[i + 4])))
            case 5:
                guard n >= 7, !interfaces.isEmpty else { throw QKError("USB 端点描述符无效") }
                interfaces[interfaces.count - 1].endpoints.append(USBEndpoint(address: Int(bytes[i + 2]),
                    attributes: Int(bytes[i + 3]), maxPacketSize: Int(bytes[i + 4]) | (Int(bytes[i + 5]) << 8),
                    interval: Int(bytes[i + 6])))
            case 0x21 where interfaceClass == 3:
                guard n >= 6, n >= 6 + 3 * Int(bytes[i + 5]) else { throw QKError("HID 类描述符截断") }
                for j in 0..<Int(bytes[i + 5]) {
                    let offset = i + 6 + 3 * j
                    if bytes[offset] == 0x22 {
                        interfaces[interfaces.count - 1].reportDescriptorLength =
                            Int(bytes[offset + 1]) | (Int(bytes[offset + 2]) << 8)
                    }
                }
            default: break
            }
            i += n
        }
        guard Set(interfaces.map(\.number)).count == Int(bytes[4]),
              interfaces.allSatisfy({ $0.declaredEndpoints == $0.endpoints.count }) else {
            throw QKError("USB 配置中的接口数或端点数不符")
        }
        self.interfaces = interfaces
    }
}

// Fixed USB standard IN requests on endpoint zero. DeviceRequestTO permits these
// without claiming an interface, changing the configuration, or detaching its driver.
package enum USBTransport {
    private typealias DeviceAPI = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface182>?>

    // IOUSBLib and IOCFPlugIn export these constants as C macros unavailable to Swift.
    private static func uuid(_ literal: String) -> CFUUID {
        CFUUIDCreateFromString(nil, literal as CFString)
    }

    private enum Kind {
        case device, configuration(Int), hidReport
        case string(index: UInt8, language: UInt16, length: Int)
    }

    private static func readDescriptor(_ selected: Interface, kind: Kind, log: (String) -> Void) throws -> Data {
        let service = try DeviceRegistry.usbService(for: selected)
        defer { IOObjectRelease(service) }
        var plugin: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let create = IOCreatePlugInInterfaceForService(service,
            uuid("9DC7B780-9EC0-11D4-A54F-000A27052861"), uuid("C244E858-109C-11D4-91D4-0050E4C6426F"), &plugin, &score)
        guard create == KERN_SUCCESS, let plugin, let table = plugin.pointee else {
            throw ioFailure("创建 USB 用户态接口", create)
        }
        defer { IODestroyPlugInInterface(plugin) }
        var pointer: UnsafeMutableRawPointer?
        let query = table.pointee.QueryInterface(plugin,
            CFUUIDGetUUIDBytes(uuid("152FC496-4891-11D5-9D52-000A27801E86")), &pointer)
        guard query == 0, let pointer else { throw QKError("USB DeviceInterface182 不可用 (\(query))") }
        let api: DeviceAPI = pointer.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface182>?.self)
        guard let methods = api.pointee?.pointee else { throw QKError("USB 接口为空") }
        defer { _ = methods.Release(api) }
        var request = IOUSBDevRequestTO()
        request.bmRequestType = 0x80
        request.bRequest = 6
        let length: Int
        switch kind {
        case .device:
            request.wValue = 0x0100
            length = 18
        case .configuration(let size):
            request.wValue = 0x0200
            length = size
        case .hidReport:
            guard let index = UInt16(exactly: selected.number) else { throw QKError("USB 接口号无效") }
            request.bmRequestType = 0x81
            request.wValue = 0x2200
            request.wIndex = index
            length = selected.reportDescriptor.count
        case .string(let index, let language, let size):
            request.wValue = 0x0300 | UInt16(index)
            request.wIndex = language
            length = size
        }
        guard let count = UInt16(exactly: length), count > 0 else { throw QKError("描述符长度无效") }
        request.wLength = count
        request.noDataTimeout = 500
        request.completionTimeout = 1000
        log(String(format: "TX GET_DESCRIPTOR bmRequestType=%02x wValue=%04x wIndex=%d len=%d",
                   request.bmRequestType, request.wValue, request.wIndex, count))
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            request.pData = buffer.baseAddress
            return methods.DeviceRequestTO(api, &request)
        }
        guard status == kIOReturnSuccess else { throw ioFailure("USB GET_DESCRIPTOR", status) }
        guard request.wLenDone == count else { throw QKError("描述符返回 \(request.wLenDone) 字节，预期 \(count)") }
        log("RX descriptor len=\(data.count) hex=\(data.hex)")
        return data
    }

    package static func info(_ selected: Interface, includeProductString: Bool = false,
                             log: (String) -> Void) throws -> LiveInfo {
        let data = try readDescriptor(selected, kind: .device, log: log)
        let descriptor = try DeviceDescriptor(data, expected: selected.usb)
        let header = try readDescriptor(selected, kind: .configuration(9), log: log)
        let total = try ConfigurationDescriptor.totalLength(Array(header))
        let full = try readDescriptor(selected, kind: .configuration(total), log: log)
        guard full.prefix(9) == header else { throw QKError("USB 配置在两次读取之间已改变") }
        let index = data[15]
        let product = includeProductString && index != 0
            ? try readProductString(selected, index: index, log: log)
            : nil
        return try LiveInfo(registry: selected.usb, standardDeviceDescriptor: descriptor,
                            configurationDescriptor: ConfigurationDescriptor(full), productString: product)
    }

    private static func readProductString(_ selected: Interface, index: UInt8,
                                          log: (String) -> Void) throws -> USBProductString {
        func readString(index: UInt8, language: UInt16) throws -> Data {
            let header = try readDescriptor(selected, kind: .string(index: index, language: language, length: 2), log: log)
            let length = try USBProductString.descriptorLength(header)
            let data = try readDescriptor(selected, kind: .string(index: index, language: language, length: length), log: log)
            guard data.prefix(2) == header else { throw QKError("USB 字符串在两次读取之间已改变") }
            return data
        }
        let languages = try USBProductString.languageIDs(readString(index: 0, language: 0))
        let language: UInt16 = languages.contains(0x0409) ? 0x0409 : languages[0]
        return try USBProductString(readString(index: index, language: language), index: index,
                                    languageID: language, languages: languages, expected: selected.usb.product)
    }

    package static func reportDescriptor(_ selected: Interface, log: (String) -> Void) throws -> Data {
        let data = try readDescriptor(selected, kind: .hidReport, log: log)
        guard data == selected.reportDescriptor else { throw QKError("接口 \(selected.number) 的控制读和 IORegistry 描述符不同") }
        return data
    }
}
