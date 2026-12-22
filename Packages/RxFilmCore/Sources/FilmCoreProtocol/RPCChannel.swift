import Foundation
import Darwin

/// Each connection has one blocking reader and a serial writer. Neither
/// consumes a Swift cooperative executor while waiting for a pipe or socket.
public final class RPCChannel: Sendable {
    public let lines: AsyncStream<Data>
    private let input: FileHandle
    private let output: FileHandle
    private let queue = DispatchQueue(label: "film.core.write")
    private let stream: AsyncStream<Data>.Continuation

    public init(input: FileHandle, output: FileHandle) {
        self.input = input
        self.output = output
        let (lines, stream) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(256))
        self.lines = lines
        self.stream = stream
        _ = fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1)
        Thread.detachNewThread {
            defer { stream.finish() }
            var frame = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(input.fileDescriptor, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                if count <= 0 {
                    if !frame.isEmpty { stream.yield(frame) }
                    return
                }
                var start = 0
                for end in 0..<count where buffer[end] == 10 {
                    frame.append(contentsOf: buffer[start..<end])
                    if !frame.isEmpty {
                        guard case .enqueued = stream.yield(frame) else { return }
                        frame.removeAll(keepingCapacity: true)
                    }
                    start = end + 1
                }
                frame.append(contentsOf: buffer[start..<count])
                if frame.count > 64 * 1024 * 1024 { return }
            }
        }
    }

    public func send<T: Encodable & Sendable>(_ message: T) {
        queue.async { [output, stream] in
            guard var data = try? JSONEncoder().encode(message) else { stream.finish(); return }
            data.append(10)
            data.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let n = Darwin.write(output.fileDescriptor, bytes.baseAddress?.advanced(by: sent), bytes.count - sent)
                    if n < 0, errno == EINTR { continue }
                    // A startup failure may already be buffered on the read
                    // side even when the peer has closed its input pipe.
                    // Let the reader drain it before reporting EOF.
                    if n < 0, errno == EPIPE { return }
                    guard n > 0 else { stream.finish(); return }
                    sent += n
                }
            }
        }
    }

    public func finish() async {
        stream.finish()
        await withCheckedContinuation { done in
            queue.async { [input, output] in
                if input === output { shutdown(input.fileDescriptor, SHUT_RDWR) }
                else { try? output.close() }
                done.resume()
            }
        }
    }
}
