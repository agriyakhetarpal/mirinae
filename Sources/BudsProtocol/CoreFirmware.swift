// SPDX-License-Identifier: Apache-2.0
import Foundation

/// A Galaxy Buds Core firmware image: a 512-byte header, then one raw image.
///
/// This is deliberately a separate type from `FirmwareImage`. Buds Core uses other update
/// messages, so its image must never reach `Fota.open`.
public struct CoreFirmwareImage: Sendable {
    public static let magic: UInt32 = 0xABCDABCD
    public static let headerSize = 0x200

    private static let sizeOffset = 0x45
    private static let md5Offset = 0x49
    private static let crcOffset = 0x59
    private static let buildOffset = 0x5D
    private static let buildFieldLength = 14

    /// The build as the header spells it, with the revision in hex: "R410XXU0AYI0x2".
    public let headerBuildName: String
    /// The same build in the usual form: "R410XXU0AYI2".
    public let build: FirmwareBuild
    public let crc32: UInt32
    public let md5: [UInt8]
    public let payload: [UInt8]
    /// The whole file. Core OTA reads absolute file offsets, including the 512-byte header.
    public let bytes: [UInt8]
    /// Fields the official plugin sends in `OTA_DATA_START`.
    public let table: CoreFirmwareTable

    public enum ParseError: Error, Equatable {
        case tooShort, badMagic, sizeMismatch(expected: Int, actual: Int), badCRC, badMD5
        case badBuildName, wrongModel(String), badTable
    }

    public init(_ bytes: [UInt8]) throws {
        guard bytes.count > Self.headerSize else { throw ParseError.tooShort }
        guard Self.uint32(bytes, at: 0) == Self.magic else { throw ParseError.badMagic }

        let size = Int(Self.uint32(bytes, at: Self.sizeOffset))
        let payload = Array(bytes[Self.headerSize...])
        guard size == payload.count else { throw ParseError.sizeMismatch(expected: size, actual: payload.count) }

        let crc = Self.uint32(bytes, at: Self.crcOffset)
        guard CRC32.checksum(payload) == crc else { throw ParseError.badCRC }
        let md5 = Array(bytes[Self.md5Offset..<Self.md5Offset + 16])
        guard MD5.digest(payload) == md5 else { throw ParseError.badMD5 }

        let field = bytes[Self.buildOffset..<Self.buildOffset + Self.buildFieldLength].prefix { $0 != 0 }
        let name = String(decoding: field, as: UTF8.self)
        guard name.hasPrefix(BudsModel.budsCore.buildPrefix) else { throw ParseError.wrongModel(name) }
        guard let build = Self.build(fromHeader: name) else { throw ParseError.badBuildName }

        headerBuildName = name
        self.build = build
        crc32 = crc
        self.md5 = md5
        self.payload = payload
        self.bytes = bytes
        table = try CoreFirmwareTable(bytes)
    }

    static func build(fromHeader name: String) -> FirmwareBuild? {
        let parts = name.components(separatedBy: "0x")
        guard parts.count == 2, let revision = Int(parts[1], radix: 16), revision < 16 else { return nil }
        return FirmwareBuild(name: parts[0] + String(revision, radix: 16, uppercase: true))
    }

}

/// The descriptor block at the start of a Buds Core image, as read by the official plugin.
public struct CoreFirmwareTable: Sendable, Equatable {
    public let magic: UInt32
    public let version: UInt32
    public let crc: UInt32
    public let length: Int
    public let buildField: [UInt8]
    public let modelField: [UInt8]
    public let dateField: [UInt8]
    public let binCount: UInt8
    public let binType: UInt8
    public let binForm: UInt8
    public let binLength: Int
    public let binMD5: [UInt8]
    public let binCRC: UInt32
    public let binBuildField: [UInt8]
    public let binOffset: Int

    public init(_ bytes: [UInt8]) throws {
        guard bytes.count >= 67 else { throw CoreFirmwareImage.ParseError.badTable }
        magic = CoreFirmwareImage.uint32(bytes, at: 0)
        version = CoreFirmwareImage.uint32(bytes, at: 4)
        crc = CoreFirmwareImage.uint32(bytes, at: 8)
        length = Int(CoreFirmwareImage.uint32(bytes, at: 12))
        guard magic == CoreFirmwareImage.magic, length >= 111, length <= bytes.count,
            length <= CoreFirmwareImage.headerSize
        else { throw CoreFirmwareImage.ParseError.badTable }
        buildField = Array(bytes[16..<30])
        modelField = Array(bytes[30..<50])
        dateField = Array(bytes[50..<66])
        binCount = bytes[66]
        let bins = (length - 51 - 16) / 44
        guard binCount >= 1, bins == Int(binCount), 67 + 44 * Int(binCount) <= length else {
            throw CoreFirmwareImage.ParseError.badTable
        }
        binType = bytes[67]
        binForm = bytes[68]
        binLength = Int(CoreFirmwareImage.uint32(bytes, at: 69))
        binMD5 = Array(bytes[73..<89])
        binCRC = CoreFirmwareImage.uint32(bytes, at: 89)
        binBuildField = Array(bytes[93..<107])
        binOffset = Int(CoreFirmwareImage.uint32(bytes, at: 107))
        guard binOffset >= CoreFirmwareImage.headerSize, binOffset + binLength == bytes.count else {
            throw CoreFirmwareImage.ParseError.badTable
        }
    }

    /// Payload of `OTA_DATA_START`: the descriptor the plugin rebuilds from the file.
    public var dataStartPayload: [UInt8] {
        var out: [UInt8] = []
        func le32(_ value: UInt32) {
            out += (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
        }
        le32(magic)
        le32(version)
        le32(crc)
        le32(UInt32(length))
        out += buildField + modelField + dateField
        out.append(binCount)
        out += [binType, binForm]
        le32(UInt32(binLength))
        out += binMD5
        le32(binCRC)
        out += binBuildField
        le32(UInt32(binOffset))
        return out
    }
}

/// Buds Core update messages. IDs overlap older FOTA names; they mean this protocol only on Core.
public enum CoreOta {
    public static let versionPush = MessageID(0xB1)
    public static let negotiation = MessageID(0xB2)
    public static let dataStart = MessageID(0xB3)
    public static let dataFinish = MessageID(0xB6)
    public static let updateRequest = MessageID(0xB8)
    public static let dataTrans = MessageID(0xC0)
    public static let dataProgress = MessageID(0xC1)
    public static let errorReport = MessageID(0xC4)
    public static let defaultUnitSize = 650
    public static let successStatus: UInt8 = 16

    public static let sessionIDs: Set<MessageID> = [
        versionPush, negotiation, dataStart, dataFinish, updateRequest, dataTrans, dataProgress, errorReport,
    ]

    public struct Negotiation: Equatable, Sendable {
        public let waitTime: UInt8
        public let intervalTime: UInt8
        public let rebootTime: UInt8
        public let unitSize: Int
        public init?(_ payload: [UInt8]) {
            guard payload.count >= 5 else { return nil }
            waitTime = payload[0]
            intervalTime = payload[1]
            rebootTime = payload[2]
            unitSize = Int(payload[3]) | Int(payload[4]) << 8
        }
    }

    public struct DataRequest: Equatable, Sendable {
        public let binType: UInt8
        public let offset: Int
        public let size: Int
        public let sequence: Int
        public init?(_ payload: [UInt8]) {
            guard payload.count >= 9 else { return nil }
            binType = payload[0]
            offset = Int(payload[1]) | Int(payload[2]) << 8 | Int(payload[3]) << 16 | Int(payload[4]) << 24
            size = Int(payload[5]) | Int(payload[6]) << 8
            sequence = Int(payload[7]) | Int(payload[8]) << 8
        }
    }

    public static func versionPushMessage(buildField: [UInt8], mode: UInt8 = 0) -> SPPMessage {
        SPPMessage(id: versionPush, payload: [mode] + buildField)
    }

    public static func negotiationMessage() -> SPPMessage {
        SPPMessage(id: negotiation)
    }

    public static func dataStartMessage(_ image: CoreFirmwareImage) -> SPPMessage {
        SPPMessage(id: dataStart, payload: image.table.dataStartPayload)
    }

    /// Status replies carry the earbud code plus 10000, little endian.
    public static func statusReply(id: MessageID, code: Int) -> SPPMessage {
        let value = code + 10000
        return SPPMessage(id: id, payload: [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }

    public static func updateRequestReply(accepted: Bool) -> SPPMessage {
        SPPMessage(id: updateRequest, payload: [accepted ? 1 : 0])
    }

    public static func statusCode(_ payload: [UInt8]) -> Int? {
        guard payload.count >= 2 else { return nil }
        return (Int(payload[0]) | Int(payload[1]) << 8) - 10000
    }

    /// One earbud data request, split into the packets the official plugin sends.
    /// The first packet of a request carries a 14-byte block header and a CRC of the whole request.
    public static func packets(
        file: [UInt8], request: DataRequest, unitSize: Int, fileOffset: Int, blockInfo: Bool
    ) -> (messages: [SPPMessage], nextOffset: Int)? {
        guard unitSize > 14, request.size > 0, fileOffset >= 0 else { return nil }
        let total = request.size + 14
        var packages = total / unitSize
        var remainder = total - unitSize * packages
        if remainder == 0 {
            packages -= 1
            remainder = -1
        }
        guard packages >= 0 else { return nil }

        var window = [UInt8](repeating: 0, count: request.size)
        if fileOffset < file.count {
            let available = min(request.size, file.count - fileOffset)
            window.replaceSubrange(0..<available, with: file[fileOffset..<fileOffset + available])
        }
        let windowCRC = CRC32.checksum(window)

        var messages: [SPPMessage] = []
        var offset = fileOffset
        var includeBlock = blockInfo
        for index in 0...packages {
            let chunk = (index == packages && remainder > 0) ? remainder : unitSize
            let dataLength = includeBlock ? chunk - 14 : chunk
            guard dataLength > 0 else { return nil }
            let slice = read(file, offset: offset, count: dataLength)
            var payload: [UInt8] = [
                includeBlock ? 1 : 0,
                request.binType,
                UInt8(truncatingIfNeeded: request.sequence + index),
                UInt8(truncatingIfNeeded: (request.sequence + index) >> 8),
                UInt8(truncatingIfNeeded: chunk),
                UInt8(truncatingIfNeeded: chunk >> 8),
            ]
            if includeBlock {
                let sequence = request.sequence + index
                payload += [
                    0,
                    UInt8(truncatingIfNeeded: sequence),
                    UInt8(truncatingIfNeeded: sequence >> 8),
                    UInt8(truncatingIfNeeded: packages),
                    UInt8(truncatingIfNeeded: request.offset),
                    UInt8(truncatingIfNeeded: request.offset >> 8),
                    UInt8(truncatingIfNeeded: request.offset >> 16),
                    UInt8(truncatingIfNeeded: request.offset >> 24),
                    UInt8(truncatingIfNeeded: chunk),
                    UInt8(truncatingIfNeeded: chunk >> 8),
                ]
                payload += (0..<4).map { UInt8(truncatingIfNeeded: windowCRC >> (8 * UInt32($0))) }
            }
            payload += slice
            messages.append(SPPMessage(id: dataTrans, payload: payload))
            offset += slice.count
            includeBlock = false
        }
        return (messages, offset)
    }

    private static func read(_ file: [UInt8], offset: Int, count: Int) -> [UInt8] {
        guard offset < file.count, count > 0 else { return [] }
        return Array(file[offset..<min(file.count, offset + count)])
    }
}

extension CoreFirmwareImage {
    static func uint32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
    }
}

/// Only for checking the digest in the Buds Core header. Not for anything security-related.
enum MD5 {
    private static let shifts: [[UInt32]] = [[7, 12, 17, 22], [5, 9, 14, 20], [4, 11, 16, 23], [6, 10, 15, 21]]
    private static let constants: [UInt32] = (0..<64).map { UInt32(abs(sin(Double($0 + 1))) * 4_294_967_296) }

    static func digest(_ message: [UInt8]) -> [UInt8] {
        var bytes = message + [0x80]
        bytes += [UInt8](repeating: 0, count: (120 - bytes.count % 64) % 64)
        let bitCount = UInt64(message.count) * 8
        bytes += (0..<8).map { UInt8(truncatingIfNeeded: bitCount >> (8 * UInt64($0))) }

        var state: [UInt32] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476]
        var words = [UInt32](repeating: 0, count: 16)
        for block in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let p = block + i * 4
                words[i] =
                    UInt32(bytes[p]) | UInt32(bytes[p + 1]) << 8 | UInt32(bytes[p + 2]) << 16
                    | UInt32(bytes[p + 3]) << 24
            }
            var (a, b, c, d) = (state[0], state[1], state[2], state[3])
            for i in 0..<64 {
                let mix: UInt32
                let word: Int
                switch i / 16 {
                case 0: (mix, word) = ((b & c) | (~b & d), i)
                case 1: (mix, word) = ((d & b) | (~d & c), (5 * i + 1) % 16)
                case 2: (mix, word) = (b ^ c ^ d, (3 * i + 5) % 16)
                default: (mix, word) = (c ^ (b | ~d), (7 * i) % 16)
                }
                let sum = a &+ mix &+ constants[i] &+ words[word]
                let shift = shifts[i / 16][i % 4]
                (a, d, c, b) = (d, c, b, b &+ (sum << shift | sum >> (32 - shift)))
            }
            state[0] &+= a
            state[1] &+= b
            state[2] &+= c
            state[3] &+= d
        }
        return state.flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) } }
    }
}
