import Foundation

enum BoundedPipeCaptureMode: Sendable {
    case complete(maximumBytes: Int)
    case tail(capacity: Int)
}

/// Internal process-pipe collector used by SFTP. It begins draining as soon as
/// it is created, so waiting for process termination can never fill a pipe and
/// deadlock the operation.
final class BoundedPipeCapture: @unchecked Sendable {
    let pipe = Pipe()

    private let mode: BoundedPipeCaptureMode
    private let onLimitExceeded: @Sendable () -> Void
    private let lock = NSLock()
    private var completeData = Data()
    private var tail: CoreByteTail?
    private var exceededLimit = false
    private var parentWriterClosed = false
    private var finished = false
    private let readerFinished = DispatchSemaphore(value: 0)

    init(
        mode: BoundedPipeCaptureMode,
        onLimitExceeded: @escaping @Sendable () -> Void = {}
    ) {
        self.mode = mode
        self.onLimitExceeded = onLimitExceeded
        if case .tail(let capacity) = mode {
            tail = CoreByteTail(capacity: capacity)
        }
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let incoming = handle.availableData
            if incoming.isEmpty {
                self.markFinished(handle: handle)
                return
            }
            let reachedLimit = self.append(incoming)
            if reachedLimit { self.onLimitExceeded() }
        }
    }

    func closeParentWriter() {
        lock.lock()
        let shouldClose = !parentWriterClosed
        parentWriterClosed = true
        lock.unlock()
        if shouldClose { try? pipe.fileHandleForWriting.close() }
    }

    func finish(timeout: TimeInterval = 1) -> (data: Data, exceededLimit: Bool) {
        closeParentWriter()
        lock.lock()
        let alreadyFinished = finished
        lock.unlock()
        if !alreadyFinished {
            _ = readerFinished.wait(timeout: .now() + timeout)
        }
        lock.lock()
        defer { lock.unlock() }
        let data: Data
        switch mode {
        case .complete:
            data = completeData
        case .tail:
            data = tail?.contents ?? Data()
        }
        return (data, exceededLimit)
    }

    func cancel() {
        closeParentWriter()
        pipe.fileHandleForReading.readabilityHandler = nil
        try? pipe.fileHandleForReading.close()
        lock.lock()
        let shouldSignal = !finished
        finished = true
        lock.unlock()
        if shouldSignal { readerFinished.signal() }
    }

    private func append(_ incoming: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        switch mode {
        case .tail:
            tail?.append(incoming)
            return false
        case .complete(let maximumBytes):
            guard !exceededLimit else { return false }
            let remaining = max(0, maximumBytes - completeData.count)
            if incoming.count <= remaining {
                completeData.append(incoming)
                return false
            }
            completeData.append(incoming.prefix(remaining))
            exceededLimit = true
            return true
        }
    }

    private func markFinished(handle: FileHandle) {
        lock.lock()
        let shouldSignal = !finished
        finished = true
        lock.unlock()
        handle.readabilityHandler = nil
        if shouldSignal { readerFinished.signal() }
    }

    deinit { cancel() }
}

private struct CoreByteTail {
    private var storage: [UInt8]
    private var head = 0
    private(set) var count = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        storage = [UInt8](repeating: 0, count: self.capacity)
    }

    mutating func append(_ data: Data) {
        data.withUnsafeBytes { raw in append(raw) }
    }

    var contents: Data {
        guard count > 0 else { return Data() }
        var result = Data(count: count)
        result.withUnsafeMutableBytes { destination in
            storage.withUnsafeBufferPointer { source in
                guard let sourceBase = source.baseAddress,
                      let destinationBase = destination.baseAddress else { return }
                let firstChunk = min(count, capacity - head)
                destinationBase.copyMemory(
                    from: sourceBase + head,
                    byteCount: firstChunk
                )
                if firstChunk < count {
                    (destinationBase + firstChunk).copyMemory(
                        from: sourceBase,
                        byteCount: count - firstChunk
                    )
                }
            }
        }
        return result
    }

    private mutating func append(_ raw: UnsafeRawBufferPointer) {
        guard raw.count > 0,
              var source = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            return
        }
        var length = raw.count
        if length >= capacity {
            source += length - capacity
            length = capacity
            head = 0
            count = 0
        }
        let overflow = count + length - capacity
        if overflow > 0 {
            head = (head + overflow) % capacity
            count -= overflow
        }
        let writeIndex = (head + count) % capacity
        storage.withUnsafeMutableBufferPointer { destination in
            guard let destinationBase = destination.baseAddress else { return }
            let firstChunk = min(length, capacity - writeIndex)
            (destinationBase + writeIndex).update(
                from: source,
                count: firstChunk
            )
            if firstChunk < length {
                destinationBase.update(
                    from: source + firstChunk,
                    count: length - firstChunk
                )
            }
        }
        count += length
    }
}
