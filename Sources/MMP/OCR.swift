import Foundation
import CoreGraphics
import Vision

/// 当前图片的本地文字识别状态。
enum OCRState: Equatable, Sendable {
    case idle
    case recognizing
    case ready
    case failed
}

/// 一行识别结果。所有坐标均为「图片左上角为原点」的归一化坐标。
struct OCRLine: Identifiable, Sendable {
    let id: Int
    let text: String
    let rect: CGRect
    /// 与 `text` 的每个 Character 一一对应的归一化边框，用于精确拖选与高亮。
    let charRects: [CGRect]

    var characterCount: Int { text.count }
}

/// 文本选区，起止均为「行索引 + 字符边界（0...字符数）」。
struct OCRSelection: Equatable, Sendable {
    let startLine: Int
    let startChar: Int
    let endLine: Int
    let endChar: Int

    var isEmpty: Bool { startLine == endLine && startChar == endChar }
}

struct OCRTextPosition: Equatable, Sendable {
    let line: Int
    let char: Int
}

struct OCRResult: Sendable {
    let lines: [OCRLine]

    var estimatedCost: Int {
        lines.reduce(0) { partial, line in
            partial + 256 + line.text.utf8.count + line.charRects.count * MemoryLayout<CGRect>.size
        }
    }
}

/// 纯几何计算：把鼠标位置映射到文本位置、构造选区 / 选区文本 / 选区高亮框。
/// 不依赖 UI，方便单测。
enum OCRTextGeometry {

    /// 返回包含该点（可带归一化 padding）的行索引；用于命中检测与光标状态。
    static func lineIndex(containing point: CGPoint, lines: [OCRLine], padding: CGPoint = .zero) -> Int? {
        var bestIndex: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (i, line) in lines.enumerated() {
            let r = line.rect.insetBy(dx: -padding.x, dy: -padding.y)
            guard r.width > 0, r.height > 0, r.contains(point) else { continue }
            let dx = point.x - r.midX
            let dy = point.y - r.midY
            let d = dx * dx + dy * dy
            if d < bestDistance {
                bestDistance = d
                bestIndex = i
            }
        }
        return bestIndex
    }

    /// 距离该点最近的行与字符边界（0...字符数）；拖拽到行外时也能平滑吸附。
    static func nearestPosition(to point: CGPoint, lines: [OCRLine]) -> OCRTextPosition? {
        guard !lines.isEmpty else { return nil }
        var bestIndex = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (i, line) in lines.enumerated() {
            let r = line.rect
            let dx = max(max(r.minX - point.x, 0), point.x - r.maxX)
            let dy = max(max(r.minY - point.y, 0), point.y - r.maxY)
            let d = dx * dx + dy * dy
            if d < bestDistance - 1e-12 {
                bestDistance = d
                bestIndex = i
            }
        }
        let line = lines[bestIndex]
        let char = charBoundary(for: point.x, in: line)
        return OCRTextPosition(line: bestIndex, char: char)
    }

    /// 在一行内按字符中点把 x 映射到字符边界。
    static func charBoundary(for x: CGFloat, in line: OCRLine) -> Int {
        let rects = line.charRects
        guard !rects.isEmpty else { return 0 }
        for (i, rect) in rects.enumerated() {
            if x < rect.midX { return i }
        }
        return rects.count
    }

    static func selection(anchor: OCRTextPosition, focus: OCRTextPosition) -> OCRSelection {
        let anchorFirst = anchor.line < focus.line
            || (anchor.line == focus.line && anchor.char <= focus.char)
        let start = anchorFirst ? anchor : focus
        let end = anchorFirst ? focus : anchor
        return OCRSelection(startLine: start.line, startChar: start.char,
                            endLine: end.line, endChar: end.char)
    }

    /// 双击选词：优先按系统分词，标点 / 空白退化为单字符。
    static func wordRange(in line: OCRLine, atChar charIndex: Int) -> Range<Int>? {
        let count = line.characterCount
        guard count > 0 else { return nil }
        let target = min(max(charIndex, 0), count - 1)
        var found: Range<Int>?
        line.text.enumerateSubstrings(in: line.text.startIndex..<line.text.endIndex,
                                      options: [.byWords, .localized]) { _, range, _, _ in
            guard found == nil else { return }
            let start = line.text.distance(from: line.text.startIndex, to: range.lowerBound)
            let end = line.text.distance(from: line.text.startIndex, to: range.upperBound)
            if target >= start && target < end {
                found = start..<end
            }
        }
        return found ?? (target..<(target + 1))
    }

    static func selectionText(_ selection: OCRSelection, lines: [OCRLine]) -> String {
        guard !selection.isEmpty,
              lines.indices.contains(selection.startLine),
              lines.indices.contains(selection.endLine) else { return "" }

        let startLine = lines[selection.startLine]
        let endLine = lines[selection.endLine]
        let startChar = min(max(selection.startChar, 0), startLine.characterCount)
        let endChar = min(max(selection.endChar, 0), endLine.characterCount)

        if selection.startLine == selection.endLine {
            guard endChar > startChar else { return "" }
            return slice(startLine.text, startChar, endChar)
        }

        var parts: [String] = []
        if startChar < startLine.characterCount {
            parts.append(slice(startLine.text, startChar, startLine.characterCount))
        }
        if selection.endLine > selection.startLine + 1 {
            for i in (selection.startLine + 1)..<selection.endLine {
                parts.append(lines[i].text)
            }
        }
        if endChar > 0 {
            parts.append(slice(endLine.text, 0, endChar))
        }
        return parts.joined(separator: "\n")
    }

    /// 每行合并为一个高亮矩形，减少绘制开销。
    static func selectionRects(_ selection: OCRSelection, lines: [OCRLine]) -> [CGRect] {
        guard !selection.isEmpty,
              lines.indices.contains(selection.startLine),
              lines.indices.contains(selection.endLine) else { return [] }

        var result: [CGRect] = []
        for lineIndex in selection.startLine...selection.endLine {
            let line = lines[lineIndex]
            let count = line.charRects.count
            guard count > 0 else { continue }

            let from: Int
            let to: Int
            if selection.startLine == selection.endLine {
                from = min(max(selection.startChar, 0), count)
                to = min(max(selection.endChar, 0), count)
            } else if lineIndex == selection.startLine {
                from = min(max(selection.startChar, 0), count)
                to = count
            } else if lineIndex == selection.endLine {
                from = 0
                to = min(max(selection.endChar, 0), count)
            } else {
                from = 0
                to = count
            }
            guard from < to, from < count else { continue }
            let upper = min(to, count)
            var union = line.charRects[from]
            if upper > from + 1 {
                for i in (from + 1)..<upper {
                    union = union.union(line.charRects[i])
                }
            }
            if union.width > 0.00001 && union.height > 0.00001 {
                result.append(union)
            }
        }
        return result
    }

    private static func slice(_ text: String, _ start: Int, _ end: Int) -> String {
        guard start < end else { return "" }
        let lower = text.index(text.startIndex, offsetBy: start)
        let upper = text.index(text.startIndex, offsetBy: end)
        return String(text[lower..<upper])
    }
}

// MARK: - 本地 OCR 服务

enum OCRFailure: Error, Equatable, Sendable {
    case cancelled
    case failed
}

/// 按需、低优先级、可取消的本地 Vision OCR。
///
/// 资源策略：
/// - 只识别当前图片，且由模型在悬停 / 停顿 / 拖选时触发，不预先批量扫描。
/// - 识别前把位图降采样到最长边 1600px（实测 0.2s 左右），临时位图用完即释放。
/// - 只保留轻量的文本 + 字符框；结果仅以 NSCache 缓存在内存（最多 6 张、2MB 估算上限），
///   不写磁盘、不落用户目录。
/// - 切换图片时取消正在进行的 Vision 请求，避免后台白跑。
final class OCRService: @unchecked Sendable {

    static let shared = OCRService()
    static let maxImageSide = 1600

    private final class Box: NSObject {
        let result: OCRResult
        init(_ result: OCRResult) { self.result = result }
    }

    private let cache = NSCache<NSString, Box>()
    private let queue = DispatchQueue(label: "com.jiboyu.MMP.ocr", qos: .utility)
    private let lock = NSLock()
    private var activeRequest: VNRecognizeTextRequest?
    private var token: UInt64 = 0

    private static let maxLines = 2000
    private static let maxTotalChars = 60_000

    private init() {
        cache.countLimit = 6
        cache.totalCostLimit = 2 * 1024 * 1024
    }

    private static func cacheKey(for url: URL) -> String {
        let standardized = url.standardizedFileURL
        let values = try? standardized.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = Int64(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        let size = values?.fileSize ?? 0
        return "ocr-v1-\(maxImageSide)-\(standardized.path)-\(mtime)-\(size)"
    }

    func cachedResult(for url: URL) -> OCRResult? {
        cache.object(forKey: Self.cacheKey(for: url) as NSString)?.result
    }

    /// 取消当前正在进行的识别（切换图片时调用）。
    func cancel() {
        lock.lock()
        token &+= 1
        activeRequest?.cancel()
        activeRequest = nil
        lock.unlock()
    }

    /// 异步识别。completion 始终在主线程回调；被更新的请求替代或被取消时不回调。
    func recognize(url: URL, cgImage: CGImage, completion: @escaping (Result<OCRResult, OCRFailure>) -> Void) {
        let key = Self.cacheKey(for: url)
        if let cached = cache.object(forKey: key as NSString)?.result {
            DispatchQueue.main.async { completion(.success(cached)) }
            return
        }

        let request = Self.makeRequest()

        lock.lock()
        activeRequest?.cancel()
        token &+= 1
        let myToken = token
        activeRequest = request
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }

            self.lock.lock()
            let current = self.token == myToken
            self.lock.unlock()
            guard current else { return }

            let outcome: Result<OCRResult, OCRFailure> = autoreleasepool {
                let proxy = ImageLoading.downsample(cgImage, maxPixelSize: Self.maxImageSide) ?? cgImage
                let handler = VNImageRequestHandler(cgImage: proxy, orientation: .up, options: [:])
                do {
                    try handler.perform([request])
                    let result = Self.buildResult(from: request.results ?? [])
                    self.cache.setObject(Box(result), forKey: key as NSString, cost: max(result.estimatedCost, 1))
                    return .success(result)
                } catch {
                    let nsError = error as NSError
                    if nsError.domain == VNErrorDomain,
                       nsError.code == VNErrorCode.requestCancelled.rawValue {
                        return .failure(.cancelled)
                    }
                    return .failure(.failed)
                }
            }

            self.lock.lock()
            if self.token == myToken {
                self.activeRequest = nil
            }
            let stillCurrent = self.token == myToken
            self.lock.unlock()

            guard stillCurrent else { return }
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    private static func makeRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = false

        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        let wanted = preferredLanguageCandidates()
        let filtered = wanted.filter { supported.isEmpty || supported.contains($0) }
        if !filtered.isEmpty {
            request.recognitionLanguages = filtered
        }
        request.minimumTextHeight = 0
        return request
    }

    /// 跟随系统偏好挑出常见语言，并兜底中英文混排。
    private static func preferredLanguageCandidates() -> [String] {
        var out: [String] = []
        func add(_ code: String) {
            if !out.contains(code) { out.append(code) }
        }
        for raw in Locale.preferredLanguages {
            let lower = raw.lowercased()
            if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") {
                add("zh-Hant")
            } else if lower.hasPrefix("zh") {
                add("zh-Hans")
            } else if lower.hasPrefix("en") {
                add("en-US")
            } else if lower.hasPrefix("ja") {
                add("ja-JP")
            } else if lower.hasPrefix("ko") {
                add("ko-KR")
            }
        }
        add("zh-Hans")
        add("zh-Hant")
        add("en-US")
        return Array(out.prefix(4))
    }

    /// Vision 坐标原点在左下角，统一转换成左上角原点。
    private static func topLeftRect(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func buildResult(from observations: [VNRecognizedTextObservation]) -> OCRResult {
        var lines: [OCRLine] = []
        var totalChars = 0

        for observation in observations {
            guard lines.count < maxLines, totalChars < maxTotalChars else { break }
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let lineRect = topLeftRect(observation.boundingBox)
            guard lineRect.width.isFinite, lineRect.height.isFinite,
                  lineRect.width > 0.0005, lineRect.height > 0.0005 else { continue }

            let charRects = buildCharRects(candidate: candidate, text: text, lineRect: lineRect)
            guard charRects.count == text.count else { continue }

            lines.append(OCRLine(id: lines.count, text: text, rect: lineRect, charRects: charRects))
            totalChars += text.count
        }
        return OCRResult(lines: lines)
    }

    private static func buildCharRects(candidate: VNRecognizedText, text: String, lineRect: CGRect) -> [CGRect] {
        var raw: [CGRect?] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            var rect: CGRect?
            if let observation = try? candidate.boundingBox(for: index..<next) {
                let converted = topLeftRect(observation.boundingBox)
                if converted.width.isFinite, converted.height.isFinite,
                   converted.width > 0.00001, converted.height > 0.00001 {
                    rect = converted
                }
            }
            raw.append(rect)
            index = next
        }

        let count = raw.count
        guard count > 0 else { return [] }
        var result = [CGRect](repeating: lineRect, count: count)
        let valid = raw.indices.filter { raw[$0] != nil }
        if valid.isEmpty {
            let width = lineRect.width / CGFloat(count)
            for i in 0..<count {
                result[i] = CGRect(x: lineRect.minX + CGFloat(i) * width,
                                   y: lineRect.minY, width: width, height: lineRect.height)
            }
            return result
        }

        for i in valid { result[i] = raw[i]! }

        // 前导空白 / 未定位字符：贴齐行首，零宽占位。
        if let first = valid.first, first > 0 {
            let anchor = result[first]
            for i in 0..<first {
                result[i] = CGRect(x: max(lineRect.minX, anchor.minX - CGFloat(first - i) * 0.0001),
                                   y: anchor.minY, width: 0, height: anchor.height)
            }
        }
        // 尾部空白：贴齐行尾。
        if let last = valid.last, last < count - 1 {
            let anchor = result[last]
            for i in (last + 1)..<count {
                result[i] = CGRect(x: min(lineRect.maxX, anchor.maxX + CGFloat(i - last - 1) * 0.0001),
                                   y: anchor.minY, width: 0, height: anchor.height)
            }
        }
        // 中间缺失（最常见的是空格）：在左右字符之间插值出占位框。
        if valid.count > 1 {
            for k in 0..<(valid.count - 1) {
                let previous = valid[k]
                let next = valid[k + 1]
                guard next > previous + 1 else { continue }
                let a = result[previous]
                let b = result[next]
                let slots = next - previous
                let segment = max(b.minX - a.maxX, 0) / CGFloat(slots)
                for i in (previous + 1)..<next {
                    let slot = CGFloat(i - previous - 1)
                    result[i] = CGRect(x: a.maxX + segment * slot,
                                       y: a.minY, width: segment, height: a.height)
                }
            }
        }
        return result
    }
}
