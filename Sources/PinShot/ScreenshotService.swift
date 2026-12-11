import AppKit
import Foundation
@preconcurrency import ScreenCaptureKit

struct CapturedSelection {
    let image: NSImage
    let cgImage: CGImage
    let appKitRect: CGRect
}

enum ScreenshotError: LocalizedError {
    case permissionMissing
    case captureFailed(String)
    case imageLoadFailed

    var errorDescription: String? {
        switch self {
        case .permissionMissing:
            return "系统未识别当前 PinShot 的录屏授权。请在系统设置中允许此版本录制屏幕，再退出并重新打开 PinShot。"
        case .captureFailed(let detail):
            return "截图失败：" + detail
        case .imageLoadFailed:
            return "Failed to load captured image"
        }
    }
}

@MainActor
final class ScreenshotService {
    private let selectionService = SmartSelectionOverlayService()

    func captureUserSelection() async throws -> CapturedSelection? {
        guard let appKitRect = await selectionService.selectRegion() else {
            return nil
        }
        return try await capture(rect: appKitRect)
    }

    func captureScrolling(isCurrent: () -> Bool) async throws -> CapturedSelection? {
        guard let rect = await selectionService.selectRegion(), isCurrent() else { return nil }
        return try await captureScrolling(from: capture(rect: rect), isCurrent: isCurrent)
    }

    func captureScrolling(from first: CapturedSelection, isCurrent: () -> Bool) async throws -> CapturedSelection? {
        guard isCurrent() else { return nil }
        let rect = first.appKitRect
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(rect) }),
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            throw ScreenshotError.captureFailed("请在一块屏幕内框选滚动区域。")
        }
        let controls = ScrollCaptureControls()
        controls.label.stringValue = "正在准备滚动截图…"
        controls.show(near: rect, on: screen)
        defer { controls.panel.orderOut(nil) }
        // Let the old pin and action bar finish leaving the compositor.
        try await Task.sleep(for: .milliseconds(300))
        guard controls.result != false, isCurrent() else { return nil }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == id }),
              let hud = content.windows.first(where: { $0.windowID == controls.panel.windowNumber }) else {
            throw ScreenshotError.captureFailed("无法获取截图窗口，请重新框选。")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [hud])
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY,
                                   width: rect.width, height: rect.height)
        config.width = first.cgImage.width
        config.height = first.cgImage.height
        config.showsCursor = false
        // Use one capture pipeline for the baseline and subsequent frames.
        let baseline = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        var stitch = try ScrollStrip(baseline)
        controls.preview.pieces = stitch.pieces
        guard controls.result == nil, isCurrent() else { return nil }
        controls.ready()
        var nextCapture = ContinuousClock.now.advanced(by: .milliseconds(65))
        while controls.result == nil && isCurrent() {
            if stitch.reachedLimit {
                controls.label.stringValue = "已到长度上限，请点完成"
                try await Task.sleep(for: .milliseconds(65))
                continue
            }
            try await Task.sleep(until: nextCapture, clock: .continuous)
            guard controls.result == nil, isCurrent() else { break }
            let started = ContinuousClock.now
            let frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard controls.result != false, isCurrent() else { break }
            let previousHeight = stitch.height
            let accepted = try stitch.append(frame)
            if stitch.height != previousHeight { controls.preview.pieces = stitch.pieces }
            guard controls.result == nil else { break }
            if accepted {
                if stitch.reachedLimit {
                    controls.label.stringValue = "已到长度上限，请点完成"
                } else if stitch.remainingHeight < baseline.height {
                    controls.label.stringValue = "还可截 \(stitch.remainingHeight) 像素"
                } else if stitch.height == baseline.height {
                    controls.label.stringValue = "请在选区内向上或向下滚动"
                } else if stitch.isRevisiting {
                    controls.label.stringValue = "这段已截取，继续滚动即可"
                } else {
                    controls.label.stringValue = "已截取 \(stitch.height) 像素"
                }
            } else {
                controls.label.stringValue = "请稍停或往回滚一点"
            }
            // During motion, include capture/processing time in the interval.
            nextCapture = stitch.height == previousHeight && accepted
                ? ContinuousClock.now.advanced(by: .milliseconds(65))
                : max(started.advanced(by: .milliseconds(65)), ContinuousClock.now.advanced(by: .milliseconds(10)))
        }
        guard controls.result == true, isCurrent() else { return nil }
        if !stitch.reachedLimit {
            // Allow a delayed remote refresh. A failed final read must not
            // discard the already verified preview.
            let owner = NSWorkspace.shared.frontmostApplication?.processIdentifier
            try await Task.sleep(for: .milliseconds(165))
            guard controls.result == true, isCurrent() else { return nil }
            if owner == NSWorkspace.shared.frontmostApplication?.processIdentifier,
               let last = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
               controls.result == true, isCurrent(), !Task.isCancelled,
               owner == NSWorkspace.shared.frontmostApplication?.processIdentifier {
                _ = try? stitch.append(last)
            }
        }
        guard controls.result == true, isCurrent(), !Task.isCancelled else { return nil }
        let cg = try stitch.image()
        let height = rect.height * CGFloat(cg.height) / CGFloat(first.cgImage.height)
        let area = CGRect(x: rect.minX, y: rect.maxY-height, width: rect.width, height: height)
        return CapturedSelection(image: NSImage(cgImage: cg, size: area.size), cgImage: cg, appKitRect: area)
    }

    private func capture(rect appKitRect: CGRect) async throws -> CapturedSelection {
        let temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PinShot-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        try? await Task.sleep(for: .milliseconds(80))
        let quartzRect = ScreenCoordinateConverter.appKitToQuartz(appKitRect).integral
        let (status, detail) = try await runRegionCapture(rect: quartzRect, to: temporaryURL)

        guard status == 0, FileManager.default.fileExists(atPath: temporaryURL.path) else {
            if !CGPreflightScreenCaptureAccess() {
                if !CGRequestScreenCaptureAccess() { throw ScreenshotError.permissionMissing }
            }
            throw ScreenshotError.captureFailed(detail.isEmpty
                ? "系统没有生成图片（退出码 \(status)），请在单个显示器内重新框选。"
                : detail)
        }
        guard let image = NSImage(contentsOf: temporaryURL), let cgImage = image.cgImage else {
            throw ScreenshotError.imageLoadFailed
        }

        return CapturedSelection(
            image: NSImage(cgImage: cgImage, size: appKitRect.size),
            cgImage: cgImage,
            appKitRect: appKitRect
        )
    }

    private func runRegionCapture(rect: CGRect, to url: URL) async throws -> (Int32, String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = [
                "-x",
                "-R\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))",
                url.path
            ]
            let errors = Pipe()
            process.standardError = errors
            process.terminationHandler = {
                let data = errors.fileHandleForReading.readDataToEndOfFile()
                let detail = String(decoding: data.prefix(512), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: ($0.terminationStatus, detail))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

enum ScreenCoordinateConverter {
    static var primaryScreenTop: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }

    static func appKitToQuartz(_ rect: CGRect) -> CGRect {
        appKitToQuartz(rect, primaryScreenTop: primaryScreenTop)
    }

    static func appKitToQuartz(_ rect: CGRect, primaryScreenTop: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenTop - rect.maxY, width: rect.width, height: rect.height)
    }

    static func quartzToAppKit(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenTop - rect.maxY, width: rect.width, height: rect.height)
    }
}

extension CGRect {
    var nonEmptySelection: CGRect? {
        let value = standardized
        guard value.width > 1, value.height > 1 else { return nil }
        return value
    }
}
