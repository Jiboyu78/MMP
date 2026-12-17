import Foundation
import AppKit
import UniformTypeIdentifiers

// Headless check of the pieces that carry most of the risk:
//   1. FolderScanner - which files in a folder count as images, and in what order
//   2. ImageLoading  - do the common + extra formats actually decode, at the right size
//   3. Animated images - multi-frame GIF/APNG/WebP are detected
//   4. PathFormatter - relative path output for the title-copy feature
// Usage: SelfTest <folder>

@main
enum SelfTest {
    static func main() {
        let folder = CommandLine.arguments.count > 1
            ? CommandLine.arguments[1]
            : "/tmp/mmptest"
        let budget = 2000

        print("=== 扫描目录: \(folder) ===")
        let found = FolderScanner.imageFiles(in: URL(fileURLWithPath: folder))
        found.forEach { print("  [图]   \($0.lastPathComponent)") }

        let all = (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: folder),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        all.filter { !found.contains($0) }
            .forEach { print("  [跳过] \($0.lastPathComponent)（非图片或无法识别类型）") }

        print("\n=== 解码测试 (maxPixelSize = \(budget)) ===")
        var failures = 0
        for url in found {
            let result = ImageLoading.load(url: url, maxPixelSize: budget)
            let name = url.lastPathComponent.padding(toLength: 18, withPad: " ", startingAt: 0)
            guard let decoded = result.decodedPixelSize else {
                print("  ❌ \(name) \(result.errorText ?? "未知错误")")
                failures += 1
                continue
            }
            let original = result.pixelSize ?? .zero
            let maxSide = max(original.width, original.height)
            // 矢量图（SVG/SVGZ）按解码预算栅格化，允许超过其固有尺寸，只要不超过预算即可
            let ext = url.pathExtension.lowercased()
            let isVector = ["svg", "svgz"].contains(ext) || url.lastPathComponent.lowercased().hasSuffix(".svg.gz")
            let expected = isVector ? CGFloat(budget) : min(maxSide, CGFloat(budget))
            let actual = max(decoded.width, decoded.height)
            let ok = actual <= expected + 1
            let animNote = result.animationFrames.map { "  [动图 \($0.count) 帧]" } ?? ""
            print("  \(ok ? "✅" : "❌") \(name) 原始 \(Int(original.width))×\(Int(original.height))  →  解码 \(Int(decoded.width))×\(Int(decoded.height))\(isVector ? "（矢量栅格化）" : "")\(animNote)")
            if !ok {
                print("     期望最长边 ≤ \(Int(expected))，实际 \(Int(actual))")
                failures += 1
            }
        }

        print("\n=== 排序（访达风格自然序）===")
        print("  " + found.map { $0.lastPathComponent }.joined(separator: "  →  "))

        print("\n=== 路径格式化 ===")
        let home = URL(fileURLWithPath: "/Users/demo")
        let cases: [(String, String)] = [
            ("/Users/demo/Pictures/photo.png", "Pictures/photo.png"),
            ("/Users/demo/photo.png", "photo.png"),
            ("/Volumes/Data/photo.png", "../../Volumes/Data/photo.png")
        ]
        for (input, expected) in cases {
            let actual = PathFormatter.relativePath(for: URL(fileURLWithPath: input), relativeTo: home)
            let ok = actual == expected
            print("  \(ok ? "✅" : "❌") \(input) → \(actual)")
            if !ok {
                print("     期望 \(expected)")
                failures += 1
            }
        }

        print("\n=== OCR 文本几何 ===")
        failures += runOCRGeometryTests()

        print(failures == 0 ? "\n全部通过" : "\n失败 \(failures) 项")
        exit(failures == 0 ? 0 : 1)
    }

    private static func makeLine(id: Int, text: String, rect: CGRect) -> OCRLine {
        let count = max(text.count, 1)
        let width = rect.width / CGFloat(count)
        let rects = (0..<count).map { i in
            CGRect(x: rect.minX + CGFloat(i) * width, y: rect.minY, width: width, height: rect.height)
        }
        return OCRLine(id: id, text: text, rect: rect, charRects: rects)
    }

    private static func runOCRGeometryTests() -> Int {
        var failures = 0
        func check(_ ok: Bool, _ name: String, _ detail: String = "") {
            print("  \(ok ? "✅" : "❌") \(name)\(detail.isEmpty ? "" : " → \(detail)")")
            if !ok { failures += 1 }
        }

        let line0 = makeLine(id: 0, text: "Hello world", rect: CGRect(x: 0.10, y: 0.10, width: 0.55, height: 0.10))
        let line1 = makeLine(id: 1, text: "第二行测试", rect: CGRect(x: 0.10, y: 0.25, width: 0.40, height: 0.10))
        let lines = [line0, line1]

        check(OCRTextGeometry.lineIndex(containing: CGPoint(x: 0.10, y: 0.15), lines: lines) == 0, "命中行 0")
        check(OCRTextGeometry.lineIndex(containing: CGPoint(x: 0.30, y: 0.30), lines: lines) == 1, "命中行 1")
        check(OCRTextGeometry.lineIndex(containing: CGPoint(x: 0.80, y: 0.80), lines: lines) == nil, "行外不命中")

        let position = OCRTextGeometry.nearestPosition(to: CGPoint(x: 0.40, y: 0.15), lines: lines)
        check(position?.line == 0, "最近行吸附", "\(String(describing: position))")
        check(OCRTextGeometry.charBoundary(for: 0.10, in: line0) == 0, "行首字符边界为 0")
        check(OCRTextGeometry.charBoundary(for: 0.90, in: line0) == line0.characterCount, "行尾字符边界为字符数")

        let single = OCRTextGeometry.selection(
            anchor: OCRTextPosition(line: 0, char: 0),
            focus: OCRTextPosition(line: 0, char: 5)
        )
        check(OCRTextGeometry.selectionText(single, lines: lines) == "Hello", "单行选区文本",
              OCRTextGeometry.selectionText(single, lines: lines))

        let merged = OCRTextGeometry.selection(
            anchor: OCRTextPosition(line: 1, char: 2),
            focus: OCRTextPosition(line: 0, char: 6)
        )
        let mergedText = OCRTextGeometry.selectionText(merged, lines: lines)
        check(mergedText == "world\n第二", "跨行选区自动正序并用换行连接", mergedText)

        let mergedRects = OCRTextGeometry.selectionRects(merged, lines: lines)
        check(mergedRects.count == 2 && mergedRects.allSatisfy { $0.width > 0 && $0.height > 0 },
              "跨行高亮每行合并为一个矩形", "\(mergedRects.count) 个")

        let word = OCRTextGeometry.wordRange(in: line0, atChar: 7)
        check(word == 6..<11, "英文双击整词", "\(String(describing: word))")

        let empty = OCRTextGeometry.selection(
            anchor: OCRTextPosition(line: 0, char: 3),
            focus: OCRTextPosition(line: 0, char: 3)
        )
        check(empty.isEmpty && OCRTextGeometry.selectionText(empty, lines: lines).isEmpty
              && OCRTextGeometry.selectionRects(empty, lines: lines).isEmpty,
              "空选区无文本无高亮")

        return failures
    }
}
