import Foundation

/// The Cast v2 wire message (a tiny protobuf), framed with a 4-byte big-endian length.
/// Hand-encoded so we need no protobuf library.
struct CastMessage {
    var sourceId: String
    var destinationId: String
    var namespace: String
    var payload: String

    func framed() -> Data {
        var body = Data()
        body.append(contentsOf: [0x08, 0x00])               // protocol_version = CASTV2_1_0
        Self.appendString(&body, field: 2, sourceId)
        Self.appendString(&body, field: 3, destinationId)
        Self.appendString(&body, field: 4, namespace)
        body.append(contentsOf: [0x28, 0x00])               // payload_type = STRING
        Self.appendString(&body, field: 6, payload)

        var frame = Data()
        var length = UInt32(body.count).bigEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }

    /// Decodes one message body (without the length prefix).
    static func decode(_ data: Data) -> CastMessage? {
        var message = CastMessage(sourceId: "", destinationId: "", namespace: "", payload: "")
        let bytes = [UInt8](data)
        var index = 0

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }

        while index < bytes.count {
            guard let key = readVarint() else { return nil }
            switch key & 0x7 {
            case 0:
                guard readVarint() != nil else { return nil }
            case 2:
                guard let length = readVarint(), length <= UInt64(bytes.count - index) else { return nil }
                let end = index + Int(length)
                let text = String(decoding: bytes[index..<end], as: UTF8.self)
                index = end
                switch key >> 3 {
                case 2: message.sourceId = text
                case 3: message.destinationId = text
                case 4: message.namespace = text
                case 6: message.payload = text
                default: break
                }
            default:
                return nil
            }
        }
        return message
    }

    private static func appendVarint(_ data: inout Data, _ value: UInt64) {
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7F) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }

    private static func appendString(_ data: inout Data, field: UInt64, _ string: String) {
        let utf8 = Data(string.utf8)
        appendVarint(&data, (field << 3) | 2)
        appendVarint(&data, UInt64(utf8.count))
        data.append(utf8)
    }
}
