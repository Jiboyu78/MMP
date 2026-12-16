import AppKit
import UniformTypeIdentifiers

/// CoreGraphics / ImageIO based image decoding.
/// Images are downsampled at decode time so a 100MP photo never blows up memory.
enum ImageLoading {

    /// One frame of an animated GIF, with how long it should stay on screen.
    struct GIFFrame {
        let image: NSImage
        let duration: TimeInterval
    }

    struct Result {
        let nsImage: NSImage?
        let pixelSize: CGSize?
        /// Size of the actually decoded bitmap (after downsampling).
        let decodedPixelSize: CGSize?
        /// All frames when the file is an animated GIF (nil otherwise).
        let gifFrames: [GIFFrame]?
        /// Small downsampled preview (max 320 px) used by the minimap, so the
        /// minimap never has to redraw the full-resolution bitmap while panning.
        let thumbnail: NSImage?
        let errorText: String?
    }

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

    static func load(url: URL, maxPixelSize: Int) -> Result {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            // ImageIO 完全不认的文件（如 SVG）：退回 AppKit 渲染
            return loadViaAppKit(url: url, maxPixelSize: maxPixelSize)
                ?? Result(nsImage: nil, pixelSize: nil, decodedPixelSize: nil, gifFrames: nil, thumbnail: nil,
                          errorText: "无法读取该文件，可能不是支持的图片格式")
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else {
            // ImageIO 认得类型但没有可解码的帧（矢量格式常见）：同样退回 AppKit
            return loadViaAppKit(url: url, maxPixelSize: maxPixelSize)
                ?? Result(nsImage: nil, pixelSize: nil, decodedPixelSize: nil, gifFrames: nil, thumbnail: nil,
                          errorText: "文件中没有可显示的图片")
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        var height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
        if orientation >= 5 { swap(&width, &height) }
        let pixelSize = CGSize(width: width, height: height)

        let typeID = CGImageSourceGetType(source) as? String
        if typeID == "com.compuserve.gif", count > 1 {
            return loadGIF(source: source, frameCount: count, pixelSize: pixelSize, maxPixelSize: maxPixelSize)
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return Result(nsImage: nil, pixelSize: nil, decodedPixelSize: nil, gifFrames: nil, thumbnail: nil, errorText: "图片解码失败")
        }

        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        return Result(
            nsImage: image,
            pixelSize: pixelSize,
            decodedPixelSize: CGSize(width: cgImage.width, height: cgImage.height),
            gifFrames: nil,
            thumbnail: makeThumbnail(from: cgImage),
            errorText: nil
        )
    }

    /// Fallback for files ImageIO can't rasterize — notably SVG, which AppKit
    /// renders itself (`_NSSVGImageRep`). The vector is rasterized at the current
    /// decode budget so it stays crisp when zoomed in.
    private static func loadViaAppKit(url: URL, maxPixelSize: Int) -> Result? {
        guard let image = NSImage(contentsOf: url),
              image.size.width > 0, image.size.height > 0 else { return nil }

        let intrinsic = image.size
        let scale = CGFloat(maxPixelSize) / max(intrinsic.width, intrinsic.height)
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
            gifFrames: nil,
            thumbnail: makeThumbnail(from: cgImage),
            errorText: nil
        )
    }

    /// Decodes every frame of an animated GIF (downsampled) together with its delay.
    private static func loadGIF(source: CGImageSource, frameCount: Int, pixelSize: CGSize, maxPixelSize: Int) -> Result {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        var frames: [GIFFrame] = []
        frames.reserveCapacity(frameCount)
        var decodedSize: CGSize?
        var firstCGImage: CGImage?

        for i in 0..<frameCount {
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, i, options as CFDictionary) else { continue }
            if firstCGImage == nil { firstCGImage = cgImage }
            if decodedSize == nil {
                decodedSize = CGSize(width: cgImage.width, height: cgImage.height)
            }
            let frameProps = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let gifProps = frameProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let unclamped = gifProps?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
            let clamped = gifProps?[kCGImagePropertyGIFDelayTime] as? Double
            var delay = unclamped ?? clamped ?? 0.1
            // GIF encoders often write 0 for "as fast as possible"; browsers clamp these to 0.1s.
            if delay <= 0.02 { delay = clamped ?? 0.1 }
            if delay <= 0.02 { delay = 0.1 }

            let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            frames.append(GIFFrame(image: image, duration: delay))
        }

        guard let first = frames.first, let decodedSize else {
            return Result(nsImage: nil, pixelSize: pixelSize, decodedPixelSize: nil, gifFrames: nil, thumbnail: nil, errorText: "GIF 解码失败")
        }
        return Result(
            nsImage: first.image,
            pixelSize: pixelSize,
            decodedPixelSize: decodedSize,
            gifFrames: frames.count > 1 ? frames : nil,
            thumbnail: firstCGImage.flatMap { makeThumbnail(from: $0) },
            errorText: nil
        )
    }
}

/// Lists the sibling images of a given file, sorted the way Finder sorts.
enum FolderScanner {

    static func isImage(_ url: URL) -> Bool {
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else {
            return false
        }
        return type.conforms(to: .image)
    }

    static func imageFiles(in folder: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentTypeKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { isImage($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

/// Registers MMP as the default handler for the common image UTIs.
enum DefaultAppSetter {

    static let imageUTIs: [String] = [
        "public.jpeg",
        "public.png",
        "public.tiff",
        "public.heic",
        "public.heif",
        "public.heics",
        "public.avif",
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
        "com.apple.icns",
        "com.apple.pict",
        "com.truevision.tga-image",
        "com.sgi.sgi-image",
        "com.ilm.openexr-image",
        "public.radiance",
        "org.khronos.ktx",
        "org.khronos.ktx2",
        "org.khronos.astc",
        "public.pvr",
        "public.camera-raw-image",
        "com.adobe.raw-image"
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
