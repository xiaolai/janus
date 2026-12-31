import Foundation

public enum FrameCodecError: Error, Sendable, Equatable {
    case emptyFrame
    case frameTooLarge(actual: Int, max: Int)
    case truncatedHeader(actual: Int)
    case truncatedPayload(expected: Int, actual: Int)
    case invalidUTF8
    case invalidJSON(String)
}

/// Pure 4-byte big-endian length-prefixed UTF-8 JSON frame codec (`1...1_048_576` bytes).
public enum FrameCodec {
    public static let headerSize = 4
    public static let maxFrameBytes = JanusProtocolConstants.maxFrameBytes

    public static func validateLength(_ length: UInt32) throws -> Int {
        if length == 0 {
            throw FrameCodecError.emptyFrame
        }
        let count = Int(length)
        if count > maxFrameBytes {
            throw FrameCodecError.frameTooLarge(actual: count, max: maxFrameBytes)
        }
        return count
    }

    public static func decodeHeader(_ header: Data) throws -> Int {
        guard header.count == headerSize else {
            throw FrameCodecError.truncatedHeader(actual: header.count)
        }
        let b0 = UInt32(header[header.startIndex])
        let b1 = UInt32(header[header.startIndex + 1])
        let b2 = UInt32(header[header.startIndex + 2])
        let b3 = UInt32(header[header.startIndex + 3])
        let rawLength = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        return try validateLength(rawLength)
    }

    public static func encode(_ payload: Data) throws -> Data {
        if payload.isEmpty {
            throw FrameCodecError.emptyFrame
        }
        if payload.count > maxFrameBytes {
            throw FrameCodecError.frameTooLarge(actual: payload.count, max: maxFrameBytes)
        }
        let len = UInt32(payload.count)
        var frame = Data(capacity: headerSize + payload.count)
        frame.append(UInt8((len >> 24) & 0xFF))
        frame.append(UInt8((len >> 16) & 0xFF))
        frame.append(UInt8((len >> 8) & 0xFF))
        frame.append(UInt8(len & 0xFF))
        frame.append(payload)
        return frame
    }

    public static func encodeJSON<T: Encodable>(_ value: T, sortedKeys: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        if sortedKeys {
            encoder.outputFormatting = [.sortedKeys]
        }
        let payload = try encoder.encode(value)
        return try encode(payload)
    }

    public static func decodeFrame(from buffer: Data) throws -> (payload: Data, consumed: Int) {
        guard buffer.count >= headerSize else {
            throw FrameCodecError.truncatedHeader(actual: buffer.count)
        }
        let header = buffer.subdata(in: buffer.startIndex..<(buffer.startIndex + headerSize))
        let length = try decodeHeader(header)
        let total = headerSize + length
        guard buffer.count >= total else {
            throw FrameCodecError.truncatedPayload(expected: length, actual: buffer.count - headerSize)
        }
        let payloadStart = buffer.startIndex + headerSize
        let payload = buffer.subdata(in: payloadStart..<(payloadStart + length))
        return (payload, total)
    }

    public static func decodeJSON<T: Decodable>(_ type: T.Type, from payload: Data) throws -> T {
        if payload.isEmpty {
            throw FrameCodecError.emptyFrame
        }
        if payload.count > maxFrameBytes {
            throw FrameCodecError.frameTooLarge(actual: payload.count, max: maxFrameBytes)
        }
        guard String(data: payload, encoding: .utf8) != nil else {
            throw FrameCodecError.invalidUTF8
        }
        do {
            return try JSONDecoder().decode(T.self, from: payload)
        } catch {
            throw FrameCodecError.invalidJSON(String(describing: error))
        }
    }
}
