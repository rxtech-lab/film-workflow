import Foundation
import MLX

public enum WanLoadError: LocalizedError {
    case unreadable(String)
    case unsupportedPickle(String)
    case missingTensor(String)
    case unsupportedDType(String)
    case shapeMismatch(String, expected: [Int], actual: [Int])

    public var errorDescription: String? {
        switch self {
        case .unreadable(let what): return "Could not read model file: \(what)"
        case .unsupportedPickle(let what): return "Unsupported checkpoint format: \(what)"
        case .missingTensor(let key): return "The model file is missing \(key)."
        case .unsupportedDType(let name): return "Unsupported tensor type \(name)."
        case .shapeMismatch(let key, let expected, let actual):
            return "\(key) has shape \(actual), expected \(expected)."
        }
    }
}

/// Reads a PyTorch `torch.save` checkpoint (zip container + pickled state
/// dict) without Python.
///
/// Only the subset of pickle that `torch.save(state_dict)` emits is
/// understood, and only `torch._utils._rebuild_tensor_v2` /
/// `_rebuild_parameter` and `collections.OrderedDict` are ever "called", so a
/// checkpoint cannot execute anything. The file is memory-mapped; tensors are
/// copied into MLX only when asked for, one at a time.
public final class TorchCheckpoint: @unchecked Sendable {
    public struct TensorInfo: Sendable {
        public let dtype: DType
        public let shape: [Int]
        public let strides: [Int]
        let storageKey: String
        let storageOffset: Int
    }

    private let data: Data
    private var storages: [String: (offset: Int, count: Int)] = [:]
    public private(set) var tensors: [String: TensorInfo] = [:]

    public init(url: URL) throws {
        do {
            data = try Data(contentsOf: url, options: .alwaysMapped)
        } catch {
            throw WanLoadError.unreadable("\(url.lastPathComponent): \(error.localizedDescription)")
        }
        let entries = try ZipIndex(data: data).entries
        guard let pickleEntry = entries.first(where: { $0.key.hasSuffix("/data.pkl") || $0.key == "data.pkl" }) else {
            throw WanLoadError.unsupportedPickle("no data.pkl in \(url.lastPathComponent)")
        }
        let archivePrefix = String(pickleEntry.key.dropLast("data.pkl".count))
        for (name, range) in entries where name.hasPrefix(archivePrefix + "data/") {
            storages[String(name.dropFirst((archivePrefix + "data/").count))] = range
        }
        let pickle = data.subdata(in: pickleEntry.value.offset..<(pickleEntry.value.offset + pickleEntry.value.count))
        var unpickler = TorchUnpickler(bytes: [UInt8](pickle))
        let root = try unpickler.load()
        try collect(root, prefix: "")
    }

    public var keys: [String] { Array(tensors.keys) }

    /// Copies one tensor into an MLX array of its stored dtype.
    public func array(_ key: String) throws -> MLXArray {
        guard let info = tensors[key] else { throw WanLoadError.missingTensor(key) }
        guard let storage = storages[info.storageKey] else { throw WanLoadError.missingTensor("storage \(info.storageKey)") }
        let itemSize = info.dtype.size
        let count = info.shape.reduce(1, *)
        if isContiguous(info) {
            let start = storage.offset + info.storageOffset * itemSize
            let end = start + count * itemSize
            guard end <= storage.offset + storage.count else { throw WanLoadError.unreadable("\(key) extends past its storage") }
            if count == 0 { return MLXArray.zeros(info.shape, dtype: info.dtype) }
            return MLXArray(data[start..<end], info.shape, dtype: info.dtype)
        }
        // Rare in state dicts: view the whole storage and apply the strides.
        let all = MLXArray(data[storage.offset..<(storage.offset + storage.count)], [storage.count / itemSize], dtype: info.dtype)
        return asStrided(all, info.shape, strides: info.strides, offset: info.storageOffset)
    }

    /// Selected rows of a contiguous 2-D tensor, e.g. the embedding rows for
    /// a prompt's token ids, without loading the full table.
    public func rows(_ key: String, _ indices: [Int]) throws -> MLXArray {
        guard let info = tensors[key], info.shape.count == 2, isContiguous(info),
              let storage = storages[info.storageKey] else { throw WanLoadError.missingTensor(key) }
        let rowBytes = info.shape[1] * info.dtype.size
        var out = Data(capacity: rowBytes * indices.count)
        let base = storage.offset + info.storageOffset * info.dtype.size
        for index in indices {
            guard index >= 0, index < info.shape[0] else { throw WanLoadError.unreadable("row \(index) of \(key)") }
            let start = base + index * rowBytes
            out.append(data[start..<(start + rowBytes)])
        }
        return MLXArray(out, [indices.count, info.shape[1]], dtype: info.dtype)
    }

    private func isContiguous(_ info: TensorInfo) -> Bool {
        var expected = 1
        for (size, stride) in zip(info.shape, info.strides).reversed() {
            if size != 1, stride != expected { return false }
            expected *= size
        }
        return true
    }

    private func collect(_ value: PickleValue, prefix: String) throws {
        switch value {
        case .dict(let dict):
            for (key, item) in dict.items {
                guard case .string(let name) = key else { continue }
                try collect(item, prefix: prefix.isEmpty ? name : prefix + "." + name)
            }
        case .tensor(let tensor):
            tensors[prefix] = tensor
        default:
            break
        }
    }
}

// MARK: - Zip (stored entries, zip64 aware)

private struct ZipIndex {
    var entries: [String: (offset: Int, count: Int)] = [:]

    init(data: Data) throws {
        let n = data.count
        guard n >= 22 else { throw WanLoadError.unreadable("file too small") }
        // End of central directory: scan back over a possible comment.
        var eocd = -1
        var i = n - 22
        let floor = max(0, n - 22 - 65_535)
        while i >= floor {
            if data.u32(i) == 0x0605_4B50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw WanLoadError.unreadable("no zip directory") }
        var entryCount = Int(data.u16(eocd + 10))
        var directoryOffset = Int(data.u32(eocd + 16))
        // Zip64: the locator sits just before the EOCD.
        if eocd >= 20, data.u32(eocd - 20) == 0x0706_4B50 {
            let record = Int(data.u64(eocd - 20 + 8))
            guard record + 56 <= n, data.u32(record) == 0x0606_4B50 else { throw WanLoadError.unreadable("bad zip64 record") }
            entryCount = Int(data.u64(record + 32))
            directoryOffset = Int(data.u64(record + 48))
        }

        var p = directoryOffset
        for _ in 0..<entryCount {
            guard p + 46 <= n, data.u32(p) == 0x0201_4B50 else { throw WanLoadError.unreadable("bad central directory") }
            let method = data.u16(p + 10)
            var compressed = Int(data.u32(p + 20))
            var uncompressed = Int(data.u32(p + 24))
            let nameLength = Int(data.u16(p + 28))
            let extraLength = Int(data.u16(p + 30))
            let commentLength = Int(data.u16(p + 32))
            var localOffset = Int(data.u32(p + 42))
            let name = String(decoding: data[(p + 46)..<(p + 46 + nameLength)], as: UTF8.self)

            // Zip64 extended information replaces any 0xFFFFFFFF field, in order.
            var e = p + 46 + nameLength
            let extraEnd = e + extraLength
            while e + 4 <= extraEnd {
                let tag = data.u16(e)
                let size = Int(data.u16(e + 2))
                if tag == 0x0001 {
                    var q = e + 4
                    if uncompressed == 0xFFFF_FFFF { uncompressed = Int(data.u64(q)); q += 8 }
                    if compressed == 0xFFFF_FFFF { compressed = Int(data.u64(q)); q += 8 }
                    if localOffset == 0xFFFF_FFFF { localOffset = Int(data.u64(q)); q += 8 }
                }
                e += 4 + size
            }
            guard method == 0 else { throw WanLoadError.unsupportedPickle("compressed entry \(name)") }
            guard localOffset + 30 <= n, data.u32(localOffset) == 0x0403_4B50 else {
                throw WanLoadError.unreadable("bad local header for \(name)")
            }
            let localName = Int(data.u16(localOffset + 26))
            let localExtra = Int(data.u16(localOffset + 28))
            let start = localOffset + 30 + localName + localExtra
            guard start + uncompressed <= n else { throw WanLoadError.unreadable("\(name) is truncated") }
            entries[name] = (start, uncompressed)
            p += 46 + nameLength + extraLength + commentLength
        }
    }
}

private extension Data {
    func u16(_ i: Int) -> UInt16 { UInt16(self[startIndex + i]) | UInt16(self[startIndex + i + 1]) << 8 }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) | UInt32(u16(i + 2)) << 16 }
    func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) | UInt64(u32(i + 4)) << 32 }
}

// MARK: - Pickle

final class PickleDict {
    var items: [(PickleValue, PickleValue)] = []
}

final class PickleList {
    var items: [PickleValue] = []
}

indirect enum PickleValue {
    case none
    case bool(Bool)
    case int(Int)
    case float(Double)
    case string(String)
    case bytes([UInt8])
    case tuple([PickleValue])
    case list(PickleList)
    case dict(PickleDict)
    case global(String, String)
    case storage(key: String, dtype: DType)
    case tensor(TorchCheckpoint.TensorInfo)
    case opaque
}

/// A deliberately small unpickler for `torch.save` state dicts.
struct TorchUnpickler {
    let bytes: [UInt8]
    var position = 0
    var stack: [PickleValue] = []
    var marks: [Int] = []
    var memo: [Int: PickleValue] = [:]

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func load() throws -> PickleValue {
        while position < bytes.count {
            let op = bytes[position]
            position += 1
            switch op {
            case 0x80: position += 1                                   // PROTO
            case 0x95: position += 8                                   // FRAME
            case UInt8(ascii: "."): return stack.popLast() ?? .none     // STOP
            case UInt8(ascii: "}"): stack.append(.dict(PickleDict()))   // EMPTY_DICT
            case UInt8(ascii: "]"): stack.append(.list(PickleList()))   // EMPTY_LIST
            case UInt8(ascii: ")"): stack.append(.tuple([]))            // EMPTY_TUPLE
            case UInt8(ascii: "("): marks.append(stack.count)           // MARK
            case UInt8(ascii: "N"): stack.append(.none)
            case 0x88: stack.append(.bool(true))
            case 0x89: stack.append(.bool(false))
            case UInt8(ascii: "J"): stack.append(.int(Int(Int32(bitPattern: UInt32(try readLE(4))))))
            case UInt8(ascii: "K"): stack.append(.int(Int(try readByte())))
            case UInt8(ascii: "M"): stack.append(.int(Int(try readLE(2))))
            case 0x8A:                                                  // LONG1
                let n = Int(try readByte())
                var value: Int64 = 0
                for i in 0..<n { value |= Int64(try readByte()) << (8 * Int64(i)) }
                if n > 0, n < 8, value & (Int64(1) << (8 * Int64(n) - 1)) != 0 { value -= Int64(1) << (8 * Int64(n)) }
                stack.append(.int(Int(value)))
            case UInt8(ascii: "G"):
                let bits = try readBE(8)
                stack.append(.float(Double(bitPattern: bits)))
            case UInt8(ascii: "X"): stack.append(.string(try readString(Int(try readLE(4)))))
            case 0x8C: stack.append(.string(try readString(Int(try readByte()))))
            case 0x8D: stack.append(.string(try readString(Int(try readLE(8)))))
            case UInt8(ascii: "T"): stack.append(.string(try readString(Int(try readLE(4)))))
            case UInt8(ascii: "U"): stack.append(.string(try readString(Int(try readByte()))))
            case UInt8(ascii: "B"): stack.append(.bytes(try readBytes(Int(try readLE(4)))))
            case UInt8(ascii: "C"): stack.append(.bytes(try readBytes(Int(try readByte()))))
            case UInt8(ascii: "q"): memo[Int(try readByte())] = try top()
            case UInt8(ascii: "r"): memo[Int(try readLE(4))] = try top()
            case 0x94: memo[memo.count] = try top()                    // MEMOIZE
            case UInt8(ascii: "h"): stack.append(try memoValue(Int(try readByte())))
            case UInt8(ascii: "j"): stack.append(try memoValue(Int(try readLE(4))))
            case UInt8(ascii: "c"):                                     // GLOBAL
                let module = try readLine()
                let name = try readLine()
                stack.append(.global(module, name))
            case 0x93:                                                  // STACK_GLOBAL
                let name = try pop()
                let module = try pop()
                guard case .string(let m) = module, case .string(let n) = name else { throw bad("STACK_GLOBAL") }
                stack.append(.global(m, n))
            case UInt8(ascii: "t"): stack.append(.tuple(try popMark()))
            case 0x85: let a = try pop(); stack.append(.tuple([a]))
            case 0x86: let b = try pop(); let a = try pop(); stack.append(.tuple([a, b]))
            case 0x87: let c = try pop(); let b = try pop(); let a = try pop(); stack.append(.tuple([a, b, c]))
            case UInt8(ascii: "l"): let items = PickleList(); items.items = try popMark(); stack.append(.list(items))
            case UInt8(ascii: "d"):
                let flat = try popMark()
                let dict = PickleDict()
                for i in stride(from: 0, to: flat.count - 1, by: 2) { dict.items.append((flat[i], flat[i + 1])) }
                stack.append(.dict(dict))
            case UInt8(ascii: "a"):                                     // APPEND
                let value = try pop()
                guard case .list(let list) = try top() else { throw bad("APPEND") }
                list.items.append(value)
            case UInt8(ascii: "e"):                                     // APPENDS
                let values = try popMark()
                guard case .list(let list) = try top() else { throw bad("APPENDS") }
                list.items.append(contentsOf: values)
            case UInt8(ascii: "s"):                                     // SETITEM
                let value = try pop()
                let key = try pop()
                guard case .dict(let dict) = try top() else { throw bad("SETITEM") }
                dict.items.append((key, value))
            case UInt8(ascii: "u"):                                     // SETITEMS
                let flat = try popMark()
                guard case .dict(let dict) = try top() else { throw bad("SETITEMS") }
                for i in stride(from: 0, to: flat.count - 1, by: 2) { dict.items.append((flat[i], flat[i + 1])) }
            case UInt8(ascii: "b"):                                     // BUILD: state is ignored
                _ = try pop()
            case UInt8(ascii: "Q"):                                     // BINPERSID
                stack.append(try persistentLoad(try pop()))
            case UInt8(ascii: "R"):                                     // REDUCE
                let args = try pop()
                let callable = try pop()
                stack.append(try reduce(callable, args))
            case 0x81:                                                  // NEWOBJ
                _ = try pop(); _ = try pop()
                stack.append(.opaque)
            default:
                throw bad(String(format: "opcode 0x%02X", op))
            }
        }
        throw bad("missing STOP")
    }

    private func bad(_ what: String) -> WanLoadError { .unsupportedPickle(what) }

    private mutating func readByte() throws -> UInt8 {
        guard position < bytes.count else { throw bad("truncated") }
        defer { position += 1 }
        return bytes[position]
    }

    private mutating func readLE(_ n: Int) throws -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<n { value |= UInt64(try readByte()) << (8 * UInt64(i)) }
        return value
    }

    private mutating func readBE(_ n: Int) throws -> UInt64 {
        var value: UInt64 = 0
        for _ in 0..<n { value = value << 8 | UInt64(try readByte()) }
        return value
    }

    private mutating func readBytes(_ n: Int) throws -> [UInt8] {
        guard n >= 0, position + n <= bytes.count else { throw bad("truncated") }
        defer { position += n }
        return Array(bytes[position..<(position + n)])
    }

    private mutating func readString(_ n: Int) throws -> String {
        String(decoding: try readBytes(n), as: UTF8.self)
    }

    private mutating func readLine() throws -> String {
        var out: [UInt8] = []
        while true {
            let b = try readByte()
            if b == 0x0A { break }
            out.append(b)
        }
        return String(decoding: out, as: UTF8.self)
    }

    private mutating func pop() throws -> PickleValue {
        guard let value = stack.popLast() else { throw bad("stack underflow") }
        return value
    }

    private func top() throws -> PickleValue {
        guard let value = stack.last else { throw bad("stack underflow") }
        return value
    }

    private mutating func popMark() throws -> [PickleValue] {
        guard let mark = marks.popLast(), mark <= stack.count else { throw bad("missing MARK") }
        let items = Array(stack[mark...])
        stack.removeSubrange(mark...)
        return items
    }

    private func memoValue(_ index: Int) throws -> PickleValue {
        guard let value = memo[index] else { throw bad("memo \(index)") }
        return value
    }

    /// `('storage', <StorageType>, key, location, numel)`
    private func persistentLoad(_ pid: PickleValue) throws -> PickleValue {
        guard case .tuple(let parts) = pid, parts.count >= 5, case .string("storage") = parts[0],
              case .string(let key) = parts[2] else { throw bad("persistent id") }
        let dtype: DType
        switch parts[1] {
        case .global(_, let name): dtype = try Self.dtype(storage: name)
        case .string(let name): dtype = try Self.dtype(storage: name)
        default: throw bad("storage type")
        }
        return .storage(key: key, dtype: dtype)
    }

    private func reduce(_ callable: PickleValue, _ args: PickleValue) throws -> PickleValue {
        guard case .global(let module, let name) = callable else { return .opaque }
        switch (module, name) {
        case ("torch._utils", "_rebuild_tensor_v2"), ("torch._utils", "_rebuild_tensor"):
            guard case .tuple(let a) = args, a.count >= 4, case .storage(let key, let dtype) = a[0],
                  case .int(let offset) = a[1], case .tuple(let size) = a[2], case .tuple(let stride) = a[3] else {
                throw bad("tensor arguments")
            }
            return .tensor(.init(dtype: dtype, shape: try size.map(Self.int), strides: try stride.map(Self.int),
                                 storageKey: key, storageOffset: offset))
        case ("torch._utils", "_rebuild_parameter"), ("torch._utils", "_rebuild_parameter_with_state"):
            guard case .tuple(let a) = args, let first = a.first else { throw bad("parameter arguments") }
            return first
        case ("collections", "OrderedDict"):
            return .dict(PickleDict())
        default:
            // Anything else is never executed; it simply has no value here.
            return .opaque
        }
    }

    private static func int(_ value: PickleValue) throws -> Int {
        guard case .int(let n) = value else { throw WanLoadError.unsupportedPickle("non-integer size") }
        return n
    }

    static func dtype(storage name: String) throws -> DType {
        switch name {
        case "FloatStorage": return .float32
        case "HalfStorage": return .float16
        case "BFloat16Storage": return .bfloat16
        case "LongStorage": return .int64
        case "IntStorage": return .int32
        case "ShortStorage": return .int16
        case "CharStorage": return .int8
        case "ByteStorage": return .uint8
        case "BoolStorage": return .bool
        default: throw WanLoadError.unsupportedDType(name)
        }
    }
}
