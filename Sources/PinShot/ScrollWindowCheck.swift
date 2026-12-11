import AppKit

/// Opt-in desktop integration check. Only capture the generated test page.
@MainActor
enum ScrollWindowCheck {
    static func run() async -> Bool {
        guard let screen = NSScreen.main else { return false }
        let model = AppModel.shared
        let frame = screen.visibleFrame.integral
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.setFrame(frame, display: false)
        window.level = .floating
        window.isOpaque = true
        window.backgroundColor = .white
        let page = NSView(frame: NSRect(origin: .zero, size: CGSize(width: frame.width, height: frame.height * 2)))
        for i in 0..<Int(page.frame.height / 32) {
            let line = NSTextField(labelWithString: "PinShot   \(i)   " + String(repeating: "■", count: i % 29 + 1))
            line.textColor = .black
            line.frame = CGRect(x: 20, y: page.frame.height - CGFloat(i+1)*32, width: 600, height: 28)
            page.addSubview(line)
        }
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: frame.size))
        scroll.backgroundColor = .white
        scroll.documentView = page
        window.contentView = scroll
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        for (large, cancel) in [(false, false), (true, false), (false, true)] {
            let rect = large ? frame.insetBy(dx: 12, dy: 12) :
                CGRect(x: frame.minX + 8, y: frame.midY - 160, width: 510, height: 320)
            let start = frame.height / 2
            scroll.contentView.scroll(to: CGPoint(x: 0, y: start))
            try? await Task.sleep(for: .milliseconds(300))
            let task = Task { await model.captureAndChooseAction() }
            guard let overlay = await waitForWindow("SmartSelectionPanel", screen: screen),
                  let view = overlay.contentView else { print("FAIL overlay"); return false }
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                let point = type == .leftMouseDown ? rect.origin : CGPoint(x: rect.maxX, y: rect.maxY)
                guard let event = NSEvent.mouseEvent(with: type, location: overlay.convertPoint(fromScreen: point),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: overlay.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return false }
                switch type {
                case .leftMouseDown: view.mouseDown(with: event)
                case .leftMouseDragged: view.mouseDragged(with: event)
                default: view.mouseUp(with: event)
                }
            }
            guard let chooser = await waitForWindow("CaptureActionChooserPanel"),
                  let first = model.latestCapture,
                  click("滚动截图", in: chooser) else { print("FAIL chooser", model.statusMessage); return false }
            guard let panel = await waitForWindow("NSPanel", controls: true) else {
                print("FAIL no controls", large, model.statusMessage)
                return false
            }
            guard panel.screen == screen else { print("FAIL wrong display"); return false }
            guard !panel.isOpaque, panel.backgroundColor == .clear,
                  let surface = panel.contentView as? NSVisualEffectView,
                  (surface.layer?.cornerRadius ?? 0) > 0,
                  let status = surface.subviews.compactMap({ $0 as? NSTextField }).first,
                  surface.bounds.contains(status.frame),
                  status.intrinsicContentSize.width <= status.frame.width else {
                print("FAIL scrolling panel background or status layout")
                return false
            }
            print("PASS controls", large, panel.frame, rect)
            if cancel {
                guard click("取消", in: panel) else { return false }
                await task.value
                guard !panel.isVisible && model.captures.isEmpty else { return false }
                print("PASS cancelled without leftover pins")
                continue
            }
            guard let finish = button("完成", in: panel.contentView),
                  let preview = panel.contentView?.subviews.compactMap({ $0 as? ScrollPreview }).first else { return false }
            for _ in 0..<60 where !finish.isEnabled { try? await Task.sleep(for: .milliseconds(50)) }
            guard finish.isEnabled else { print("FAIL preparing"); return false }
            for (offset, growth) in [(-96, 96), (0, 96), (96, 192), (0, 192), (-144, 240)] {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: start - CGFloat(offset)))
                scroll.reflectScrolledClipView(scroll.contentView)
                let expected = first.cgImage.height + Int(CGFloat(growth) * screen.backingScaleFactor)
                try? await Task.sleep(for: .milliseconds(500))
                for _ in 0..<60 {
                    if preview.pieces.reduce(0, { $0 + $1.height }) == expected { break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard preview.pieces.reduce(0, { $0 + $1.height }) == expected else {
                    print("FAIL preview height", expected, preview.pieces.map(\.height), scroll.contentView.bounds)
                    return false
                }
                print("PASS preview height", expected)
            }
            guard click("完成", in: panel) else { print("FAIL finish button"); return false }
            // A remote desktop can deliver the last scroll after the click.
            if !large {
                try? await Task.sleep(for: .milliseconds(120))
                scroll.contentView.scroll(to: CGPoint(x: 0, y: start + 176))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            await task.value
            let expectedGrowth: CGFloat = large ? 240 : 272
            guard model.captures.count == 1, let output = model.latestCapture,
                  abs(output.originalRect.height - first.originalRect.height - expectedGrowth) < 1 else {
                print("FAIL output", model.latestCapture?.originalRect.height ?? 0, model.statusMessage)
                return false
            }
            print("PASS stitched", first.cgImage.height, output.cgImage.height)
            model.removeCapture(output)
        }
        return true
    }

    private static func waitForWindow(_ name: String, screen: NSScreen? = nil, controls: Bool = false) async -> NSWindow? {
        for _ in 0..<100 {
            if let window = NSApp.windows.first(where: {
                $0.isVisible && (screen == nil || screen == $0.screen) &&
                (controls ? button("完成", in: $0.contentView) != nil : String(describing: type(of: $0)) == name)
            }) {
                window.contentView?.layoutSubtreeIfNeeded()
                return window
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return nil
    }

    private static func button(_ title: String, in view: NSView?) -> NSButton? {
        if let b = view as? NSButton, b.attributedTitle.string == title { return b }
        for child in view?.subviews ?? [] {
            if let found = button(title, in: child) { return found }
        }
        return nil
    }

    private static func click(_ title: String, in window: NSWindow) -> Bool {
        guard let root = window.contentView, let b = button(title, in: root) else { return false }
        let frame = b.convert(b.bounds, to: root)
        print("Button", title, frame, root.bounds)
        if title == "滚动截图" && frame.height < 40 { return false }
        guard !frame.isEmpty, root.hitTest(CGPoint(x: frame.midX, y: frame.midY)) === b else { return false }
        b.performClick(nil)
        return true
    }
}
