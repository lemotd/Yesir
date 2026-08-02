import AppKit
import ScreenCaptureKit
import Vision
import CoreGraphics

/// 引擎三：截图 + OCR 找按钮，然后合成鼠标点击。
///
/// 用于那些完全自绘、不暴露 AX 按钮的界面（部分 Electron / Flutter / 游戏化 UI）。
/// 代价是需要屏幕录制权限、会短暂移动鼠标，所以只作为前两个引擎之后的兜底手段；
/// 没拿到屏幕录制权限时由编排层直接跳过。
enum ScreenOCREngine {

    /// 单次最多分析几个窗口。
    private static let maxWindows = 3
    /// 窗口最小面积，过滤掉小浮层和状态栏窗口。
    private static let minWindowArea: CGFloat = 200 * 120

    static func scan(apps: [NSRunningApplication], rules: RuleSet) async -> [AllowCandidate] {
        guard CGPreflightScreenCaptureAccess() else { return [] }

        let targetPIDs = Set(apps.map { $0.processIdentifier })
        guard !targetPIDs.isEmpty else { return [] }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                true,
                onScreenWindowsOnly: true
            )
        } catch {
            ActivityLog.shared.log("OCR 引擎获取窗口列表失败：\(error.localizedDescription)", level: .warn)
            return []
        }

        let windows = content.windows
            .filter { window in
                guard let owner = window.owningApplication else { return false }
                guard targetPIDs.contains(owner.processID) else { return false }
                guard window.isOnScreen else { return false }
                let area = window.frame.width * window.frame.height
                return area >= minWindowArea
            }
            // 面积大的通常是主窗口，弹窗往上叠，优先看层级高的
            .sorted { $0.windowLayer > $1.windowLayer }
            .prefix(maxWindows)

        var candidates: [AllowCandidate] = []
        for window in windows {
            guard let owner = window.owningApplication else { continue }
            let app = apps.first { $0.processIdentifier == owner.processID }
            guard let image = await capture(window: window) else { continue }
            let found = await recognize(
                image: image,
                window: window,
                appName: app?.localizedName ?? owner.applicationName,
                bundleID: app?.bundleIdentifier ?? owner.bundleIdentifier,
                pid: owner.processID,
                rules: rules
            )
            candidates.append(contentsOf: found)
        }
        return candidates
    }

    // MARK: - 截图

    private static func capture(window: SCWindow) async -> CGImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * 2)
        config.height = Int(window.frame.height * 2)
        config.scalesToFit = true
        config.showsCursor = false
        config.captureResolution = .best

        do {
            return try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            return nil
        }
    }

    // MARK: - OCR

    private static func recognize(
        image: CGImage,
        window: SCWindow,
        appName: String,
        bundleID: String?,
        pid: pid_t,
        rules: RuleSet
    ) async -> [AllowCandidate] {

        // scan 本身运行在非主线程的 Task 上，这里同步跑 Vision 即可，
        // 免去跨线程传递非 Sendable 的 VNRequest。
        let pieces = recognizePieces(in: image)
        guard !pieces.isEmpty else { return [] }

        var result: [AllowCandidate] = []
        for piece in pieces {
            guard MatchRules.isAllowTitle(piece.text, phrases: rules.allowPhrases) else { continue }

            // 上下文：垂直方向 ±25% 范围内的所有文字
            let context = pieces
                .filter { abs($0.box.midY - piece.box.midY) < 0.25 }
                .map { $0.text }
                .joined(separator: " ")

            let screenPoint = toScreenPoint(normalized: piece.box, window: window)
            result.append(AllowCandidate(
                source: .ocr,
                element: nil,
                label: piece.text,
                frame: CGRect(x: screenPoint.x - 1, y: screenPoint.y - 1, width: 2, height: 2),
                contextText: context,
                appName: appName,
                bundleID: bundleID,
                pid: pid,
                keystroke: nil
            ))
        }
        return result
    }

    /// 一段识别出的文字及其归一化位置（Vision 坐标系，原点左下）。
    private struct Piece {
        let text: String
        let box: CGRect
    }

    private static func recognizePieces(in image: CGImage) -> [Piece] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // 按钮上是短词，语言纠正只会把 Allow 改成别的
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US", "zh-Hans"]
        request.minimumTextHeight = 0.008

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results else { return [] }
        return observations.compactMap { obs in
            guard let top = obs.topCandidates(1).first, top.confidence > 0.45 else { return nil }
            return Piece(text: top.string, box: obs.boundingBox)
        }
    }

    /// Vision 归一化坐标（左下原点，相对窗口截图）→ CoreGraphics 全局坐标（左上原点）。
    private static func toScreenPoint(normalized box: CGRect, window: SCWindow) -> CGPoint {
        let frame = window.frame  // 已是 CG 全局坐标，左上原点
        let x = frame.origin.x + box.midX * frame.width
        let y = frame.origin.y + (1.0 - box.midY) * frame.height
        return CGPoint(x: x, y: y)
    }

    // MARK: - 点击

    /// 在指定全局坐标点一下，然后把光标放回原处。
    ///
    /// 目标进程不在前台时先激活它：非前台窗口收到的第一次点击通常只被用来激活窗口，
    /// 按钮本身不会响应（Electron 窗口默认就是这个行为）。不激活就会陷入
    /// "每轮都点、每轮都没反应" 的空转，把动作配额白白烧掉。
    static func click(at point: CGPoint, pid: pid_t) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
        let originalLocation = CGEvent(source: nil)?.location

        if let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
            app.activate()
            // 给窗口切换留出时间，否则点击还是落在旧的前台窗口上
            usleep(180_000)
        }

        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                 mouseCursorPosition: point, mouseButton: .left),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                               mouseCursorPosition: point, mouseButton: .left) else {
            return false
        }

        move.post(tap: .cghidEventTap)
        // 自绘按钮往往要先进入 hover 才认这一下点击，间隔给足
        usleep(60_000)
        down.post(tap: .cghidEventTap)
        usleep(40_000)
        up.post(tap: .cghidEventTap)

        // 还回鼠标位置，避免打断用户正在做的事
        if let originalLocation {
            usleep(30_000)
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                    mouseCursorPosition: originalLocation, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
        return true
    }
}
