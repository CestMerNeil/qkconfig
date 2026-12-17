import Foundation
import Testing
@testable import QKCore

private func decodeHex(_ text: String) -> Data {
    let chars = Array(text.utf8)
    return Data(stride(from: 0, to: chars.count, by: 2).map {
        UInt8(String(decoding: chars[$0..<$0 + 2], as: UTF8.self), radix: 16)!
    })
}

@Test func vendorReports() throws {
    let lcd = try Descriptor(decodeHex("0668ff0961a1010962150026ff009540750881020963150026ff0096001075089102c0"))
    #expect(lcd.collections == [Usage(page: 0xff68, usage: 0x61)])
    #expect(lcd.reports.map(\.byteLength) == [64, 4096])
    #expect(lcd.reports[1].fields[0].count == 4096)
    let control = try Descriptor(decodeHex("0613ff0901a101150026ff007508954009028102090391020a00ffb102c0"))
    #expect(control.reports.map(\.kind) == [.input, .output, .feature])
    #expect(control.reports.allSatisfy { $0.id == nil && $0.byteLength == 64 })
    #expect(control.reports[2].fields[0].usages == [Usage(page: 0xff13, usage: 0xff00)])
}

@Test func numberedReportsAndPadding() throws {
    let desc = try Descriptor(decodeHex("05010980a101850205011981298315002501950375018102950175058101c0"))
    let report = try #require(desc.reports.first)
    #expect(report.id == 2 && report.byteLength == 2)
    #expect(report.fields.map(\.bitOffset) == [0, 3])
    #expect(report.fields[0].usageMinimum == Usage(page: 1, usage: 0x81))
    #expect(report.fields[1].flags == 1)
    #expect(report.fields[1].usageMinimum == nil)
}

@Test func globalStateAndLongItems() throws {
    let desc = try Descriptor(decodeHex("05010902a10175089501a475018102b4fe02abfffe1581257f09308106c0"))
    let fields = desc.reports[0].fields
    #expect(fields.map(\.bitSize) == [1, 8])
    #expect(fields[1].logicalMinimum == -127 && fields[1].logicalMaximum == 127)
    #expect(desc.reports[0].byteLength == 2)
}

@Test(arguments: ["", "75", "fe03aaff", "b4", "c0", "8500", "05010901a101750895018102",
                  "05010901a10177ffffffff97ffffffff8102c0"])
func malformedDescriptor(hex: String) {
    #expect(throws: QKError.self) { try Descriptor(decodeHex(hex)) }
}
