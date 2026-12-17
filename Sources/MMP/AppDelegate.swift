import AppKit
import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, @unchecked Sendable {

    static weak var shared: AppDelegate?

    let model = ViewerModel()

    private var window: NSWindow?
    private var titleCancellable: AnyCancellable?
    private var wheelAccumulator: CGFloat = 0
    private var lastWheelTime: TimeInterval = 0

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        buildMainMenu()
        makeWindowIfNeeded()   // 冷启动时 application(_:open:) 可能已经抢先建过窗口
        installKeyMonitor()
        installScrollMonitor()
        installMagnifyMonitor()
        installMouseMoveMonitor()
        observeTitle()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { makeWindow() }
        return true
    }

    /// Finder「打开方式」、Dock 拖放、命令行 `open` 都会走到这里。
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { FolderScanner.isImage($0) }) else { return }
        open(url: url)
    }

    // MARK: - Public

    func open(url: URL) {
        makeWindowIfNeeded()
        model.open(url)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 放大后拖拽用于平移图片，此时禁用「拖背景移动窗口」。
    func setBackgroundMovable(_ movable: Bool) {
        window?.isMovableByWindowBackground = movable
    }

    /// 双击界面框 / 菜单 / ⌃⌘F：一键进入或退出全屏。
    func toggleFullScreen() {
        guard let window else { return }
        if !window.styleMask.contains(.fullScreen) {
            window.collectionBehavior.insert(.fullScreenPrimary)
        }
        window.toggleFullScreen(nil)
    }

    @objc private func toggleFullScreenAction(_ sender: Any?) {
        toggleFullScreen()
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择一张图片，MMP 会自动载入同文件夹下的所有图片"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FolderScanner.isImage(url) else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "不是支持的图片"
            alert.informativeText = "请选择图片文件（如 PNG、JPEG、HEIC、WebP、SVG、GIF 等）。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        open(url: url)
    }

    @objc func setAsDefaultViewer(_ sender: Any?) {
        let outcome = DefaultAppSetter.setAsDefaultViewer()
        let alert = NSAlert()
        alert.alertStyle = .informational
        if outcome.succeeded > 0 {
            var text = "已把 \(outcome.succeeded)/\(outcome.total) 种图片格式的默认打开方式设置为 MMP。"
            if !outcome.isInstalledInApplications {
                text += "\n\n建议把 MMP.app 拷贝到「应用程序」文件夹，否则系统可能在重启后丢失该设置。"
            }
            alert.messageText = "设置完成"
            alert.informativeText = text
        } else {
            alert.messageText = "设置未生效"
            alert.informativeText = "可以手动设置：在访达中右键一张图片 →「打开方式」→ 选择 MMP → 按住 Option 会变为「始终以此方式打开」。"
        }
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    // MARK: - Window

    private func makeWindowIfNeeded() {
        if window == nil { makeWindow() }
    }

    private func makeWindow() {
        let window = MMPWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.title = "MMP"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(calibratedWhite: 0.07, alpha: 1)
        window.minSize = NSSize(width: 480, height: 320)
        window.center()
        window.contentView = NSHostingView(rootView: ContentView().environmentObject(model))
        window.makeKeyAndOrderFront(nil)
        // 让窗口在鼠标只是移动（未点击）时也收到 mouseMoved，用于实时判断是否悬停在 OCR 文字上。
        window.acceptsMouseMovedEvents = true
        self.window = window
    }

    private func observeTitle() {
        titleCancellable = model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let name = self.model.fileName
                self.window?.title = name.isEmpty ? "MMP" : name
            }
    }

    // MARK: - Keyboard

    private func installKeyMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let handled = MainActor.assumeIsolated {
                self.handleKey(event)
            }
            return handled ? nil : event
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        // 只处理主窗口的按键；打开面板、弹窗等自己处理输入。
        guard event.window === window else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if mods.contains(.command), !mods.contains(.option), !mods.contains(.control) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "o":        openDocument(nil); return true
            case "=", "+":   model.zoomIn(); return true
            case "-":        model.zoomOut(); return true
            case "0":        model.resetZoom(); return true
            case "c":
                if model.hasOCRSelection {
                    model.copySelectedOCRText()
                    return true
                }
                return false
            default:         break
            }
        }
        // 方向键、空格、Esc 不响应带修饰键的组合（交给系统/菜单）。
        guard mods.isEmpty else { return false }

        switch event.keyCode {
        case 123: model.goToPrevious(); return true   // ←
        case 124: model.goToNext(); return true       // →
        case 126: model.zoomIn(); return true         // ↑
        case 125: model.zoomOut(); return true        // ↓
        case 49:                                      // 空格：动图播放/暂停
            guard model.isGIF else { return false }
            model.toggleGIFPlayback()
            return true
        case 53:                                      // esc：先清选区，再退出缩放、全屏、关窗口
            if model.hasOCRSelection {
                model.clearOCRSelection()
            } else if model.isZoomed {
                model.resetZoom()
            } else if window?.styleMask.contains(.fullScreen) == true {
                toggleFullScreen()
            } else {
                window?.performClose(nil)
            }
            return true
        default:  return false
        }
    }

    // MARK: - Scroll wheel & trackpad

    /// 光标位置换算成「以视图中心为原点、y 向下」的坐标，供缩放锚点使用。
    private func cursorPoint(_ event: NSEvent) -> CGPoint {
        guard let view = window?.contentView else { return .zero }
        let loc = event.locationInWindow
        return CGPoint(x: loc.x - view.bounds.midX, y: -(loc.y - view.bounds.midY))
    }

    private func installScrollMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            // 只响应手指/滚轮的直接滚动，忽略惯性（动量）阶段
            guard event.momentumPhase == [] else { return event }
            let handled = MainActor.assumeIsolated {
                self.handleScroll(event)
            }
            return handled ? nil : event
        }
    }

    private func handleScroll(_ event: NSEvent) -> Bool {
        guard model.hasImage else { return false }
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 16

        switch model.navigationMode {
        case .wheelZoom:
            guard dy != 0 else { return false }
            model.setZoom(model.zoomScale * exp(dy * 0.008), around: cursorPoint(event))
            return true

        case .wheelNavigate:
            // 触控板滚动是连续小量，累积过阈值才翻页；间歇太久则重新累积
            if event.timestamp - lastWheelTime > 0.6 { wheelAccumulator = 0 }
            lastWheelTime = event.timestamp
            wheelAccumulator += dy
            if abs(wheelAccumulator) >= 60 {
                let forward = wheelAccumulator < 0   // 向下滚 → 下一张
                wheelAccumulator = 0
                forward ? model.goToNext() : model.goToPrevious()
            }
            return true
        }
    }

    /// 触控板双指捏合缩放（两种模式下都可用）。
    private func installMagnifyMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            let handled = MainActor.assumeIsolated {
                guard self.model.hasImage else { return false }
                self.model.setZoom(self.model.zoomScale * (1 + event.magnification),
                                   around: self.cursorPoint(event))
                return true
            }
            return handled ? nil : event
        }
    }

    /// 鼠标在窗口内移动时，若 OCR 已就绪且未放大，实时根据指针是否落在文字行上
    /// 切换「拖背景移动窗口」。避免 SwiftUI 悬停状态在拖选后残留导致窗口拖不动。
    private func installMouseMoveMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            guard let self, event.window === self.window, let view = self.window?.contentView else { return event }
            let size = view.bounds.size
            let point = CGPoint(x: event.locationInWindow.x, y: size.height - event.locationInWindow.y)
            MainActor.assumeIsolated {
                self.updateBackgroundMovableForPointer(point, in: size)
            }
            return event
        }
    }

    private func updateBackgroundMovableForPointer(_ point: CGPoint, in size: CGSize) {
        guard model.hasImage, model.ocrState == .ready, !model.canPan else { return }
        let overText: Bool
        if let normalized = model.normalizedPoint(forViewPoint: point, in: size, requireInside: true) {
            overText = model.ocrTextHit(atNormalized: normalized)
        } else {
            overText = false
        }
        window?.isMovableByWindowBackground = !overText
    }

    // MARK: - Menu

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 MMP", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "设为默认看图软件…", action: #selector(setAsDefaultViewer(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "退出 MMP", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(NSMenuItem(title: "打开…", action: #selector(openDocument(_:)), keyEquivalent: "o"))
        fileMenu.addItem(.separator())
        let copyOCRItem = NSMenuItem(title: "复制选中文字", action: #selector(copySelectedOCRTextAction(_:)), keyEquivalent: "c")
        copyOCRItem.target = self
        fileMenu.addItem(copyOCRItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(NSMenuItem(title: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        let navMenuItem = NSMenuItem()
        let navMenu = NSMenu(title: "浏览")
        navMenu.addItem(NSMenuItem(title: "上一张", action: #selector(previousImage(_:)), keyEquivalent: ""))
        navMenu.addItem(NSMenuItem(title: "下一张", action: #selector(nextImage(_:)), keyEquivalent: ""))
        navMenu.addItem(.separator())
        navMenu.addItem(NSMenuItem(title: "播放 / 暂停（GIF）", action: #selector(toggleGIF(_:)), keyEquivalent: ""))
        navMenu.addItem(NSMenuItem(title: "上一帧（GIF）", action: #selector(previousFrame(_:)), keyEquivalent: ""))
        navMenu.addItem(NSMenuItem(title: "下一帧（GIF）", action: #selector(nextFrame(_:)), keyEquivalent: ""))
        navMenuItem.submenu = navMenu
        mainMenu.addItem(navMenuItem)

        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "显示")
        viewMenu.addItem(NSMenuItem(title: "放大", action: #selector(zoomIn(_:)), keyEquivalent: ""))
        viewMenu.addItem(NSMenuItem(title: "缩小", action: #selector(zoomOut(_:)), keyEquivalent: ""))
        viewMenu.addItem(NSMenuItem(title: "重置缩放", action: #selector(resetZoom(_:)), keyEquivalent: ""))
        viewMenu.addItem(.separator())
        let fullScreenItem = NSMenuItem(
            title: "切换全屏",
            action: #selector(toggleFullScreenAction(_:)),
            keyEquivalent: "f"
        )
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        fullScreenItem.target = self
        viewMenu.addItem(fullScreenItem)
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let settingsMenuItem = NSMenuItem()
        let settingsMenu = NSMenu(title: "设置")
        let modeA = NSMenuItem(title: NavigationMode.wheelZoom.title, action: #selector(selectWheelZoom(_:)), keyEquivalent: "")
        modeA.target = self
        let modeB = NSMenuItem(title: NavigationMode.wheelNavigate.title, action: #selector(selectWheelNavigate(_:)), keyEquivalent: "")
        modeB.target = self
        settingsMenu.addItem(modeA)
        settingsMenu.addItem(modeB)
        settingsMenu.addItem(.separator())
        let copyHeader = NSMenuItem(title: "点击图片标题时复制", action: nil, keyEquivalent: "")
        copyHeader.isEnabled = false
        settingsMenu.addItem(copyHeader)
        let copyFile = NSMenuItem(title: CopyContentMode.fileName.title, action: #selector(selectCopyFileName(_:)), keyEquivalent: "")
        copyFile.target = self
        let copyRelative = NSMenuItem(title: CopyContentMode.relativePath.title, action: #selector(selectCopyRelativePath(_:)), keyEquivalent: "")
        copyRelative.target = self
        let copyAbsolute = NSMenuItem(title: CopyContentMode.absolutePath.title, action: #selector(selectCopyAbsolutePath(_:)), keyEquivalent: "")
        copyAbsolute.target = self
        settingsMenu.addItem(copyFile)
        settingsMenu.addItem(copyRelative)
        settingsMenu.addItem(copyAbsolute)
        settingsMenu.delegate = self
        settingsMenuItem.submenu = settingsMenu
        mainMenu.addItem(settingsMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func previousImage(_ sender: Any?) { model.goToPrevious() }

    @objc private func nextImage(_ sender: Any?) { model.goToNext() }

    @objc private func toggleGIF(_ sender: Any?) { model.toggleGIFPlayback() }

    @objc private func previousFrame(_ sender: Any?) { model.stepGIF(by: -1) }

    @objc private func nextFrame(_ sender: Any?) { model.stepGIF(by: 1) }

    @objc private func zoomIn(_ sender: Any?) { model.zoomIn() }

    @objc private func zoomOut(_ sender: Any?) { model.zoomOut() }

    @objc private func resetZoom(_ sender: Any?) { model.resetZoom() }

    @objc private func selectWheelZoom(_ sender: Any?) { model.navigationMode = .wheelZoom }

    @objc private func selectWheelNavigate(_ sender: Any?) { model.navigationMode = .wheelNavigate }

    @objc private func selectCopyFileName(_ sender: Any?) { model.copyContentMode = .fileName }

    @objc private func selectCopyRelativePath(_ sender: Any?) { model.copyContentMode = .relativePath }

    @objc private func selectCopyAbsolutePath(_ sender: Any?) { model.copyContentMode = .absolutePath }

    @objc private func copySelectedOCRTextAction(_ sender: Any?) {
        model.copySelectedOCRText()
    }
}

// MARK: - 菜单项可用性

extension AppDelegate: NSMenuItemValidation {
    nonisolated func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if MainActor.assumeIsolated({ menuItem.action == #selector(copySelectedOCRTextAction(_:)) }) {
            return MainActor.assumeIsolated { model.hasOCRSelection }
        }
        return true
    }
}

// MARK: - 窗口：标题栏区域双击 → 全屏
// 隐藏标题栏（fullSizeContentView）后，系统默认把标题栏双击当作「缩放」；
// 这里在最顶部 26pt 的标题栏带内统一改为切换全屏（避开左上角红黄绿按钮，
// 也不覆盖下方从 26pt 处开始的窗口控件）。
// 其余区域的双击由 SwiftUI 的 TapGesture 处理。

private final class MMPWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, event.clickCount == 2,
           !styleMask.contains(.fullScreen) {
            let loc = event.locationInWindow
            if loc.y >= frame.height - 26, loc.x > 80 {
                AppDelegate.shared?.toggleFullScreen()
                return
            }
        }
        super.sendEvent(event)
    }
}

// MARK: - NSMenuDelegate（设置菜单的单选勾选）

extension AppDelegate: NSMenuDelegate {
    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "设置" else { return }
        MainActor.assumeIsolated {
            for item in menu.items {
                switch item.action {
                case #selector(selectWheelZoom(_:)):
                    item.state = model.navigationMode == .wheelZoom ? .on : .off
                case #selector(selectWheelNavigate(_:)):
                    item.state = model.navigationMode == .wheelNavigate ? .on : .off
                case #selector(selectCopyFileName(_:)):
                    item.state = model.copyContentMode == .fileName ? .on : .off
                case #selector(selectCopyRelativePath(_:)):
                    item.state = model.copyContentMode == .relativePath ? .on : .off
                case #selector(selectCopyAbsolutePath(_:)):
                    item.state = model.copyContentMode == .absolutePath ? .on : .off
                default:
                    break
                }
            }
        }
    }
}
