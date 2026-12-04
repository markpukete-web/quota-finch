import Foundation

struct ProtobufField: Equatable, Sendable {
    let number: Int
    let wireType: Int
    let varint: UInt64?
    let bytes: Data?
}

enum ProtobufError: Error, Equatable, Sendable {
    case malformed(offset: Int)
}

enum Protobuf {
    static func fields(_ data: Data) throws -> [ProtobufField] {
        try data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var result: [ProtobufField] = []
            var offset = 0

            while offset < bytes.count {
                let fieldStart = offset
                let key = try readVarint(bytes, offset: &offset, fieldStart: fieldStart)
                let wireType = Int(key & 0x07)
                let fieldNumber64 = key >> 3
                guard fieldNumber64 > 0, let fieldNumber = Int(exactly: fieldNumber64) else {
                    throw ProtobufError.malformed(offset: fieldStart)
                }

                switch wireType {
                case 0:
                    let value = try readVarint(bytes, offset: &offset, fieldStart: fieldStart)
                    result.append(ProtobufField(number: fieldNumber, wireType: 0, varint: value, bytes: nil))
                case 1:
                    guard bytes.count - offset >= 8 else {
                        throw ProtobufError.malformed(offset: fieldStart)
                    }
                    let slice = Data(bytes[offset..<(offset + 8)])
                    offset += 8
                    result.append(ProtobufField(number: fieldNumber, wireType: 1, varint: nil, bytes: slice))
                case 2:
                    let length64 = try readVarint(bytes, offset: &offset, fieldStart: fieldStart)
                    guard let length = Int(exactly: length64),
                          length >= 0,
                          bytes.count - offset >= length else {
                        throw ProtobufError.malformed(offset: fieldStart)
                    }
                    let slice = Data(bytes[offset..<(offset + length)])
                    offset += length
                    result.append(ProtobufField(number: fieldNumber, wireType: 2, varint: nil, bytes: slice))
                case 5:
                    guard bytes.count - offset >= 4 else {
                        throw ProtobufError.malformed(offset: fieldStart)
                    }
                    let slice = Data(bytes[offset..<(offset + 4)])
                    offset += 4
                    result.append(ProtobufField(number: fieldNumber, wireType: 5, varint: nil, bytes: slice))
                default:
                    throw ProtobufError.malformed(offset: fieldStart)
                }
            }

            return result
        }
    }

    private static func readVarint(
        _ bytes: UnsafeBufferPointer<UInt8>,
        offset: inout Int,
        fieldStart: Int
    ) throws -> UInt64 {
        var value: UInt64 = 0
        var shift = 0
        for byteIndex in 0..<10 {
            guard offset < bytes.count else {
                throw ProtobufError.malformed(offset: fieldStart)
            }
            let byte = bytes[offset]
            offset += 1
            if byteIndex == 9 && byte > 1 {
                throw ProtobufError.malformed(offset: fieldStart)
            }
            value |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return value
            }
            shift += 7
        }
        throw ProtobufError.malformed(offset: fieldStart)
    }
}
