import NIO

/// Nebula 补丁⑦（2026-12-05，Rabbit Shell docs/20261205-SFTP-ISSUES.md P1-03）：
/// SFTP 文件名/路径字段的无损字节编解码。
///
/// SFTP v3 的文件名只是一串字节，Linux 上常见非 UTF-8 名字（Windows 打包的中文
/// zip 直接 unzip 得到 GBK 字节、旧 zh_CN.GBK 系统等）。上游经 NIO `getString`
///（`String(decoding:as: UTF8.self)`）有损解码，非法字节全部变成 U+FFFD：原始字节
/// 丢失，按此名拼出的路径在服务器上不存在，下载/删除/重命名一律「No such file」，
/// 不同文件还会解码成同一个名字。
///
/// 现在解码时合法 UTF-8 序列照常解码，每个非法字节 b（必然 ≥ 0x80）映射为私用区
/// 字符 U+F700+b（即 U+F780～U+F7FF，不与 AppKit 功能键码 U+F700～U+F74F 重叠）；
/// 编码路径字段时把这段字符还原成原始字节。上层用 String 表示路径的代码无需改动
/// 即可精确定位文件。代价：合法 UTF-8 文件名里本身含 U+F780～U+F7FF 私用区字符时
/// 会被写成单字节（正常文件名里不会出现）。
public enum SFTPFilenameBytes {
    static let escapeBase: UInt32 = 0xF700
    static let escapedRange: ClosedRange<UInt32> = 0xF780...0xF7FF

    /// 字节 → 字符串：合法 UTF-8 原样，非法字节逐个转义到 U+F780～U+F7FF
    public static func decode<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
        let array = Array(bytes)
        let lossy = String(decoding: array, as: UTF8.self)
        if Array(lossy.utf8) == array { return lossy }
        var scalars = String.UnicodeScalarView()
        var index = 0
        while index < array.count {
            if let (scalar, length) = decodeScalar(array, at: index) {
                scalars.append(scalar)
                index += length
            } else {
                scalars.append(Unicode.Scalar(escapeBase + UInt32(array[index]))!)
                index += 1
            }
        }
        return String(scalars)
    }

    /// 字符串 → 字节：转义字符还原为原始字节，其余按 UTF-8 编码
    public static func encode(_ string: String) -> [UInt8] {
        guard containsEscapedBytes(string) else { return Array(string.utf8) }
        var out: [UInt8] = []
        out.reserveCapacity(string.utf8.count)
        for scalar in string.unicodeScalars {
            if escapedRange.contains(scalar.value) {
                out.append(UInt8(scalar.value - escapeBase))
            } else {
                out.append(contentsOf: String(scalar).utf8)
            }
        }
        return out
    }

    /// 字符串是否含转义的原始字节（即来自非 UTF-8 文件名）
    public static func containsEscapedBytes(_ string: String) -> Bool {
        string.unicodeScalars.contains { escapedRange.contains($0.value) }
    }

    /// 严格解码一个 UTF-8 序列：拒绝过长编码、代理区与超出 U+10FFFF 的值
    private static func decodeScalar(_ bytes: [UInt8], at index: Int) -> (Unicode.Scalar, Int)? {
        let lead = bytes[index]
        if lead < 0x80 { return (Unicode.Scalar(lead), 1) }
        let length: Int
        var value: UInt32
        let minimum: UInt32
        switch lead {
        case 0xC2...0xDF: length = 2; value = UInt32(lead & 0x1F); minimum = 0x80
        case 0xE0...0xEF: length = 3; value = UInt32(lead & 0x0F); minimum = 0x800
        case 0xF0...0xF4: length = 4; value = UInt32(lead & 0x07); minimum = 0x10000
        default: return nil
        }
        guard index + length <= bytes.count else { return nil }
        for offset in 1..<length {
            let byte = bytes[index + offset]
            guard byte & 0xC0 == 0x80 else { return nil }
            value = value << 6 | UInt32(byte & 0x3F)
        }
        guard value >= minimum, value <= 0x10FFFF, let scalar = Unicode.Scalar(value) else { return nil }
        return (scalar, length)
    }
}

extension ByteBuffer {
    /// 读取 SFTP 路径/文件名字段（无损，见 SFTPFilenameBytes）
    mutating func readSFTPPathString() -> String? {
        guard
            let length = getInteger(at: readerIndex, as: UInt32.self),
            let bytes = getBytes(at: readerIndex + 4, length: Int(length))
        else {
            return nil
        }
        moveReaderIndex(forwardBy: 4 + Int(length))
        return SFTPFilenameBytes.decode(bytes)
    }

    /// 写入 SFTP 路径/文件名字段（转义字符还原为原始字节）
    mutating func writeSFTPPathString(_ string: String) {
        let bytes = SFTPFilenameBytes.encode(string)
        writeInteger(UInt32(bytes.count))
        writeBytes(bytes)
    }
}
