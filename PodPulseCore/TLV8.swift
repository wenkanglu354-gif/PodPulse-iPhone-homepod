import Foundation

/// Apple HomeKit Accessory Protocol (HAP) TLV8 encoder/decoder.
public enum TLV8 {
    public static let method: UInt8 = 0x00
    public static let identifier: UInt8 = 0x01
    public static let salt: UInt8 = 0x02
    public static let publicKey: UInt8 = 0x03
    public static let proof: UInt8 = 0x04
    public static let encryptedData: UInt8 = 0x05
    public static let state: UInt8 = 0x06
    public static let error: UInt8 = 0x07
    public static let retryDelay: UInt8 = 0x08
    public static let certificate: UInt8 = 0x09
    public static let signature: UInt8 = 0x0A
    public static let permissions: UInt8 = 0x0B
    public static let fragmentData: UInt8 = 0x0C
    public static let fragmentLast: UInt8 = 0x0D
    public static let flags: UInt8 = 0x13

    public static func encode(_ items: [(UInt8, Data)]) -> Data {
        var out = Data()
        for (tag, value) in items {
            if value.isEmpty {
                out.append(tag)
                out.append(0)
                continue
            }
            var offset = value.startIndex
            while offset < value.endIndex {
                let end = min(offset + 255, value.endIndex)
                let slice = value[offset..<end]
                out.append(tag)
                out.append(UInt8(slice.count))
                out.append(slice)
                offset = end
            }
        }
        return out
    }

    public static func decode(_ data: Data) -> [UInt8: Data] {
        var result: [UInt8: Data] = [:]
        var idx = data.startIndex
        while idx + 2 <= data.endIndex {
            let tag = data[idx]
            let length = Int(data[idx + 1])
            let valueStart = idx + 2
            let valueEnd = valueStart + length
            guard valueEnd <= data.endIndex else { break }
            let slice = data[valueStart..<valueEnd]
            if var existing = result[tag] {
                existing.append(slice)
                result[tag] = existing
            } else {
                result[tag] = Data(slice)
            }
            idx = valueEnd
        }
        return result
    }
}
