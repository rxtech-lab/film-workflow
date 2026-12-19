import Foundation

nonisolated struct RTMPDestination: Sendable {
    let url: String
    let tls: Bool
    let host: String
    let port: UInt16
    let app: String
    let key: String

    init(url: String, key: String) throws {
        let disallowed = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
        guard let parts = URLComponents(string: url, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), ["rtmps", "rtmp"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              host.rangeOfCharacter(from: disallowed) == nil,
              parts.path.rangeOfCharacter(from: .controlCharacters) == nil,
              parts.query == nil, parts.fragment == nil,
              let port = UInt16(exactly: parts.port ?? (scheme == "rtmps" ? 443 : 1935)), port != 0,
              url.utf8.count < 2048, !url.contains(where: \.isWhitespace),
              !parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else {
            throw BroadcastOutputError("Enter an RTMPS or RTMP server and application path. Enter credentials separately.")
        }
        guard !key.isEmpty, key.utf8.count <= 4096, key.rangeOfCharacter(from: disallowed) == nil else {
            throw BroadcastOutputError("Enter the stream key for this destination.")
        }
        self.url = url.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        tls = scheme == "rtmps"
        self.host = host
        self.port = port
        app = parts.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.key = key
    }
}

nonisolated extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func append24(_ value: Int) {
        append(UInt8(truncatingIfNeeded: value >> 16))
        appendBE(UInt16(truncatingIfNeeded: value))
    }

    func integer(at offset: Int, count: Int) -> Int {
        self[(startIndex + offset)..<(startIndex + offset + count)].reduce(0) { ($0 << 8) | Int($1) }
    }
}

/// The publish path uses AMF0. All outgoing strings have bounded UTF-8 lengths.
nonisolated enum AMF0 {
    case string(String), number(Double), bool(Bool), null, object([String: AMF0])
    enum PublishStatus { case started, stopped, rejected }

    static func encode(_ values: [AMF0]) -> Data {
        var data = Data()
        for value in values {
            switch value {
            case .string(let text):
                data.append(2)
                data.appendBE(UInt16(text.utf8.count))
                data.append(contentsOf: text.utf8)
            case .number(let number):
                data.append(0)
                data.appendBE(number.bitPattern)
            case .bool(let flag): data.append(contentsOf: [1, flag ? 1 : 0])
            case .null: data.append(5)
            case .object(let object):
                data.append(3)
                for (key, value) in object {
                    data.appendBE(UInt16(key.utf8.count))
                    data.append(contentsOf: key.utf8)
                    data.append(encode([value]))
                }
                data.append(contentsOf: [0, 0, 9])
            }
        }
        return data
    }

    /// Server commands start with a name, a transaction number, and (for
    /// createStream) a null command object followed by the assigned stream ID.
    static func reply(_ payload: Data) -> (name: String, transaction: Double, stream: UInt32?, status: PublishStatus?)? {
        guard payload.count >= 3, payload.first == 2 else { return nil }
        let end = 3 + payload.integer(at: 1, count: 2)
        guard payload.count >= end + 9, payload[payload.startIndex + end] == 0 else { return nil }
        let name = String(decoding: payload.dropFirst(3).prefix(end - 3), as: UTF8.self)
        let transaction = Double(bitPattern: UInt64(bitPattern: Int64(payload.integer(at: end + 1, count: 8))))
        var stream: UInt32?
        if payload.count >= end + 19, payload.integer(at: end + 9, count: 2) == 0x0500 {
            stream = UInt32(exactly: Double(bitPattern: UInt64(bitPattern: Int64(payload.integer(at: end + 11, count: 8)))))
        }
        let status = name == "onStatus" ? publishStatus(payload.dropFirst(end + 9)) : nil
        return (name, transaction, stream, status)
    }

    /// Only the top-level code and level describe publishing state. A server
    /// may echo arbitrary stream names or descriptions in the same object.
    private static func publishStatus(_ arguments: Data) -> PublishStatus? {
        var bytes = arguments
        func take(_ n: Int) -> Data? {
            guard bytes.count >= n else { return nil }
            defer { bytes.removeFirst(n) }
            return bytes.prefix(n)
        }
        func string(lengthSize: Int = 2) -> String? {
            guard let size = take(lengthSize), let text = take(size.integer(at: 0, count: lengthSize)) else { return nil }
            return String(decoding: text, as: UTF8.self)
        }
        // null / undefined command object, followed by an object or ECMA array.
        if bytes.first == 5 || bytes.first == 6 { bytes.removeFirst() }
        switch bytes.popFirst() {
        case 3: break
        case 8: guard take(4) != nil else { return nil }
        default: return nil
        }
        var code: String?
        var level: String?
        fields: while let key = string(), let type = bytes.popFirst() {
            switch type {
            case 0: guard take(8) != nil else { return nil }
            case 1: guard take(1) != nil else { return nil }
            case 2, 12:
                guard let value = string(lengthSize: type == 2 ? 2 : 4) else { return nil }
                if key == "code" { code = value }
                if key == "level" { level = value }
            case 5, 6: continue
            default: break fields // End of object or additional structured metadata.
            }
        }
        if level == "error" { return .rejected }
        switch code {
        case "NetStream.Publish.Start": return .started
        case "NetStream.Publish.Stop", "NetStream.Unpublish.Success", "NetStream.Play.UnpublishNotify": return .stopped
        case "NetStream.Publish.BadName", "NetStream.Publish.Denied", "NetConnection.Connect.Rejected": return .rejected
        default: return nil
        }
    }
}

/// RTMP type-0 message headers, followed by type-3 continuation chunks.
nonisolated enum RTMPWire {
    static let chunkSize = 4096

    static func message(_ payload: Data, type: UInt8, channel: UInt8, stream: UInt32 = 0,
                        time: UInt32 = 0, chunkSize: Int = chunkSize) -> Data {
        var bytes = Data(capacity: payload.count + 16 + 5 * (payload.count / chunkSize))
        bytes.append(channel)
        bytes.append24(min(0xFFFFFF, Int(time)))
        bytes.append24(payload.count)
        bytes.append(type)
        bytes.appendBE(stream.byteSwapped)
        for offset in stride(from: 0, to: payload.count, by: chunkSize) {
            if offset > 0 { bytes.append(0xc0 | channel) }
            if time >= 0xffffff { bytes.appendBE(time) }
            bytes.append(payload.dropFirst(offset).prefix(chunkSize))
        }
        return bytes
    }
}

/// Inbound commands can be split across TCP reads and interleaved across
/// channels. Bound control-plane memory independently of the media queue.
nonisolated struct RTMPReader {
    private struct Message {
        var length: Int
        var type: UInt8
        var extendedTime: Bool
        var bytes = Data()
    }
    private var messages = [Int: Message]()
    private var buffer = Data()
    private var chunkSize = 128

    mutating func append(_ bytes: Data) { buffer.append(bytes) }

    mutating func next() throws -> (type: UInt8, payload: Data)? {
        let malformed = BroadcastOutputError("The server sent an invalid RTMP response.")
        while let byte = buffer.first {
            let format = Int(byte >> 6)
            let channelCode = Int(byte & 63)
            let header = channelCode < 2 ? channelCode + 2 : 1
            let fields = [11, 7, 3, 0][format]
            guard buffer.count >= header + fields else { break }
            let channel = channelCode >= 2 ? channelCode :
                64 + buffer.integer(at: 1, count: 1) + (channelCode == 1 ? buffer.integer(at: 2, count: 1) << 8 : 0)
            guard messages[channel] != nil || (format == 0 && messages.count < 16) else { throw malformed }
            var message = messages[channel] ?? Message(length: 0, type: 0, extendedTime: false)
            if format < 2 {
                message.length = buffer.integer(at: header + 3, count: 3)
                message.type = UInt8(buffer.integer(at: header + 6, count: 1))
                message.bytes = Data()
            }
            guard message.length <= 256 * 1024 else { throw malformed }
            if format < 3 { message.extendedTime = buffer.integer(at: header, count: 3) == 0xffffff }
            let start = header + fields + (message.extendedTime ? 4 : 0)
            let count = min(message.length - message.bytes.count, chunkSize)
            guard buffer.count >= start + count else { break }
            message.bytes.append(buffer.dropFirst(start).prefix(count))
            buffer.removeFirst(start + count)
            if message.bytes.count == message.length {
                let payload = message.bytes
                message.bytes = Data()
                messages[channel] = message
                if message.type == 1 {
                    guard payload.count == 4 else { throw malformed }
                    chunkSize = payload.integer(at: 0, count: 4)
                    guard chunkSize > 0, chunkSize <= 0x7fffffff else { throw malformed }
                }
                return (message.type, payload)
            }
            messages[channel] = message
        }
        return nil
    }
}
