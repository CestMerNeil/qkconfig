import Foundation

// FF68 has one unnumbered 4096-byte Output and a progress report without a
// sequence number. Keep one block in flight and require both USB completions.
final class ScreenBlockExchange: @unchecked Sendable {
    struct Output: Sendable {
        let token: UUID
        let bytes: Data
    }

    private struct Pending {
        let token: UUID
        let reply: AsyncThrowingStream<Data, any Error>.Continuation
        var startedAt: UInt64?
        var outputCompleted = false
        var progress: Data?
    }

    private let lock = NSLock()
    private var pending: Pending?
    private var stopped = false

    func transfer(_ bytes: Data, timeout: Duration, submit: @Sendable (Output) -> Void) async throws -> Data {
        guard bytes.count == ScreenAsset.blockSize, timeout > .zero else {
            throw QKError("FF68 需要完整的 4096 字节素材块和正数超时")
        }
        try Task.checkCancellation()
        let output = Output(token: UUID(), bytes: bytes)
        let (stream, reply) = AsyncThrowingStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(1))
        try lock.withLock {
            guard !stopped else { throw QKError("FF68 会话已停止") }
            guard pending == nil else { throw QKError("FF68 已有素材块在传输") }
            pending = Pending(token: output.token, reply: reply)
        }

        let deadline = Task.detached {
            do { try await Task.sleep(for: timeout, clock: .continuous) }
            catch { return }
            self.fail(output, QKError("等待 FF68 Output 完成及进度回执超时"))
        }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            submit(output)
            var iterator = stream.makeAsyncIterator()
            let progress = try await iterator.next()
            try Task.checkCancellation()
            guard let progress else { throw QKError("FF68 会话在进度回执前关闭") }
            return progress
        } onCancel: {
            self.fail(output, CancellationError())
        }
    }

    // Called immediately before submission on the native device queue. The
    // kernel may deliver an older Input callback after we arm the new block.
    func beginOutput(_ output: Output, at timestamp: UInt64) -> Bool {
        lock.withLock {
            guard pending?.token == output.token, pending?.startedAt == nil else { return false }
            pending?.startedAt = timestamp
            return true
        }
    }

    func completeOutput(_ output: Output, error: QKError? = nil) {
        lock.withLock {
            guard pending?.token == output.token, pending?.startedAt != nil else { return }
            if let error { stopLocked(error) }
            else {
                pending?.outputCompleted = true
                deliverIfComplete()
            }
        }
    }

    func receiveInput(_ report: Data?, at timestamp: UInt64) {
        lock.withLock {
            guard let startedAt = pending?.startedAt, timestamp >= startedAt else { return }
            guard let report, ScreenTransfer.matchesProgress(report) else {
                stopLocked(QKError("FF68 进度报文的长度或前缀不匹配"))
                return
            }
            guard pending?.progress == nil else {
                stopLocked(QKError("同一 FF68 素材块收到重复进度报文"))
                return
            }
            pending?.progress = report
            deliverIfComplete()
        }
    }

    func stop(_ reason: QKError) { lock.withLock { stopLocked(reason) } }

    private func fail(_ output: Output, _ error: any Error) {
        lock.withLock {
            if pending?.token == output.token { stopLocked(error) }
        }
    }

    private func stopLocked(_ error: any Error) {
        stopped = true
        let request = pending
        pending = nil
        request?.reply.finish(throwing: error)
    }

    private func deliverIfComplete() {
        guard let request = pending, request.outputCompleted, let progress = request.progress else { return }
        pending = nil
        request.reply.yield(progress)
        request.reply.finish()
    }
}
