import NIO
import XCTest
@testable import Citadel

/// Nebula 补丁⑦：SFTP 文件名/路径字段的无损字节编解码
final class SFTPFilenameBytesTests: XCTestCase {
    /// 「中文.txt」的 GBK 字节
    private let gbk: [UInt8] = [0xD6, 0xD0, 0xCE, 0xC4, 0x2E, 0x74, 0x78, 0x74]

    func testValidUTF8IsUnchanged() {
        for name in ["readme.md", "中文 文件.txt", "emoji 😀", ""] {
            let decoded = SFTPFilenameBytes.decode(Array(name.utf8))
            XCTAssertEqual(decoded, name)
            XCTAssertFalse(SFTPFilenameBytes.containsEscapedBytes(decoded))
            XCTAssertEqual(SFTPFilenameBytes.encode(decoded), Array(name.utf8))
        }
    }

    func testGBKBytesRoundTrip() {
        let decoded = SFTPFilenameBytes.decode(gbk)
        XCTAssertFalse(decoded.contains("\u{FFFD}"))
        XCTAssertTrue(SFTPFilenameBytes.containsEscapedBytes(decoded))
        XCTAssertTrue(decoded.hasSuffix(".txt"))
        XCTAssertEqual(SFTPFilenameBytes.encode(decoded), gbk)
    }

    func testDistinctInvalidNamesStayDistinct() {
        let a = SFTPFilenameBytes.decode([0xC4, 0xE3])
        let b = SFTPFilenameBytes.decode([0xBA, 0xC3])
        XCTAssertNotEqual(a, b)
    }

    func testMixedValidAndInvalidBytes() {
        let bytes = Array("目录/".utf8) + gbk
        let decoded = SFTPFilenameBytes.decode(bytes)
        XCTAssertTrue(decoded.hasPrefix("目录/"))
        XCTAssertEqual(SFTPFilenameBytes.encode(decoded), bytes)
    }

    func testOverlongAndSurrogateSequencesAreEscaped() {
        // 过长编码的 "/" 与 UTF-8 编码的代理区 U+D800 都不是合法 UTF-8，必须逐字节保留
        for bytes: [UInt8] in [[0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xF5, 0x80, 0x80, 0x80], [0xE4, 0xB8]] {
            let decoded = SFTPFilenameBytes.decode(bytes)
            XCTAssertFalse(decoded.contains("/"))
            XCTAssertEqual(SFTPFilenameBytes.encode(decoded), bytes)
        }
    }

    func testByteBufferPathFieldRoundTrip() {
        var buffer = ByteBufferAllocator().buffer(capacity: 32)
        buffer.writeSFTPPathString(SFTPFilenameBytes.decode(gbk))
        XCTAssertEqual(buffer.getInteger(at: 0, as: UInt32.self), UInt32(gbk.count))
        XCTAssertEqual(buffer.getBytes(at: 4, length: gbk.count), gbk)
        XCTAssertEqual(buffer.readSFTPPathString().map(SFTPFilenameBytes.encode), gbk)
        XCTAssertEqual(buffer.readableBytes, 0)
    }

    func testTruncatedPathFieldReturnsNil() {
        var buffer = ByteBufferAllocator().buffer(capacity: 8)
        buffer.writeInteger(UInt32(10))
        buffer.writeBytes([0x61, 0x62])
        XCTAssertNil(buffer.readSFTPPathString())
        XCTAssertEqual(buffer.readerIndex, 0)
    }
}
