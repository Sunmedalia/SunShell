import Foundation

/// Concurrently drains a child-process pipe into a fixed-capacity tail. The
/// reader never waits on the main actor and the child cannot deadlock on a
/// full stderr pipe.
final class BoundedProcessOutputCapture: @unchecked Sendable {
    let pipe = Pipe()

    private let lock = NSLock()
    private var buffer: OutputTailBuffer
    private var parentWriterClosed = false
    private var finished = false
    private let readerFinished = DispatchSemaphore(value: 0)

    init(capacity: Int) {
        buffer = OutputTailBuffer(capacity: capacity)
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let data = handle.availableData
            if data.isEmpty {
                self.lock.lock()
                let shouldSignal = !self.finished
                self.finished = true
                self.lock.unlock()
                handle.readabilityHandler = nil
                if shouldSignal { self.readerFinished.signal() }
                return
            }
            self.lock.lock()
            self.buffer.append(data)
            self.lock.unlock()
        }
    }

    func closeParentWriter() {
        lock.lock()
        let shouldClose = !parentWriterClosed
        parentWriterClosed = true
        lock.unlock()
        if shouldClose { try? pipe.fileHandleForWriting.close() }
    }

    func finish(timeout: TimeInterval = 1) -> Data {
        closeParentWriter()
        lock.lock()
        let alreadyFinished = finished
        lock.unlock()
        if !alreadyFinished {
            _ = readerFinished.wait(timeout: .now() + timeout)
        }
        return contents
    }

    var contents: Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer.contents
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

    deinit { cancel() }
}
