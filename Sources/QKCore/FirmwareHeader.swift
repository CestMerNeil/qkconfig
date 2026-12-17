import CryptoKit
import Foundation

package struct FirmwareHeader: Encodable {
    let vendorID: Int
    let productID: Int
    package let flashRelease: Int
    let usbRelease: Int
    let releaseMatchesUSB: Bool
    let sha256: String
    let endAccumulator: UInt32

    init(_ read: PagedRead, expected usb: USBInfo) throws {
        let bytes = Array(read.bytes)
        guard bytes.count == 64 else { throw QKError("固件标头应为 64 字节") }
        func word(_ offset: Int) -> Int { Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8) }
        vendorID = word(4)
        productID = word(6)
        flashRelease = word(8)
        guard vendorID == usb.vendorID, productID == usb.productID else {
            throw QKError("固件标头的 VID 或 PID 与已匹配设备不一致")
        }
        guard bytes[8...9].allSatisfy({ ($0 >> 4) <= 9 && ($0 & 0xf) <= 9 }) else {
            throw QKError("固件标头的版本字段不符合 BCD 编码")
        }
        usbRelease = usb.bcdDevice
        releaseMatchesUSB = flashRelease == usbRelease
        sha256 = SHA256.hash(data: read.bytes).hex
        endAccumulator = read.accumulator
    }
}
