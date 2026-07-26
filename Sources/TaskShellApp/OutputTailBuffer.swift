import Foundation

/// Fixed-capacity byte ring for terminal output tails.
///
/// The previous `Data`-based tails cost one allocation per PTY chunk plus a
/// periodic full-buffer re-slice (or an O(n) `removeFirst`) on the main
/// thread. The ring preallocates once; appends are bounded memcpys and reads
/// materialize `Data` only when a consumer actually asks for the tail.
struct OutputTailBuffer {
    private var storage: [UInt8]
    private var head = 0
    private(set) var count = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        storage = [UInt8](repeating: 0, count: self.capacity)
    }

    var isEmpty: Bool { count == 0 }

    mutating func append(_ data: Data) {
        data.withUnsafeBytes { raw in appendRaw(raw) }
    }

    mutating func append(_ slice: ArraySlice<UInt8>) {
        slice.withUnsafeBufferPointer { buffer in
            appendRaw(UnsafeRawBufferPointer(buffer))
        }
    }

    mutating func removeAll() {
        head = 0
        count = 0
    }

    /// The most recent `maxBytes` bytes, oldest first.
    func suffix(_ maxBytes: Int) -> Data {
        let length = min(max(maxBytes, 0), count)
        guard length > 0 else { return Data() }
        var result = Data(count: length)
        let start = (head + count - length) % capacity
        result.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            storage.withUnsafeBufferPointer { source in
                guard let sourceBase = source.baseAddress,
                      let destinationBase = destination.baseAddress else { return }
                let firstChunk = min(length, capacity - start)
                destinationBase.copyMemory(from: sourceBase + start, byteCount: firstChunk)
                if firstChunk < length {
                    (destinationBase + firstChunk).copyMemory(
                        from: sourceBase, byteCount: length - firstChunk
                    )
                }
            }
        }
        return result
    }

    var contents: Data { suffix(count) }

    private mutating func appendRaw(_ raw: UnsafeRawBufferPointer) {
        guard raw.count > 0, var sourceBase = raw.baseAddress.map({
            $0.assumingMemoryBound(to: UInt8.self)
        }) else { return }
        var length = raw.count
        if length >= capacity {
            sourceBase += length - capacity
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
            (destinationBase + writeIndex).update(from: sourceBase, count: firstChunk)
            if firstChunk < length {
                destinationBase.update(from: sourceBase + firstChunk, count: length - firstChunk)
            }
        }
        count += length
    }
}
