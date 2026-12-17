import AppKit
import SwiftUI

/// 滚轮与方向键的行为模式（设置菜单里切换）。
enum NavigationMode: String, CaseIterable, Identifiable {
    /// 鼠标滚轮缩放，左右方向键切换图片
    case wheelZoom
    /// 鼠标滚轮切换图片，上下方向键缩放
    case wheelNavigate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wheelZoom:     return "滚轮缩放 · 方向键切换图片"
        case .wheelNavigate: return "滚轮切换图片 · 上下键缩放"
        }
    }

    var hint: String {
        switch self {
        case .wheelZoom:     return "滚动滚轮以光标为中心缩放；← → 切换图片。"
        case .wheelNavigate: return "滚动滚轮切换图片；↑ ↓ 缩放。"
        }
    }
}

/// 点击标题时复制到剪贴板的内容（设置菜单里切换）。
enum CopyContentMode: String, CaseIterable, Identifiable {
    case fileName
    case relativePath
    case absolutePath

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fileName:     return "文件名"
        case .relativePath: return "相对路径"
        case .absolutePath: return "绝对路径"
        }
    }

    var hint: String {
        switch self {
        case .fileName:     return "例如 photo.png"
        case .relativePath: return "相对用户主目录，例如 Pictures/photo.png"
        case .absolutePath: return "例如 /Users/me/Pictures/photo.png"
        }
    }

    func value(for url: URL) -> String {
        switch self {
        case .fileName:
            return url.lastPathComponent
        case .relativePath:
            return PathFormatter.relativePath(for: url)
        case .absolutePath:
            return url.standardizedFileURL.path
        }
    }
}

/// 顶部轻提示（复制标题 / 复制选中文字）。
struct ToastMessage: Identifiable, Equatable, Sendable {
    let id = UUID()
    let text: String
}

/// Holds all viewer state. Everything is main-actor isolated.
@MainActor
final class ViewerModel: ObservableObject, @unchecked Sendable {

    // MARK: - Published state

    @Published private(set) var nsImage: NSImage?
    /// 鸟瞰图专用的低清缩略图，避免平移时反复绘制全分辨率位图。
    @Published private(set) var minimapImage: NSImage?
    @Published private(set) var files: [URL] = []
    @Published private(set) var index: Int = -1
    @Published private(set) var pixelSize: CGSize?
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?

    // Zoom & pan
    @Published private(set) var zoomScale: CGFloat = 1
    @Published private(set) var panOffset: CGSize = .zero

    // 动图播放（GIF / APNG / 动画 WebP / HEICS）
    @Published private(set) var gifFrameCount = 0
    @Published private(set) var gifFrameIndex = 0
    @Published private(set) var gifPlaying = false

    // 本地 OCR（当前图片的文本层与选区）
    @Published private(set) var ocrState: OCRState = .idle
    @Published private(set) var ocrLines: [OCRLine] = []
    @Published private(set) var ocrSelection: OCRSelection?

    // 顶部轻提示
    @Published private(set) var toast: ToastMessage?

    // Settings
    @Published var navigationMode: NavigationMode {
        didSet { UserDefaults.standard.set(navigationMode.rawValue, forKey: Self.navigationModeKey) }
    }

    @Published var copyContentMode: CopyContentMode {
        didSet { UserDefaults.standard.set(copyContentMode.rawValue, forKey: Self.copyContentModeKey) }
    }

    // MARK: - Private

    private var baseBudget: CGFloat = 1600
    private var pixelBudget: CGFloat = 1600
    private var loadGeneration = 0
    private var viewportSize: CGSize = CGSize(width: 1120, height: 780)
    private var minimapURL: URL?
    private var gifFrames: [ImageLoading.AnimatedFrame] = []
    private var gifTask: Task<Void, Never>?
    private var hiResTask: Task<Void, Never>?
    private var ocrGeneration = 0
    private var ocrAutoTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    static let minZoom: CGFloat = 0.2
    static let maxZoom: CGFloat = 20
    private static let navigationModeKey = "MMP.navigationMode"
    private static let copyContentModeKey = "MMP.copyContentMode"

    init() {
        let savedNavigation = UserDefaults.standard.string(forKey: Self.navigationModeKey)
        navigationMode = NavigationMode(rawValue: savedNavigation ?? "") ?? .wheelZoom
        let savedCopy = UserDefaults.standard.string(forKey: Self.copyContentModeKey)
        copyContentMode = CopyContentMode(rawValue: savedCopy ?? "") ?? .fileName
    }

    // MARK: - Derived

    var currentURL: URL? { files.indices.contains(index) ? files[index] : nil }

    var fileName: String { currentURL?.lastPathComponent ?? "" }

    var counterText: String {
        guard !files.isEmpty, files.indices.contains(index) else { return "" }
        return "\(index + 1) / \(files.count)"
    }

    var dimensionText: String {
        guard let size = pixelSize, size.width > 0, size.height > 0 else { return "" }
        return "\(Int(size.width)) × \(Int(size.height))"
    }

    var hasPrevious: Bool { index > 0 }

    var hasNext: Bool { !files.isEmpty && index < files.count - 1 }

    var hasImage: Bool { nsImage != nil }

    var isEmpty: Bool { files.isEmpty }

    var hasOCRText: Bool { !ocrLines.isEmpty }

    var hasOCRSelection: Bool {
        guard let selection = ocrSelection else { return false }
        return !selection.isEmpty
    }

    var selectedOCRText: String? {
        guard let selection = ocrSelection, !selection.isEmpty else { return nil }
        let text = OCRTextGeometry.selectionText(selection, lines: ocrLines)
        return text.isEmpty ? nil : text
    }

    var isZoomed: Bool { abs(zoomScale - 1) > 0.001 }

    /// 图片当前是否有超出窗口的部分可平移（只有这时才需要鸟瞰图、才禁用窗口拖动）。
    var canPan: Bool {
        guard nsImage != nil else { return false }
        let fitted = fittedSize
        let displayedW = fitted.width * zoomScale
        let displayedH = fitted.height * zoomScale
        return displayedW > viewportSize.width + 0.5 || displayedH > viewportSize.height + 0.5
    }

    var zoomPercentText: String { "\(Int((zoomScale * 100).rounded()))%" }

    var isGIF: Bool { gifFrameCount > 1 }

    var gifFrameText: String {
        isGIF ? "\(gifFrameIndex + 1) / \(gifFrameCount)" : ""
    }

    /// Size of the image when fitted into the viewport (before user zoom).
    var fittedSize: CGSize {
        guard let image = nsImage else { return .zero }
        let iw = image.size.width, ih = image.size.height
        guard iw > 0, ih > 0 else { return .zero }
        let availW = max(viewportSize.width - 48, 50)
        let availH = max(viewportSize.height - 48, 50)
        let s = min(availW / iw, availH / ih)
        return CGSize(width: iw * s, height: ih * s)
    }

    // MARK: - Navigation

    /// Opens one file and immediately makes the whole folder browsable.
    func open(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        var siblings = FolderScanner.imageFiles(in: folder)

        let targetPath = url.standardizedFileURL.path
        if let found = siblings.firstIndex(where: { $0.standardizedFileURL.path == targetPath }) {
            index = found
        } else {
            siblings.insert(url, at: 0)
            index = 0
        }
        files = siblings
        resetViewState()
        reload()
    }

    func goToPrevious() {
        guard hasPrevious else { return }
        index -= 1
        resetViewState()
        reload()
    }

    func goToNext() {
        guard hasNext else { return }
        index += 1
        resetViewState()
        reload()
    }

    // MARK: - Copy title

    /// Copies the current title content according to the selected mode.
    @discardableResult
    func copyCurrentTitle() -> (text: String, mode: CopyContentMode)? {
        guard let url = currentURL else { return nil }
        let text = copyContentMode.value(for: url)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return (text, copyContentMode)
    }

    // MARK: - Local OCR

    /// 按需触发当前图片的本地文字识别（悬停、停顿或拖选时调用）。
    func ensureOCR() {
        guard nsImage != nil, let url = currentURL else { return }
        guard ocrState != .recognizing, ocrState != .ready else { return }

        ocrAutoTask?.cancel()
        ocrAutoTask = nil

        if let cached = OCRService.shared.cachedResult(for: url) {
            ocrLines = cached.lines
            ocrSelection = nil
            ocrState = .ready
            return
        }

        guard let cgImage = currentCGImage() else {
            ocrState = .failed
            return
        }

        ocrLines = []
        ocrSelection = nil
        ocrState = .recognizing

        let generation = ocrGeneration
        OCRService.shared.recognize(url: url, cgImage: cgImage) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.ocrGeneration == generation, self.currentURL == url else { return }
                switch result {
                case .success(let ocr):
                    self.ocrLines = ocr.lines
                    self.ocrSelection = nil
                    self.ocrState = .ready
                case .failure(let failure):
                    self.ocrState = failure == .cancelled ? .idle : .failed
                }
            }
        }
    }

    private func currentCGImage() -> CGImage? {
        guard let image = nsImage else { return nil }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private func scheduleAutoOCRIfNeeded() {
        guard ocrState == .idle, nsImage != nil, currentURL != nil, ocrAutoTask == nil else { return }
        ocrAutoTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled, let self else { return }
            self.ocrAutoTask = nil
            guard self.ocrState == .idle, self.nsImage != nil else { return }
            self.ensureOCR()
        }
    }

    private func resetOCR() {
        ocrGeneration &+= 1
        OCRService.shared.cancel()
        ocrAutoTask?.cancel()
        ocrAutoTask = nil
        ocrState = .idle
        ocrLines = []
        ocrSelection = nil
    }

    /// 命中检测：点是否落在某一行文本（含少量容差）内。
    func ocrTextHit(atNormalized point: CGPoint) -> Bool {
        OCRTextGeometry.lineIndex(containing: point, lines: ocrLines,
                                  padding: CGPoint(x: 0.002, y: 0.003)) != nil
    }

    /// 拖选：anchor / focus 都是图片归一化坐标（左上角原点）。
    func setOCRSelectionDrag(anchor: CGPoint, focus: CGPoint) {
        guard !ocrLines.isEmpty else {
            if ocrSelection != nil { ocrSelection = nil }
            return
        }
        guard let start = OCRTextGeometry.nearestPosition(to: anchor, lines: ocrLines),
              let end = OCRTextGeometry.nearestPosition(to: focus, lines: ocrLines) else {
            if ocrSelection != nil { ocrSelection = nil }
            return
        }
        let selection = OCRTextGeometry.selection(anchor: start, focus: end)
        if selection.isEmpty {
            if ocrSelection != nil { ocrSelection = nil }
        } else if selection != ocrSelection {
            ocrSelection = selection
        }
    }

    /// 双击选词。
    func selectOCRWord(atNormalized point: CGPoint) {
        guard let position = OCRTextGeometry.nearestPosition(to: point, lines: ocrLines),
              ocrLines.indices.contains(position.line),
              let range = OCRTextGeometry.wordRange(in: ocrLines[position.line], atChar: position.char) else {
            clearOCRSelection()
            return
        }
        let selection = OCRSelection(startLine: position.line, startChar: range.lowerBound,
                                     endLine: position.line, endChar: range.upperBound)
        ocrSelection = selection.isEmpty ? nil : selection
    }

    func clearOCRSelection() {
        if ocrSelection != nil { ocrSelection = nil }
    }

    /// 复制当前选中的文字；没有选区时返回 nil。
    @discardableResult
    func copySelectedOCRText() -> String? {
        guard let text = selectedOCRText, !text.isEmpty else { return nil }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
        let preview = singleLine.count > 80 ? String(singleLine.prefix(80)) + "…" : singleLine
        showToast("已复制选中文字：\(preview)")
        return text
    }

    /// 图片在视图中的实际基准原点（不含平移）。
    /// SwiftUI 的 `frame(maxWidth: .infinity)` 在子视图小于提案时居中，
    /// 大于提案时外层 frame 被撑大、由 GeometryReader 按左上角摆放，
    /// 因此超出视口的维度原点为 0，未超出的维度才居中。
    private func imageBaseOrigin(in viewSize: CGSize) -> CGPoint {
        let fitted = fittedSize
        let width = fitted.width * zoomScale
        let height = fitted.height * zoomScale
        return CGPoint(
            x: width <= viewSize.width ? (viewSize.width - width) / 2 : 0,
            y: height <= viewSize.height ? (viewSize.height - height) / 2 : 0
        )
    }

    /// 当前图片坐标系：归一化 -> 视图坐标。
    func imageDisplayRect(in viewSize: CGSize) -> CGRect {
        let fitted = fittedSize
        let width = fitted.width * zoomScale
        let height = fitted.height * zoomScale
        guard width > 0, height > 0, viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let base = imageBaseOrigin(in: viewSize)
        return CGRect(
            x: base.x + panOffset.width,
            y: base.y + panOffset.height,
            width: width,
            height: height
        )
    }

    func imageRect(forNormalizedRect rect: CGRect, in viewSize: CGSize) -> CGRect {
        let base = imageDisplayRect(in: viewSize)
        guard base.width > 0, base.height > 0 else { return .zero }
        return CGRect(
            x: base.minX + rect.minX * base.width,
            y: base.minY + rect.minY * base.height,
            width: rect.width * base.width,
            height: rect.height * base.height
        )
    }

    /// 视图坐标 -> 图片归一化坐标；requireInside 为 true 时超出图片（留 2% 容差）返回 nil。
    func normalizedPoint(forViewPoint point: CGPoint, in viewSize: CGSize, requireInside: Bool) -> CGPoint? {
        let rect = imageDisplayRect(in: viewSize)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let nx = (point.x - rect.minX) / rect.width
        let ny = (point.y - rect.minY) / rect.height
        if requireInside {
            let margin: CGFloat = 0.02
            guard nx >= -margin, nx <= 1 + margin, ny >= -margin, ny <= 1 + margin else { return nil }
        }
        return CGPoint(x: min(max(nx, 0), 1), y: min(max(ny, 0), 1))
    }

    /// 当前选区在高亮 / 复制按钮定位时使用的视图坐标矩形（每行一个）。
    func ocrSelectionViewRects(in viewSize: CGSize) -> [CGRect] {
        guard let selection = ocrSelection, !selection.isEmpty else { return [] }
        return OCRTextGeometry.selectionRects(selection, lines: ocrLines).map {
            imageRect(forNormalizedRect: $0, in: viewSize)
        }
    }

    // MARK: - Toast

    func showToast(_ text: String) {
        toast = ToastMessage(text: text)
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    // MARK: - Zoom & pan

    /// Sets the zoom scale, keeping the image point under `point` fixed.
    /// `point` is in view coordinates: origin at the view center, y-axis pointing down.
    /// Passing nil keeps the view center fixed.
    func setZoom(_ scale: CGFloat, around point: CGPoint? = nil) {
        let clamped = min(max(scale, Self.minZoom), Self.maxZoom)
        guard abs(clamped - zoomScale) > 0.0001 else { return }

        let view = viewportSize
        let oldRect = imageDisplayRect(in: view)
        let anchor = point ?? .zero
        let cursor = CGPoint(x: view.width / 2 + anchor.x, y: view.height / 2 + anchor.y)
        var normalized: CGPoint?
        if oldRect.width > 0, oldRect.height > 0 {
            normalized = CGPoint(x: (cursor.x - oldRect.minX) / oldRect.width,
                                 y: (cursor.y - oldRect.minY) / oldRect.height)
        }

        zoomScale = clamped

        if let normalized {
            let fitted = fittedSize
            let newW = fitted.width * clamped
            let newH = fitted.height * clamped
            if newW > 0, newH > 0 {
                let base = imageBaseOrigin(in: view)
                panOffset = CGSize(
                    width: cursor.x - normalized.x * newW - base.x,
                    height: cursor.y - normalized.y * newH - base.y
                )
            }
        }
        clampPan()
        scheduleHiResReload()
    }

    func zoomIn()  { setZoom(zoomScale * 1.25) }

    func zoomOut() { setZoom(zoomScale / 1.25) }

    func resetZoom() {
        guard isZoomed || panOffset != .zero else { return }
        zoomScale = 1
        panOffset = .zero
        scheduleHiResReload()
    }

    /// 把视口中心移到图片的归一化坐标 (0...1, 0...1)，供鸟瞰图点击/拖拽定位。
    func setViewCenter(normalized point: CGPoint) {
        let fitted = fittedSize
        guard fitted.width > 0, fitted.height > 0, viewportSize.width > 0, viewportSize.height > 0 else { return }
        let displayedW = fitted.width * zoomScale
        let displayedH = fitted.height * zoomScale
        let x = min(max(point.x, 0), 1)
        let y = min(max(point.y, 0), 1)
        let base = imageBaseOrigin(in: viewportSize)
        panOffset = CGSize(
            width: viewportSize.width / 2 - x * displayedW - base.x,
            height: viewportSize.height / 2 - y * displayedH - base.y
        )
        clampPan()
    }

    /// Pans by a delta in view coordinates (y down).
    func pan(by delta: CGSize) {
        panOffset.width += delta.width
        panOffset.height += delta.height
        clampPan()
    }

    /// Keeps decode resolution roughly in step with the window size (retina aware).
    func updateViewport(size: CGSize) {
        // Keep the same image point centered across window resizes.
        let oldRect = imageDisplayRect(in: viewportSize)
        var normalizedCenter: CGPoint?
        if oldRect.width > 0, oldRect.height > 0 {
            normalizedCenter = CGPoint(
                x: (viewportSize.width / 2 - oldRect.minX) / oldRect.width,
                y: (viewportSize.height / 2 - oldRect.minY) / oldRect.height
            )
        }
        viewportSize = size
        if let center = normalizedCenter {
            let newFitted = fittedSize
            let newW = newFitted.width * zoomScale
            let newH = newFitted.height * zoomScale
            if newW > 0, newH > 0 {
                let base = imageBaseOrigin(in: size)
                panOffset = CGSize(
                    width: size.width / 2 - center.x * newW - base.x,
                    height: size.height / 2 - center.y * newH - base.y
                )
            }
        }
        clampPan()
        let budget = min(max(max(size.width, size.height) * 2, 1600), 6000)
        guard abs(budget - baseBudget) > 150 else { return }
        baseBudget = budget
        reloadIfNeeded()
    }

    private func clampPan() {
        let fitted = fittedSize
        guard fitted.width > 0, fitted.height > 0 else {
            panOffset = .zero
            return
        }
        let displayedW = fitted.width * zoomScale
        let displayedH = fitted.height * zoomScale
        // 超出视口的维度：原点可在 [viewport - displayed, 0] 之间移动，
        // 保证图片边缘最多贴齐窗口边缘，不会拖出空白；未超出的维度保持居中。
        if displayedW > viewportSize.width + 0.5 {
            panOffset.width = min(max(panOffset.width, viewportSize.width - displayedW), 0)
        } else {
            panOffset.width = 0
        }
        if displayedH > viewportSize.height + 0.5 {
            panOffset.height = min(max(panOffset.height, viewportSize.height - displayedH), 0)
        } else {
            panOffset.height = 0
        }
    }

    // MARK: - Animated playback

    func toggleGIFPlayback() {
        guard isGIF else { return }
        if gifPlaying {
            pauseGIF()
        } else {
            startGIFPlayback()
        }
    }

    /// Steps one frame forward/backward; pauses playback first.
    func stepGIF(by delta: Int) {
        guard isGIF else { return }
        if gifPlaying { pauseGIF() }
        let n = gifFrames.count
        showGIFFrame((gifFrameIndex + delta + n) % n)
    }

    private func pauseGIF() {
        gifPlaying = false
        gifTask?.cancel()
        gifTask = nil
    }

    private func showGIFFrame(_ i: Int) {
        guard gifFrames.indices.contains(i) else { return }
        gifFrameIndex = i
        nsImage = gifFrames[i].image
    }

    private func startGIFPlayback() {
        gifTask?.cancel()
        gifPlaying = true
        gifTask = Task { @MainActor [weak self] in
            while true {
                guard let self, !Task.isCancelled, self.gifPlaying, self.gifFrames.count > 1 else { break }
                let i = min(self.gifFrameIndex, self.gifFrames.count - 1)
                let duration = self.gifFrames[i].duration
                let nanos = UInt64(max(duration, 0.02) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled, self.gifPlaying else { break }
                self.showGIFFrame((self.gifFrameIndex + 1) % self.gifFrames.count)
            }
        }
    }

    private func stopGIF() {
        gifTask?.cancel()
        gifTask = nil
        gifFrames = []
        gifFrameCount = 0
        gifFrameIndex = 0
        gifPlaying = false
    }

    // MARK: - Misc

    func revealInFinder() {
        guard let url = currentURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Loading

    /// Decode budget grows with zoom so magnified views stay sharp;
    /// capped by the source resolution (no point decoding beyond it).
    private var effectiveBudget: Int {
        var budget = baseBudget * max(1, zoomScale)
        if let pixel = pixelSize {
            let sourceMax = max(pixel.width, pixel.height)
            if sourceMax > 0 { budget = min(budget, sourceMax * 1.05) }
        }
        return Int(min(max(budget, 1600), 8000).rounded())
    }

    /// Re-decoding at a higher budget is debounced so fast wheel scrolling
    /// doesn't start a decode storm.
    private func scheduleHiResReload() {
        hiResTask?.cancel()
        hiResTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            self.reloadIfNeeded()
        }
    }

    private func reloadIfNeeded() {
        guard currentURL != nil, !isGIF else { return }
        let budget = CGFloat(effectiveBudget)
        guard abs(budget - pixelBudget) / pixelBudget > 0.15 else { return }
        pixelBudget = budget
        reload()
    }

    /// Resets zoom/pan/GIF state before loading another image.
    private func resetViewState() {
        hiResTask?.cancel()
        hiResTask = nil
        resetOCR()
        stopGIF()
        zoomScale = 1
        panOffset = .zero
        pixelBudget = baseBudget
        minimapURL = nil
        minimapImage = nil
        nsImage = nil
        pixelSize = nil
        errorText = nil
    }

    private func reload() {
        guard let url = currentURL else {
            nsImage = nil
            minimapImage = nil
            minimapURL = nil
            pixelSize = nil
            isLoading = false
            errorText = nil
            return
        }

        isLoading = true
        errorText = nil
        let generation = loadGeneration + 1
        loadGeneration = generation
        let budget = Int(pixelBudget.rounded())

        // Capturing `self` strongly is safe here: the model lives for the whole
        // app lifetime, and the decode finishes in milliseconds.
        Task.detached(priority: .userInitiated) {
            let result = ImageLoading.load(url: url, maxPixelSize: budget)
            await MainActor.run { self.apply(result, generation: generation) }
        }
    }

    private func apply(_ result: ImageLoading.Result, generation: Int) {
        guard loadGeneration == generation else { return }
        stopGIF()
        nsImage = result.nsImage
        if minimapURL != currentURL {
            minimapURL = currentURL
            minimapImage = result.thumbnail
        }
        pixelSize = result.pixelSize
        errorText = result.errorText
        isLoading = false
        if let frames = result.animationFrames, frames.count > 1 {
            gifFrames = frames
            gifFrameCount = frames.count
            gifFrameIndex = 0
            nsImage = frames[0].image
            startGIFPlayback()
        }
        if nsImage != nil {
            scheduleAutoOCRIfNeeded()
        }
    }
}