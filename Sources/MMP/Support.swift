import AppKit
import UniformTypeIdentifiers

/// CoreGraphics / ImageIO based image decoding, with fallbacks for formats
/// ImageIO cannot rasterize (SVG/SVGZ via AppKit, QOI/PCX/XBM/XPM via built-in
/// decoders). Images are downsampled at decode time so large photos never blow
/// up memory.
enum ImageLoading {

    /// One frame of an animated image, with how long it should stay on screen.
    struct AnimatedFrame {
        let image: NSImage
        let duration: TimeInterval
    }

    struct Result {
        let nsImage: NSImage?
        let pixelSize: CGSize?
        /// Size of the actually decoded bitmap (after downsampling).
        let decodedPixelSize: CGSize?
        /// All frames when the file is an animated GIF / APNG / WebP / HEICS.
        let animationFrames: [AnimatedFrame]?
        /// Small downsampled preview (max 320 px) used by the minimap, so the
        /// minimap never has to redraw the full-resolution bitmap while panning.
        let thumbnail: NSImage?
        let errorText: String?
    }

    private enum AnimationKind {
        case gif, apng, webp, heics, avif

        init?(typeID: String?) {
            switch typeID {
            case "com.compuserve.gif": self = .gif
            case "public.png": self = .apng
            case "org.webmproject.webp", "public.webp": self = .webp
            case "public.heics", "public.heifs": self = .heics
            case "public.avis", "public.avifs": self = .avif
            default: return nil
            }
        }

        func delay(from properties: [CFString: Any]?) -> TimeInterval {
            let dictionaryKey: CFString
            let unclampedKey: CFString
            let clampedKey: CFString
            switch self {
            case .gif:
                dictionaryKey = kCGImagePropertyGIFDictionary
                unclampedKey = kCGImagePropertyGIFUnclampedDelayTime
                clampedKey = kCGImagePropertyGIFDelayTime
            case .apng:
                dictionaryKey = kCGImagePropertyPNGDictionary
                unclampedKey = kCGImagePropertyAPNGUnclampedDelayTime
                clampedKey = kCGImagePropertyAPNGDelayTime
            case .webp:
                dictionaryKey = kCGImagePropertyWebPDictionary
                unclampedKey = kCGImagePropertyWebPUnclampedDelayTime
                clampedKey = kCGImagePropertyWebPDelayTime
            case .heics:
                dictionaryKey = kCGImagePropertyHEICSDictionary
                unclampedKey = kCGImagePropertyHEICSUnclampedDelayTime
                clampedKey = kCGImagePropertyHEICSDelayTime
            case .avif:
                dictionaryKey = kCGImagePropertyAVISDictionary
                unclampedKey = kCGImagePropertyGIFUnclampedDelayTime
                clampedKey = kCGImagePropertyGIFDelayTime
            }
            let dict = properties?[dictionaryKey] as? [CFString: Any]
            var delay = doubleValue(dict?[unclampedKey]) ?? doubleValue(dict?[clampedKey]) ?? 0.1
            // Encoders often write 0 for "as fast as possible"; browsers clamp these to 0.1s.
            if delay <= 0.02 { delay = doubleValue(dict?[clampedKey]) ?? 0.1 }
            if delay <= 0.02 { delay = 0.1 }
            // Avoid absurd values overflowing nanosecond conversion.
            return min(delay, 3600)
        }
    }

    private static let maxAnimatedFrames = 3000
    private static let animationMemoryBudget = 160 * 1024 * 1024

    // MARK: - Public

    /// Builds a small preview from an already decoded bitmap (GPU friendly).
    static func makeThumbnail(from cgImage: CGImage, maxPixel: CGFloat = 320) -> NSImage? {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1, maxPixel / max(w, h))
        let tw = max(Int((w * scale).rounded()), 1)
        let th = max(Int((h * scale).rounded()), 1)
        guard let ctx = CGContext(
            data: nil,
            width: tw,
            height: th,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: tw, height: th))
        guard let thumb = ctx.makeImage() else { return nil }
        return NSImage(cgImage: thumb, size: NSSize(width: tw, height: th))
    }

    /// Downscales an already decoded bitmap to fit `maxPixelSize` on its longest side.
    static func downsample(_ cgImage: CGImage, maxPixelSize: Int) -> CGImage? {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        guard w > 0, h > 0 else { return nil }
        let limit = CGFloat(max(maxPixelSize, 1))
        let maxSide = max(w, h)
        if maxSide <= limit { return cgImage }
        let scale = limit / maxSide
        let tw = max(Int((w * scale).rounded()), 1)
        let th = max(Int((h * scale).rounded()), 1)
        guard let ctx = CGContext(
            data: nil,
            width: tw,
            height: th,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return ctx.makeImage()
    }

    static func load(url: URL, maxPixelSize: Int) -> Result {
        let budget = max(maxPixelSize, 16)

        // 1. ImageIO: handles nearly all raster formats and animated GIF/APNG/WebP/HEICS.
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let count = CGImageSourceGetCount(source)
            if count > 0, let result = loadFromSource(source, frameCount: count, maxPixelSize: budget) {
                return result
            }
        }

        // 2. Built-in decoders for formats ImageIO does not support (QOI / PCX / XBM / XPM).
        if let decoded = ImageCodecs.decode(url: url, maxPixelSize: budget) {
            return makeStaticResult(cgImage: decoded.cgImage, pixelSize: decoded.pixelSize)
        }

        // 3. AppKit renderer: SVG / SVGZ and any other NSImage-supported format.
        if let result = loadViaAppKit(url: url, maxPixelSize: budget) {
            return result
        }

        return failure("无法解码该图片，可能文件已损坏或格式不受支持")
    }

    // MARK: - ImageIO

    private static func loadFromSource(_ source: CGImageSource, frameCount: Int, maxPixelSize: Int) -> Result? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var width = intValue(properties?[kCGImagePropertyPixelWidth])
        var height = intValue(properties?[kCGImagePropertyPixelHeight])
        let orientation = intValue(properties?[kCGImagePropertyOrientation], defaultValue: 1)
        if orientation >= 5 { swap(&width, &height) }
        let metadataSize = CGSize(width: max(width, 0), height: max(height, 0))

        let typeID = CGImageSourceGetType(source) as? String
        if frameCount > 1, let kind = AnimationKind(typeID: typeID) {
            if let animated = loadAnimation(source: source, kind: kind, frameCount: frameCount,
                                            metadataSize: metadataSize, maxPixelSize: maxPixelSize) {
                return animated
            }
        }

        guard let cgImage = decodeFrame(source, index: 0, maxPixelSize: maxPixelSize) else {
            return nil
        }
        let pixelSize = metadataSize.width > 0 && metadataSize.height > 0
            ? metadataSize
            : CGSize(width: cgImage.width, height: cgImage.height)
        return makeStaticResult(cgImage: cgImage, pixelSize: pixelSize)
    }

    private static func decodeFrame(_ source: CGImageSource, index: Int, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixelSize, 1)
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) {
            return thumb
        }
        // Some formats refuse the thumbnail path; decode the full frame and scale it ourselves.
        let fullOptions: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let full = CGImageSourceCreateImageAtIndex(source, index, fullOptions as CFDictionary) else {
            return nil
        }
        return downsample(full, maxPixelSize: maxPixelSize) ?? full
    }

    private static func loadAnimation(source: CGImageSource, kind: AnimationKind, frameCount: Int,
                                      metadataSize: CGSize, maxPixelSize: Int) -> Result? {
        let framesToDecode = min(frameCount, maxAnimatedFrames)
        // Cap total decoded frame memory so huge / long animations stay responsive.
        let perFrameBudget = Int(sqrt(Double(animationMemoryBudget) / Double(max(framesToDecode, 1) * 4)))
        let frameBudget = max(32, min(maxPixelSize, perFrameBudget))

        var frames: [AnimatedFrame] = []
        frames.reserveCapacity(framesToDecode)
        var firstCGImage: CGImage?
        var decodedSize: CGSize?

        for i in 0..<framesToDecode {
            guard let cgImage = decodeFrame(source, index: i, maxPixelSize: frameBudget) else { continue }
            if firstCGImage == nil {
                firstCGImage = cgImage
                decodedSize = CGSize(width: cgImage.width, height: cgImage.height)
            }
            let frameProperties = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let duration = kind.delay(from: frameProperties)
            let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            frames.append(AnimatedFrame(image: image, duration: duration))
        }

        guard let first = frames.first, let decodedSize else { return nil }
        var pixelSize = metadataSize
        if pixelSize.width <= 0 || pixelSize.height <= 0 { pixelSize = decodedSize }
        return Result(
            nsImage: first.image,
            pixelSize: pixelSize,
            decodedPixelSize: decodedSize,
            animationFrames: frames.count > 1 ? frames : nil,
            thumbnail: firstCGImage.flatMap { makeThumbnail(from: $0) },
            errorText: nil
        )
    }

    private static func makeStaticResult(cgImage: CGImage, pixelSize: CGSize) -> Result {
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        return Result(
            nsImage: image,
            pixelSize: pixelSize,
            decodedPixelSize: CGSize(width: cgImage.width, height: cgImage.height),
            animationFrames: nil,
            thumbnail: makeThumbnail(from: cgImage),
            errorText: nil
        )
    }

    private static func failure(_ message: String) -> Result {
        Result(nsImage: nil, pixelSize: nil, decodedPixelSize: nil, animationFrames: nil,
               thumbnail: nil, errorText: message)
    }

    // MARK: - AppKit fallback (SVG / SVGZ)

    private static let appKitLock = NSLock()

    /// Fallback for files ImageIO cannot rasterize — notably SVG/SVGZ, which
    /// AppKit renders itself (`_NSSVGImageRep`). The vector is rasterized at the
    /// current decode budget so it stays crisp when zoomed in.
    private static func loadViaAppKit(url: URL, maxPixelSize: Int) -> Result? {
        appKitLock.lock()
        defer { appKitLock.unlock() }

        let ext = url.pathExtension.lowercased()
        var image: NSImage?

        if ext == "svgz" || ext == "svg.gz" {
            if let data = try? Data(contentsOf: url), let raw = ImageCodecs.gunzip(data) {
                image = NSImage(data: raw)
            }
        }
        if image == nil {
            image = NSImage(contentsOf: url)
        }
        if image == nil, let data = try? Data(contentsOf: url) {
            // Gzipped SVG that wasn't named .svgz, or SVG that NSImage(contentsOf:) refused.
            if data.count > 2, data[0] == 0x1F, data[1] == 0x8B, let raw = ImageCodecs.gunzip(data) {
                image = NSImage(data: raw)
            } else if ext == "svg" {
                image = NSImage(data: data)
            }
        }

        guard let image, image.size.width > 0, image.size.height > 0 else { return nil }

        let intrinsic = image.size
        let maxSide = max(intrinsic.width, intrinsic.height)
        let scale = CGFloat(max(maxPixelSize, 1)) / maxSide
        let pixelsWide = max(Int((intrinsic.width * scale).rounded()), 1)
        let pixelsHigh = max(Int((intrinsic.height * scale).rounded()), 1)

        // 用位图上下文精确控制输出像素，避免受屏幕 backing scale 影响
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: pixelsWide, height: pixelsHigh)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: CGFloat(pixelsWide), height: CGFloat(pixelsHigh)),
                   from: .zero, operation: .sourceOver, fraction: 1)

        guard let cgImage = rep.cgImage else { return nil }

        return Result(
            nsImage: NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)),
            pixelSize: intrinsic,
            decodedPixelSize: CGSize(width: cgImage.width, height: cgImage.height),
            animationFrames: nil,
            thumbnail: makeThumbnail(from: cgImage),
            errorText: nil
        )
    }

    // MARK: - Property helpers

    private static func intValue(_ value: Any?, defaultValue: Int = 0) -> Int {
        if let n = value as? NSNumber { return n.intValue }
        if let i = value as? Int { return i }
        return defaultValue
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        return nil
    }
}

/// Lists the sibling images of a given file, sorted the way Finder sorts.
enum FolderScanner {

    /// Extensions for image formats ImageIO / AppKit / our decoders understand.
    /// Covers cases where macOS assigns a dynamic UTI that does not conform to
    /// `public.image` (e.g. ktx2, xpm, pcx, qoi, some RAW types).
    static let supportedExtensions: Set<String> = [
        // Common raster
        "png", "apng", "jpg", "jpeg", "jpe", "jfif", "jif", "jfi",
        "gif", "bmp", "dib", "tif", "tiff", "ico", "cur", "icns",
        "webp", "avif", "avifs", "avci", "avis",
        "heic", "heif", "heics", "heifs", "hif",
        // Vector
        "svg", "svgz",
        // JPEG 2000 / XL
        "jp2", "j2k", "jpf", "jpx", "jpm", "jxl",
        // Other raster
        "psd", "psb", "exr", "hdr", "pic", "pct", "pict",
        "tga", "targa", "sgi", "rgb", "rgba", "bw",
        "dds", "ktx", "ktx2", "astc", "pvr", "mpo", "atx",
        "pbm", "pgm", "ppm", "pnm", "pam",
        "qoi", "pcx", "xbm", "xpm",
        "dcm", "dicom",
        // RAW
        "dng", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2",
        "orf", "rw2", "raf", "pef", "srw", "x3f", "erf", "3fr", "fff",
        "kdc", "dcr", "mrw", "iiq", "rwl", "mef", "mos", "mdc", "rdc",
        "drf", "k25", "k14"
    ]

    static func isImage(_ url: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentTypeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return false }
        if values.isSymbolicLink == true {
            // URLResourceValues does not follow symlinks: check the target file.
            return isImage(url.resolvingSymlinksInPath())
        }
        if values.isDirectory == true { return false }
        if values.isRegularFile == false { return false }

        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty && supportedExtensions.contains(ext) {
            return true
        }
        if let type = values.contentType, type.conforms(to: .image) {
            return true
        }
        // Last resort: sniff magic bytes (extensionless or mislabeled files).
        return looksLikeImageFile(url)
    }

    static func imageFiles(in folder: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentTypeKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { isImage($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private static func looksLikeImageFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1024), !data.isEmpty else { return false }
        return ImageFormatSniffer.looksLikeImage(data)
    }
}

/// Magic-byte checks used for extensionless or unknown-extension files.
enum ImageFormatSniffer {
    static func looksLikeImage(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(1024))
        guard b.count >= 2 else { return false }

        func starts(_ bytes: [UInt8], at offset: Int = 0) -> Bool {
            guard offset + bytes.count <= b.count else { return false }
            for i in 0..<bytes.count where b[offset + i] != bytes[i] { return false }
            return true
        }
        func ascii(_ string: String, at offset: Int = 0) -> Bool {
            starts(Array(string.utf8), at: offset)
        }

        // PNG
        if starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return true }
        // JPEG
        if starts([0xFF, 0xD8, 0xFF]) { return true }
        // GIF
        if ascii("GIF87a") || ascii("GIF89a") { return true }
        // BMP
        if ascii("BM") && b.count >= 14 { return true }
        // TIFF (also covers many RAW formats)
        if starts([0x49, 0x49, 0x2A, 0x00]) || starts([0x4D, 0x4D, 0x00, 0x2A])
            || starts([0x49, 0x49, 0x2B, 0x00]) { return true }
        // WebP
        if ascii("RIFF") && ascii("WEBP", at: 8) { return true }
        // ICO / CUR
        if starts([0x00, 0x00, 0x01, 0x00]) || starts([0x00, 0x00, 0x02, 0x00]) { return true }
        // QOI
        if ascii("qoif") { return true }
        // PSD
        if ascii("8BPS") { return true }
        // OpenEXR
        if starts([0x76, 0x2F, 0x31, 0x01]) { return true }
        // Radiance HDR
        if ascii("#?RADIANCE") || ascii("#?RGBE") { return true }
        // DDS
        if ascii("DDS ") { return true }
        // ICNS
        if ascii("icns") { return true }
        // KTX / KTX2 / ASTC / PVR
        if starts([0xAB, 0x4B, 0x54, 0x58, 0x20, 0x31, 0x31]) { return true }
        if starts([0xAB, 0x4B, 0x54, 0x58, 0x20, 0x32, 0x30]) { return true }
        if starts([0x13, 0xAB, 0xA1, 0x5C]) { return true }
        if ascii("PVR\u{03}") || ascii("PVR!") { return true }
        // JPEG 2000 signature box / codestream
        if starts([0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20]) { return true }
        if starts([0xFF, 0x4F, 0xFF, 0x51]) { return true }
        // JPEG XL
        if starts([0xFF, 0x0A]) || starts([0x00, 0x00, 0x00, 0x0C, 0x4A, 0x58, 0x4C, 0x20]) { return true }
        // HEIF / AVIF / CR3 ISO-BMFF ftyp brands
        if ascii("ftyp", at: 4), b.count >= 12 {
            let brand = String(bytes: b[8..<12], encoding: .isoLatin1)?.lowercased() ?? ""
            let imageBrands: Set<String> = [
                "avif", "avis", "avci", "avcs", "heic", "heix", "hevc", "hevx",
                "heim", "heis", "hevm", "hevs", "mif1", "msf1", "crx "
            ]
            if imageBrands.contains(brand) { return true }
            let prefix = String(bytes: b.prefix(min(b.count, 64)), encoding: .isoLatin1)?.lowercased() ?? ""
            for candidate in ["avif", "avci", "heic", "heix", "mif1", "msf1"] where prefix.contains(candidate) {
                return true
            }
        }
        // PCX
        if ImageCodecs.looksLikePCX(data) { return true }
        // Netpbm / PAM (P1-P7)
        if b.count >= 3, b[0] == 0x50, (b[1] >= 0x31 && b[1] <= 0x37) {
            if b[2] == 0x20 || b[2] == 0x09 || b[2] == 0x0A || b[2] == 0x0D || b[2] == 0x23 { return true }
        }
        // RAW formats with dedicated magic
        if ascii("IIRO") || ascii("MMOR") || ascii("IIRS") { return true }
        if ascii("FUJIFILMCCD-RAW") || ascii("FOVb") { return true }
        // Text-based: SVG / XBM / XPM (ignore leading whitespace / BOM)
        if let text = String(data: data.prefix(512), encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.contains("<svg") { return true }
            if trimmed.hasPrefix("#define") && trimmed.contains("_width") && trimmed.contains("_height") {
                return true
            }
            if trimmed.contains("xpm") && trimmed.contains("static") { return true }
        }
        return false
    }
}

/// Registers MMP as the default handler for the common image UTIs.
enum DefaultAppSetter {

    static let imageUTIs: [String] = [
        // Standard / modern formats
        "public.jpeg",
        "public.png",
        "public.tiff",
        "public.jfif",
        "public.heic",
        "public.heif",
        "public.heics",
        "public.heifs",
        "public.avif",
        "public.avifs",
        "public.avci",
        "com.compuserve.gif",
        "com.microsoft.bmp",
        "com.microsoft.ico",
        "com.microsoft.cur",
        "com.microsoft.dds",
        "org.webmproject.webp",
        "public.webp",
        "public.svg-image",
        "public.jpeg-2000",
        "public.jpeg-xl",
        "public.mpo-image",
        "public.pbm",
        "public.xbitmap-image",
        "com.apple.icns",
        "com.apple.pict",
        "com.apple.atx",
        "com.truevision.tga-image",
        "com.sgi.sgi-image",
        "com.ilm.openexr-image",
        "public.radiance",
        "org.khronos.ktx",
        "org.khronos.ktx2",
        "org.khronos.astc",
        "public.pvr",
        "com.adobe.photoshop-image",
        "public.camera-raw-image",
        "com.adobe.raw-image",
        // Camera RAW
        "com.canon.cr2-raw-image",
        "com.canon.cr3-raw-image",
        "com.canon.crw-raw-image",
        "com.canon.tif-raw-image",
        "com.nikon.nefx-raw-image",
        "com.nikon.nrw-raw-image",
        "com.nikon.raw-image",
        "com.sony.arw-raw-image",
        "com.sony.axr-raw-image",
        "com.sony.raw-image",
        "com.sony.sr2-raw-image",
        "com.olympus.or-raw-image",
        "com.olympus.raw-image",
        "com.olympus.sr-raw-image",
        "com.panasonic.raw-image",
        "com.panasonic.rw2-raw-image",
        "com.fuji.raw-image",
        "com.pentax.raw-image",
        "com.samsung.raw-image",
        "com.hasselblad.3fr-raw-image",
        "com.hasselblad.fff-raw-image",
        "com.phaseone.raw-image",
        "com.leica.raw-image",
        "com.leica.rwl-raw-image",
        "com.epson.raw-image",
        "com.kodak.raw-image",
        "com.konicaminolta.raw-image",
        "com.leafamerica.raw-image",
        "com.dxo.raw-image",
        // Extra formats handled by built-in decoders
        "org.mmp.qoi",
        "org.mmp.pcx",
        "org.mmp.xpm",
        "org.mmp.pnm"
    ]

    struct Outcome {
        let succeeded: Int
        let total: Int
        let bundleIdentifier: String?
        let isInstalledInApplications: Bool
    }

    @discardableResult
    static func setAsDefaultViewer() -> Outcome {
        guard let bundleID = Bundle.main.bundleIdentifier else {
            return Outcome(succeeded: 0, total: imageUTIs.count, bundleIdentifier: nil, isInstalledInApplications: false)
        }
        var succeeded = 0
        for uti in imageUTIs where LSSetDefaultRoleHandlerForContentType(uti as CFString, .viewer, bundleID as CFString) == noErr {
            succeeded += 1
        }
        return Outcome(
            succeeded: succeeded,
            total: imageUTIs.count,
            bundleIdentifier: bundleID,
            isInstalledInApplications: Bundle.main.bundleURL.deletingLastPathComponent().path == "/Applications"
        )
    }
}

/// Path formatting for the "click title to copy" feature.
enum PathFormatter {
    /// Relative path based on the user's home directory, e.g. `Pictures/photo.png`.
    /// Files outside the home directory fall back to `..` components.
    static func relativePath(for url: URL, relativeTo base: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        let target = url.standardizedFileURL.pathComponents
        let basePath = base.standardizedFileURL.pathComponents
        var common = 0
        while common < target.count, common < basePath.count, target[common] == basePath[common] {
            common += 1
        }
        // If they only share the root, or base is a prefix that doesn't contain the target.
        let upCount = max(basePath.count - common, 0)
        let remainder = target.dropFirst(common)
        var parts = Array(repeating: "..", count: upCount)
        parts.append(contentsOf: remainder)
        if parts.isEmpty { return "." }
        return parts.joined(separator: "/")
    }
}