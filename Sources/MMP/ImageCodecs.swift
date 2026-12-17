import Foundation
import CoreGraphics
import zlib

/// Extra image decoders for formats that ImageIO / AppKit do not handle:
/// QOI, PCX, XBM, XPM, plus gzip decompression for SVGZ.
enum ImageCodecs {

    struct Decoded {
        let cgImage: CGImage
        let pixelSize: CGSize
    }

    /// Tries the built-in decoders based on the file's magic bytes / extension.
    static func decode(url: URL, maxPixelSize: Int) -> Decoded? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else {
            return nil
        }
        let ext = url.pathExtension.lowercased()

        if data.starts(with: Array("qoif".utf8)) || ext == "qoi" {
            if let cg = decodeQOI(data) { return makeDecoded(cg, maxPixelSize: maxPixelSize) }
            if ext == "qoi" { return nil }
        }

        if ext == "pcx" || looksLikePCX(data) {
            if let cg = decodePCX(data) { return makeDecoded(cg, maxPixelSize: maxPixelSize) }
            if ext == "pcx" { return nil }
        }

        if ext == "xbm" || (isTextLike(data) && looksLikeXBM(data)) {
            if let cg = decodeXBM(data) { return makeDecoded(cg, maxPixelSize: maxPixelSize) }
            if ext == "xbm" { return nil }
        }

        if ext == "xpm" || (isTextLike(data) && looksLikeXPM(data)) {
            if let cg = decodeXPM(data) { return makeDecoded(cg, maxPixelSize: maxPixelSize) }
            if ext == "xpm" { return nil }
        }

        return nil
    }

    // MARK: - Helpers

    private static func makeDecoded(_ cgImage: CGImage, maxPixelSize: Int) -> Decoded {
        let original = CGSize(width: cgImage.width, height: cgImage.height)
        let scaled = ImageLoading.downsample(cgImage, maxPixelSize: maxPixelSize) ?? cgImage
        return Decoded(cgImage: scaled, pixelSize: original)
    }

    private static func makeCGImage(width: Int, height: Int, rgba: [UInt8]) -> CGImage? {
        guard width > 0, height > 0, rgba.count == width * height * 4 else { return nil }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        let space = CGColorSpaceCreateDeviceRGB()
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// Writes a premultiplied RGBA pixel into a buffer.
    @inline(__always)
    private static func putPixel(_ rgba: inout [UInt8], at offset: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        if a == 255 {
            rgba[offset] = r
            rgba[offset + 1] = g
            rgba[offset + 2] = b
            rgba[offset + 3] = 255
        } else if a == 0 {
            rgba[offset] = 0
            rgba[offset + 1] = 0
            rgba[offset + 2] = 0
            rgba[offset + 3] = 0
        } else {
            let alpha = Int(a)
            rgba[offset] = UInt8((Int(r) * alpha + 127) / 255)
            rgba[offset + 1] = UInt8((Int(g) * alpha + 127) / 255)
            rgba[offset + 2] = UInt8((Int(b) * alpha + 127) / 255)
            rgba[offset + 3] = a
        }
    }

    private static func isTextLike(_ data: Data) -> Bool {
        let prefix = data.prefix(512)
        guard !prefix.isEmpty, !prefix.contains(0) else { return false }
        return true
    }

    // MARK: - Sniffers (used for files without an extension)

    static func looksLikePCX(_ data: Data) -> Bool {
        guard data.count >= 128, data[0] == 0x0A else { return false }
        let version = data[1]
        let encoding = data[2]
        let bpp = data[3]
        let planes = data[65]
        return [0, 2, 3, 4, 5].contains(version)
            && (encoding == 0 || encoding == 1)
            && [1, 2, 4, 8].contains(bpp)
            && planes >= 1 && planes <= 4
    }

    static func looksLikeXBM(_ data: Data) -> Bool {
        guard let text = String(data: data.prefix(2048), encoding: .isoLatin1) else { return false }
        return text.contains("_width") && text.contains("_height") && text.contains("#define")
    }

    static func looksLikeXPM(_ data: Data) -> Bool {
        guard let text = String(data: data.prefix(1024), encoding: .isoLatin1) else { return false }
        return text.contains("XPM") && text.contains("static") && text.contains("\"")
    }

    // MARK: - QOI (https://qoiformat.org/qoi-specification.pdf)

    private static func decodeQOI(_ data: Data) -> CGImage? {
        guard data.count >= 14 else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] == 0x71, bytes[1] == 0x6F, bytes[2] == 0x69, bytes[3] == 0x66 else { return nil }

        func readUInt32(_ offset: Int) -> Int {
            (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16)
                | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
        }

        let width = readUInt32(4)
        let height = readUInt32(8)
        guard width > 0, height > 0, width <= 100_000_000, height <= 100_000_000 else { return nil }
        let pixelCount = width * height
        guard pixelCount > 0, pixelCount <= 100_000_000 else { return nil }

        var index = [UInt32](repeating: 0, count: 64)
        var pr: UInt8 = 0, pg: UInt8 = 0, pb: UInt8 = 0, pa: UInt8 = 255
        var run = 0
        var p = 14
        var output = [UInt8](repeating: 0, count: pixelCount * 4)

        func hash() -> Int {
            (Int(pr) * 3 + Int(pg) * 5 + Int(pb) * 7 + Int(pa) * 11) % 64
        }

        for i in 0..<pixelCount {
            if run > 0 {
                run -= 1
            } else {
                guard p < bytes.count else { return nil }
                let b1 = bytes[p]
                p += 1
                if b1 == 0xFE {
                    guard p + 2 < bytes.count else { return nil }
                    pr = bytes[p]; pg = bytes[p + 1]; pb = bytes[p + 2]
                    p += 3
                    index[hash()] = (UInt32(pr) << 24) | (UInt32(pg) << 16) | (UInt32(pb) << 8) | UInt32(pa)
                } else if b1 == 0xFF {
                    guard p + 3 < bytes.count else { return nil }
                    pr = bytes[p]; pg = bytes[p + 1]; pb = bytes[p + 2]; pa = bytes[p + 3]
                    p += 4
                    index[hash()] = (UInt32(pr) << 24) | (UInt32(pg) << 16) | (UInt32(pb) << 8) | UInt32(pa)
                } else {
                    switch b1 & 0xC0 {
                    case 0x00:
                        let packed = index[Int(b1 & 0x3F)]
                        pr = UInt8((packed >> 24) & 0xFF)
                        pg = UInt8((packed >> 16) & 0xFF)
                        pb = UInt8((packed >> 8) & 0xFF)
                        pa = UInt8(packed & 0xFF)
                        index[hash()] = packed
                    case 0x40:
                        pr = UInt8((Int(pr) + Int((b1 >> 4) & 0x03) - 2) & 0xFF)
                        pg = UInt8((Int(pg) + Int((b1 >> 2) & 0x03) - 2) & 0xFF)
                        pb = UInt8((Int(pb) + Int(b1 & 0x03) - 2) & 0xFF)
                        index[hash()] = (UInt32(pr) << 24) | (UInt32(pg) << 16) | (UInt32(pb) << 8) | UInt32(pa)
                    case 0x80:
                        guard p < bytes.count else { return nil }
                        let b2 = bytes[p]
                        p += 1
                        let vg = Int(b1 & 0x3F) - 32
                        pr = UInt8((Int(pr) + vg + Int((b2 >> 4) & 0x0F) - 8) & 0xFF)
                        pg = UInt8((Int(pg) + vg) & 0xFF)
                        pb = UInt8((Int(pb) + vg + Int(b2 & 0x0F) - 8) & 0xFF)
                        index[hash()] = (UInt32(pr) << 24) | (UInt32(pg) << 16) | (UInt32(pb) << 8) | UInt32(pa)
                    default: // 0xC0: QOI_OP_RUN
                        run = Int(b1 & 0x3F)
                        index[hash()] = (UInt32(pr) << 24) | (UInt32(pg) << 16) | (UInt32(pb) << 8) | UInt32(pa)
                    }
                }
            }
            putPixel(&output, at: i * 4, r: pr, g: pg, b: pb, a: pa)
        }
        return makeCGImage(width: width, height: height, rgba: output)
    }

    // MARK: - PCX

    private static func le16(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
    }

    private static func decodePCX(_ data: Data) -> CGImage? {
        guard data.count >= 128 else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] == 0x0A else { return nil }
        _ = bytes[1] // version
        let encoding = bytes[2]
        let bpp = Int(bytes[3])
        guard [1, 2, 4, 8].contains(bpp), encoding == 0 || encoding == 1 else { return nil }

        let xmin = le16(bytes, 4), ymin = le16(bytes, 6)
        let xmax = le16(bytes, 8), ymax = le16(bytes, 10)
        let width = xmax - xmin + 1
        let height = ymax - ymin + 1
        guard width > 0, height > 0, width <= 65_535, height <= 65_535 else { return nil }
        let pixelCount = width * height
        guard pixelCount <= 100_000_000 else { return nil }

        let planes = Int(bytes[65])
        guard planes >= 1, planes <= 4 else { return nil }
        var bytesPerLine = le16(bytes, 66)
        if bytesPerLine <= 0 {
            bytesPerLine = ((width * bpp + 7) / 8 + 1) & ~1
        }
        if bytesPerLine * planes < ((width * bpp + 7) / 8) * planes {
            bytesPerLine = (width * bpp + 7) / 8
        }
        guard bytesPerLine <= 1_000_000 else { return nil }
        let lineTotal = bytesPerLine * planes
        let totalBytes = lineTotal * height

        var raw = [UInt8](repeating: 0, count: totalBytes)
        if encoding == 0 {
            let available = min(totalBytes, max(0, bytes.count - 128))
            raw.replaceSubrange(0..<available, with: bytes[128..<(128 + available)])
        } else {
            var p = 128
            var out = 0
            while out < totalBytes {
                guard p < bytes.count else { break }
                let b = bytes[p]
                p += 1
                if b >= 0xC0 {
                    let count = Int(b & 0x3F)
                    guard p < bytes.count else { break }
                    let value = bytes[p]
                    p += 1
                    let n = min(count, totalBytes - out)
                    if n > 0 {
                        raw.replaceSubrange(out..<(out + n), with: repeatElement(value, count: n))
                        out += n
                    }
                } else {
                    raw[out] = b
                    out += 1
                }
            }
        }

        // Palette setup
        var palette = [UInt8](repeating: 0, count: 256 * 3)
        let is256Indexed = (bpp == 8 && planes == 1)
        if is256Indexed {
            if bytes.count >= 769 && bytes[bytes.count - 769] == 0x0C {
                let start = bytes.count - 768
                for i in 0..<768 { palette[i] = bytes[start + i] }
            } else {
                // Fall back to the 16-color header palette (or grayscale if empty).
                var any = false
                for i in 0..<48 { if bytes[16 + i] != 0 { any = true; break } }
                if any {
                    for i in 0..<48 { palette[i] = bytes[16 + i] }
                } else {
                    for i in 0..<16 {
                        palette[i * 3] = UInt8(i * 17)
                        palette[i * 3 + 1] = UInt8(i * 17)
                        palette[i * 3 + 2] = UInt8(i * 17)
                    }
                }
            }
        } else {
            for i in 0..<48 { palette[i] = bytes[16 + i] }
        }

        // A 4-plane 8-bit PCX stores RGBA; some encoders leave the alpha plane zero.
        var useAlphaPlane = false
        if bpp == 8 && planes == 4 {
            for y in 0..<height {
                let base = y * lineTotal + 3 * bytesPerLine
                for x in 0..<min(width, bytesPerLine) where raw[base + x] != 0 {
                    useAlphaPlane = true
                    break
                }
                if useAlphaPlane { break }
            }
        }

        var output = [UInt8](repeating: 0, count: pixelCount * 4)
        for y in 0..<height {
            let lineBase = y * lineTotal
            for x in 0..<width {
                var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, a: UInt8 = 255
                if bpp == 8 && planes >= 3 {
                    let idx = min(x, bytesPerLine - 1)
                    r = raw[lineBase + idx]
                    g = raw[lineBase + bytesPerLine + idx]
                    b = raw[lineBase + 2 * bytesPerLine + idx]
                    if planes == 4 && useAlphaPlane {
                        a = raw[lineBase + 3 * bytesPerLine + idx]
                    }
                } else {
                    var colorIndex = 0
                    if planes == 1 {
                        if bpp == 8 {
                            colorIndex = Int(raw[lineBase + min(x, bytesPerLine - 1)])
                        } else {
                            let bitsPerByte = 8 / bpp
                            let byteIndex = x / bitsPerByte
                            if byteIndex < bytesPerLine {
                                let shift = 8 - bpp - (x % bitsPerByte) * bpp
                                colorIndex = (Int(raw[lineBase + byteIndex]) >> shift) & ((1 << bpp) - 1)
                            }
                        }
                    } else {
                        let mask = (1 << bpp) - 1
                        for plane in 0..<planes {
                            let bitPos = x * bpp
                            let byteIndex = bitPos / 8
                            guard byteIndex < bytesPerLine else { continue }
                            let shift = 8 - bpp - (bitPos % 8)
                            let v = (Int(raw[lineBase + plane * bytesPerLine + byteIndex]) >> shift) & mask
                            colorIndex |= v << (plane * bpp)
                        }
                    }
                    let pi = colorIndex * 3
                    if pi + 2 < palette.count {
                        r = palette[pi]
                        g = palette[pi + 1]
                        b = palette[pi + 2]
                    }
                }
                putPixel(&output, at: (y * width + x) * 4, r: r, g: g, b: b, a: a)
            }
        }
        return makeCGImage(width: width, height: height, rgba: output)
    }

    // MARK: - XBM

    private static func decodeXBM(_ data: Data) -> CGImage? {
        guard let text = String(data: data, encoding: .isoLatin1) else { return nil }
        var width = 0, height = 0
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 3, parts[0] == "#define" else { continue }
            if parts[1].hasSuffix("_width"), let v = Int(parts[2]) { width = v }
            if parts[1].hasSuffix("_height"), let v = Int(parts[2]) { height = v }
        }
        guard width > 0, height > 0, width <= 65_535, height <= 65_535 else { return nil }
        guard width * height <= 100_000_000 else { return nil }
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else { return nil }
        let body = text[text.index(after: open)..<close]
        var bytes: [UInt8] = []
        for token in body.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            guard let v = parseCInteger(String(token)) else { continue }
            bytes.append(UInt8(v & 0xFF))
            if bytes.count >= ((width + 7) / 8) * height { break }
        }
        let stride = (width + 7) / 8
        guard bytes.count >= stride * height else { return nil }

        var output = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let byte = bytes[y * stride + x / 8]
                let bit = (byte >> (x % 8)) & 1
                let value: UInt8 = bit == 1 ? 0 : 255
                putPixel(&output, at: (y * width + x) * 4,
                         r: value, g: value, b: value, a: 255)
            }
        }
        return makeCGImage(width: width, height: height, rgba: output)
    }

    private static func parseCInteger(_ token: String) -> Int? {
        var s = token
        if s.hasPrefix("0x") || s.hasPrefix("0X") {
            s = String(s.dropFirst(2))
            return Int(s, radix: 16)
        }
        return Int(s, radix: 10)
    }

    // MARK: - XPM

    private struct RGBAColor {
        let r: UInt8, g: UInt8, b: UInt8, a: UInt8
    }

    private static func decodeXPM(_ data: Data) -> CGImage? {
        guard let text = String(data: data, encoding: .isoLatin1) else { return nil }
        var strings: [String] = []
        var inQuote = false
        var current = ""
        var escaped = false
        for ch in text {
            if inQuote {
                if escaped {
                    current.append(ch)
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    strings.append(current)
                    current = ""
                    inQuote = false
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" {
                inQuote = true
            }
            if strings.count > 200_000 { break }
        }
        guard strings.count >= 1 else { return nil }
        let header = strings[0].split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard header.count >= 4 else { return nil }
        let width = header[0], height = header[1], colorCount = header[2], cpp = max(header[3], 1)
        guard width > 0, height > 0, colorCount > 0, cpp > 0 else { return nil }
        guard width <= 100_000_000, height <= 100_000_000, width <= 100_000_000 / height else { return nil }
        guard strings.count >= 1 + colorCount + height else { return nil }

        var colors: [String: RGBAColor] = [:]
        for i in 0..<colorCount {
            let entry = strings[1 + i]
            guard entry.count >= cpp else { continue }
            let symbol = String(entry.prefix(cpp))
            let rest = String(entry.dropFirst(cpp))
            colors[symbol] = parseXPMColor(rest)
        }

        var output = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let row = strings[1 + colorCount + y]
            let chars = Array(row)
            for x in 0..<width {
                let start = x * cpp
                guard start < chars.count else { break }
                let symbol = String(chars[start..<min(start + cpp, chars.count)])
                let color = colors[symbol] ?? RGBAColor(r: 0, g: 0, b: 0, a: 255)
                putPixel(&output, at: (y * width + x) * 4, r: color.r, g: color.g, b: color.b, a: color.a)
            }
        }
        return makeCGImage(width: width, height: height, rgba: output)
    }

    private static func parseXPMColor(_ raw: String) -> RGBAColor {
        let tokens = raw.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).map(String.init)
        var value: String?
        for (i, token) in tokens.enumerated() where i + 1 < tokens.count {
            if token.lowercased() == "c" || token.lowercased() == "g" {
                value = tokens[i + 1]
                break
            }
        }
        if value == nil, tokens.count >= 2, !["s", "m", "g4", "g"].contains(tokens[0].lowercased()) {
            value = tokens.last
        }
        guard let value else { return RGBAColor(r: 0, g: 0, b: 0, a: 255) }
        if value.lowercased() == "none" { return RGBAColor(r: 0, g: 0, b: 0, a: 0) }
        if value.hasPrefix("#") {
            return parseHexColor(String(value.dropFirst()))
        }
        if let named = namedColors[value.lowercased()] {
            return named
        }
        return RGBAColor(r: 0, g: 0, b: 0, a: 255)
    }

    private static func parseHexColor(_ hex: String) -> RGBAColor {
        let chars = Array(hex)
        func parse(_ range: Range<Int>) -> UInt8? {
            guard range.upperBound <= chars.count else { return nil }
            return UInt8(String(chars[range]), radix: 16)
        }
        switch chars.count {
        case 3:
            guard let r = parse(0..<1), let g = parse(1..<2), let b = parse(2..<3) else { break }
            return RGBAColor(r: r * 17, g: g * 17, b: b * 17, a: 255)
        case 6:
            guard let r = parse(0..<2), let g = parse(2..<4), let b = parse(4..<6) else { break }
            return RGBAColor(r: r, g: g, b: b, a: 255)
        case 9:
            guard let rs = Int(String(chars[0..<3]), radix: 16),
                  let gs = Int(String(chars[3..<6]), radix: 16),
                  let bs = Int(String(chars[6..<9]), radix: 16) else { break }
            return RGBAColor(r: UInt8(rs * 255 / 4095), g: UInt8(gs * 255 / 4095), b: UInt8(bs * 255 / 4095), a: 255)
        case 12:
            guard let rs = Int(String(chars[0..<4]), radix: 16),
                  let gs = Int(String(chars[4..<8]), radix: 16),
                  let bs = Int(String(chars[8..<12]), radix: 16) else { break }
            return RGBAColor(r: UInt8(rs * 255 / 65535), g: UInt8(gs * 255 / 65535), b: UInt8(bs * 255 / 65535), a: 255)
        default:
            break
        }
        return RGBAColor(r: 0, g: 0, b: 0, a: 255)
    }

    private static let namedColors: [String: RGBAColor] = [
        "black": RGBAColor(r: 0, g: 0, b: 0, a: 255),
        "white": RGBAColor(r: 255, g: 255, b: 255, a: 255),
        "red": RGBAColor(r: 255, g: 0, b: 0, a: 255),
        "green": RGBAColor(r: 0, g: 128, b: 0, a: 255),
        "lime": RGBAColor(r: 0, g: 255, b: 0, a: 255),
        "blue": RGBAColor(r: 0, g: 0, b: 255, a: 255),
        "yellow": RGBAColor(r: 255, g: 255, b: 0, a: 255),
        "cyan": RGBAColor(r: 0, g: 255, b: 255, a: 255),
        "aqua": RGBAColor(r: 0, g: 255, b: 255, a: 255),
        "magenta": RGBAColor(r: 255, g: 0, b: 255, a: 255),
        "fuchsia": RGBAColor(r: 255, g: 0, b: 255, a: 255),
        "gray": RGBAColor(r: 128, g: 128, b: 128, a: 255),
        "grey": RGBAColor(r: 128, g: 128, b: 128, a: 255),
        "darkgray": RGBAColor(r: 169, g: 169, b: 169, a: 255),
        "darkgrey": RGBAColor(r: 169, g: 169, b: 169, a: 255),
        "lightgray": RGBAColor(r: 211, g: 211, b: 211, a: 255),
        "lightgrey": RGBAColor(r: 211, g: 211, b: 211, a: 255),
        "orange": RGBAColor(r: 255, g: 165, b: 0, a: 255),
        "purple": RGBAColor(r: 128, g: 0, b: 128, a: 255),
        "brown": RGBAColor(r: 165, g: 42, b: 42, a: 255),
        "pink": RGBAColor(r: 255, g: 192, b: 203, a: 255),
        "navy": RGBAColor(r: 0, g: 0, b: 128, a: 255),
        "teal": RGBAColor(r: 0, g: 128, b: 128, a: 255),
        "olive": RGBAColor(r: 128, g: 128, b: 0, a: 255),
        "maroon": RGBAColor(r: 128, g: 0, b: 0, a: 255),
        "silver": RGBAColor(r: 192, g: 192, b: 192, a: 255),
        "gold": RGBAColor(r: 255, g: 215, b: 0, a: 255),
        "violet": RGBAColor(r: 238, g: 130, b: 238, a: 255),
        "indigo": RGBAColor(r: 75, g: 0, b: 130, a: 255),
        "coral": RGBAColor(r: 255, g: 127, b: 80, a: 255),
        "salmon": RGBAColor(r: 250, g: 128, b: 114, a: 255),
        "khaki": RGBAColor(r: 240, g: 230, b: 140, a: 255),
        "beige": RGBAColor(r: 245, g: 245, b: 220, a: 255),
        "tan": RGBAColor(r: 210, g: 180, b: 140, a: 255),
        "turquoise": RGBAColor(r: 64, g: 224, b: 208, a: 255),
        "wheat": RGBAColor(r: 245, g: 222, b: 179, a: 255),
        "plum": RGBAColor(r: 221, g: 160, b: 221, a: 255),
        "orchid": RGBAColor(r: 218, g: 112, b: 214, a: 255),
        "crimson": RGBAColor(r: 220, g: 20, b: 60, a: 255),
        "chocolate": RGBAColor(r: 210, g: 105, b: 30, a: 255),
        "tomato": RGBAColor(r: 255, g: 99, b: 71, a: 255),
        "skyblue": RGBAColor(r: 135, g: 206, b: 235, a: 255),
        "steelblue": RGBAColor(r: 70, g: 130, b: 180, a: 255),
        "seagreen": RGBAColor(r: 46, g: 139, b: 87, a: 255),
        "forestgreen": RGBAColor(r: 34, g: 139, b: 34, a: 255),
        "midnightblue": RGBAColor(r: 25, g: 25, b: 112, a: 255),
        "dodgerblue": RGBAColor(r: 30, g: 144, b: 255, a: 255)
    ]

    // MARK: - Gzip (SVGZ)

    static func gunzip(_ data: Data) -> Data? {
        guard data.count > 18, data[data.startIndex] == 0x1F, data[data.startIndex + 1] == 0x8B else { return nil }
        let source = [UInt8](data)
        var stream = z_stream()
        var rc = inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        let maxOutput = 512 * 1024 * 1024

        rc = Z_OK
        source.withUnsafeBufferPointer { srcBuffer in
            guard let srcBase = srcBuffer.baseAddress else { return }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: srcBase)
            stream.avail_in = uInt(srcBuffer.count)
            while rc == Z_OK {
                let written: Int = chunk.withUnsafeMutableBufferPointer { dstBuffer in
                    stream.next_out = dstBuffer.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    rc = inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if written > 0 {
                    output.append(contentsOf: chunk[0..<written])
                    if output.count > maxOutput { rc = Z_MEM_ERROR; break }
                }
                if rc == Z_BUF_ERROR && stream.avail_in == 0 { break }
                if stream.avail_in == 0 && written == 0 { break }
            }
        }
        guard rc == Z_STREAM_END else { return nil }
        return output
    }
}