import Foundation

struct FF13WriteReport: Encodable, Equatable, Sendable {
    let reportID: Int
    let bytes: Data
    let expectedAck: Data?

    static func control(_ command: UInt8, selector: UInt8 = 0, pages: UInt16 = 0, sum: UInt32 = 0) -> Self {
        var request = Data(count: 64)
        request[0] = 4
        request[1] = command
        request[2] = selector
        request[8] = UInt8(truncatingIfNeeded: pages)
        request[9] = UInt8(pages >> 8)
        var ack = request
        ack[3] = 1
        for index in 0..<4 { ack[4 + index] = UInt8(truncatingIfNeeded: sum >> (8 * index)) }
        return Self(reportID: 4, bytes: request, expectedAck: ack)
    }

    static func page(_ bytes: Data) -> Self {
        Self(reportID: 0, bytes: bytes, expectedAck: nil)
    }

    static func pagedWrite(_ payload: Data, command: UInt8, selection: UInt8) -> [Self] {
        let pages = stride(from: 0, to: payload.count, by: 64).map { offset in
            page(Data(payload.dropFirst(offset).prefix(64)))
        }
        return [control(0x18), control(command, selector: selection, pages: UInt16(pages.count))] + pages +
            [control(0x02, sum: PagedRead.byteSum(payload))]
    }

    static func readbackAfterEraseAndWrite(_ payload: Data) -> Data {
        payload + Data(repeating: 0xff, count: 64)
    }

    static func matchesErasedPagePrefix(_ observed: Data, of written: Data, writableBytes: Int) -> Bool {
        stride(from: 0, through: writableBytes, by: 64).contains { length in
            observed.prefix(length) == written.prefix(length) && observed.dropFirst(length).allSatisfy { $0 == 0xff }
        }
    }

    func prepareLighting(send: (Data, Int) async throws -> Void, get: (Int) async throws -> Data) async throws {
        guard self == .control(0x18), let expectedAck else { throw QKError("灯带准备命令无效") }
        try await Task.sleep(for: .milliseconds(8))
        for _ in 0..<2 {
            try Task.checkCancellation()
            try await send(bytes, reportID)
            try await Task.sleep(for: .milliseconds(8))
            if try await get(reportID) == expectedAck { return }
        }
        throw QKError("灯带写入准备失败（0418 两次回执均不匹配），未发送擦除命令。请重新读取键盘")
    }

    func exchange(pageDelay: Duration = .milliseconds(30),
                  send: (Data, Int) async throws -> Void, get: (Int) async throws -> Data) async throws {
        try await Task.sleep(for: .milliseconds(8))
        try await send(bytes, reportID)
        if let expectedAck {
            try await Task.sleep(for: .milliseconds(8))
            guard try await get(reportID) == expectedAck else {
                throw QKError("FF13 事务 \(bytes.prefix(2).hex) 的完整 ACK 或累计和不匹配")
            }
        } else if pageDelay > .zero {
            try await Task.sleep(for: pageDelay)
        }
    }
}
