// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import BudsProtocol

@Suite struct CoreFirmwareTests {
    static func image(
        payload: [UInt8] = Array("Buds Core firmware body".utf8), build: String = "R410XXU0AYI0x2"
    ) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: CoreFirmwareImage.headerSize)
        func put(_ bytes: [UInt8], at offset: Int) {
            header.replaceSubrange(offset..<offset + bytes.count, with: bytes)
        }
        put(FirmwareTests.le32(CoreFirmwareImage.magic), at: 0)
        put(FirmwareTests.le32(1), at: 4)
        put(FirmwareTests.le32(111), at: 12)
        put(Array(build.utf8), at: 16)
        put(Array("Buds Core".utf8), at: 30)
        put(Array("20250906_150414".utf8), at: 50)
        header[66] = 1
        put(FirmwareTests.le32(UInt32(payload.count)), at: 0x45)
        put(MD5.digest(payload), at: 0x49)
        put(FirmwareTests.le32(CRC32.checksum(payload)), at: 0x59)
        put(Array(build.utf8), at: 0x5D)
        put(FirmwareTests.le32(UInt32(CoreFirmwareImage.headerSize)), at: 107)
        return header + payload
    }

    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    @Test func md5MatchesKnownVectors() {
        #expect(Self.hex(MD5.digest([])) == "d41d8cd98f00b204e9800998ecf8427e")
        #expect(Self.hex(MD5.digest(Array("abc".utf8))) == "900150983cd24fb0d6963f7d28e17f72")
        let digits = String(repeating: "1234567890", count: 8)
        #expect(Self.hex(MD5.digest(Array(digits.utf8))) == "57edf4a22be3c955ac49da2e2107b67a")
    }

    @Test func parsesHeader() throws {
        let image = try CoreFirmwareImage(Self.image())
        #expect(image.payload == Array("Buds Core firmware body".utf8))
        #expect(image.headerBuildName == "R410XXU0AYI0x2")
        #expect(image.build.name == "R410XXU0AYI2")
        #expect(image.build.year == 2025 && image.build.month == 9 && image.build.revision == 2)
        #expect(FirmwareBuild(name: "R410XXU0AYE4")! < image.build)
    }

    @Test func rejectsDamagedFiles() {
        var flipped = Self.image()
        flipped[flipped.count - 1] ^= 0xFF
        #expect(throws: CoreFirmwareImage.ParseError.badCRC) { try CoreFirmwareImage(flipped) }

        var digest = Self.image()
        digest[0x49] ^= 0xFF
        #expect(throws: CoreFirmwareImage.ParseError.badMD5) { try CoreFirmwareImage(digest) }

        let cut = Array(Self.image().dropLast())
        #expect(throws: CoreFirmwareImage.ParseError.sizeMismatch(expected: 23, actual: 22)) {
            try CoreFirmwareImage(cut)
        }
        #expect(throws: CoreFirmwareImage.ParseError.tooShort) { try CoreFirmwareImage([0xCD, 0xAB, 0xCD, 0xAB]) }
    }

    @Test func rejectsOtherModelsAndBadNames() {
        #expect(throws: CoreFirmwareImage.ParseError.wrongModel("R400XXU0AYI0x2")) {
            try CoreFirmwareImage(Self.image(build: "R400XXU0AYI0x2"))
        }
        #expect(throws: CoreFirmwareImage.ParseError.badBuildName) {
            try CoreFirmwareImage(Self.image(build: "R410XXU0AYI2"))
        }
    }

    /// The two containers must not be interchangeable: they belong to different protocols.
    @Test func containersDoNotMix() {
        #expect(throws: FirmwareImage.ParseError.self) { try FirmwareImage(Self.image()) }
        let segmented = FirmwareTests.image(segments: [(6, [UInt8](repeating: 1, count: 600))])
        #expect(throws: CoreFirmwareImage.ParseError.badMagic) { try CoreFirmwareImage(segmented) }
    }

    /// Set MIRINAE_CORE_FIRMWARE_FILE to a downloaded Buds Core image to check the real thing.
    @Test func parsesRealImageWhenProvided() throws {
        guard let path = ProcessInfo.processInfo.environment["MIRINAE_CORE_FIRMWARE_FILE"] else { return }
        let data = try #require(FileManager.default.contents(atPath: path))
        let image = try CoreFirmwareImage([UInt8](data))
        #expect(image.payload.count == data.count - CoreFirmwareImage.headerSize)
        #expect(image.build.name.hasPrefix("R410"))
        #expect(image.table.length == 111)
        #expect(image.table.binOffset == CoreFirmwareImage.headerSize)
        #expect(image.table.dataStartPayload == Array(image.bytes.prefix(image.table.length)))
    }

    @Test func buildsOfficialStartPackets() throws {
        let image = try CoreFirmwareImage(Self.image())
        let start = CoreOta.dataStartMessage(image)
        #expect(start.id == CoreOta.dataStart)
        #expect(start.payload == image.table.dataStartPayload)
        #expect(start.payload.count == 111)
        let push = CoreOta.versionPushMessage(buildField: image.table.buildField)
        #expect(push.payload == [0] + Array("R410XXU0AYI0x2".utf8))
        #expect(CoreOta.negotiationMessage().payload.isEmpty)
        #expect(CoreOta.statusReply(id: CoreOta.dataFinish, code: 0).payload == [0x10, 0x27])
    }

    @Test func splitsADataRequestLikeTheOfficialPlugin() throws {
        let image = try CoreFirmwareImage(Self.image(payload: Array(0..<40).map { UInt8($0) }))
        let request = try #require(CoreOta.DataRequest([0, 0, 0, 0, 0, 40, 0, 1, 0]))
        let built = try #require(
            CoreOta.packets(
                file: image.bytes, request: request, unitSize: 32, fileOffset: image.table.binOffset, blockInfo: true))
        #expect(built.messages.count == 2)
        let first = built.messages[0].payload
        #expect(first[0] == 1)
        #expect(first.count == 6 + 32)
        #expect(Array(first.suffix(18)) == Array(0..<18).map { UInt8($0) })
        let second = built.messages[1].payload
        #expect(second[0] == 0)
        #expect(Array(second.suffix(22)) == Array(18..<40).map { UInt8($0) })
        #expect(built.nextOffset == image.table.binOffset + 40)
    }
}
