import Foundation

enum WorkerLines {
    typealias Replies = AsyncThrowingStream<Data, Error>

    static func records(_ file: FileHandle) -> Replies {
        Replies { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let limit = 1 << 20
                let oversized = JimakuError("ワーカーの応答が長すぎる．")
                var pending = Data()
                defer { try? file.close() }
                do {
                    // Foundation's length-based reads can wait for the rest
                    // of a buffer. A worker waits for our reply after ready.
                    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                    while true {
                        let count = Darwin.read(file.fileDescriptor, &buffer, buffer.count)
                        if count < 0 && errno == EINTR { continue }
                        guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                        if count == 0 { break }
                        pending.append(contentsOf: buffer.prefix(count))
                        while let lf = pending.firstIndex(of: 10) {
                            guard pending.distance(from: pending.startIndex, to: lf) <= limit else { throw oversized }
                            if case .terminated = continuation.yield(Data(pending[..<lf])) { return }
                            pending.removeSubrange(...lf)
                        }
                        guard pending.count <= limit else { throw oversized }
                    }
                    guard pending.isEmpty else { throw JimakuError("ワーカーの応答が途中で終了した．") }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}
