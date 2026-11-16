import AppKit

@MainActor
enum AnnotationEditingChecks {
    static func run() -> Bool {
        var failures: [String] = []
        func expect(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }

        // Exercise real drawing into memory; no window or screen interaction is needed.
        for scale: CGFloat in [0.5, 1, 2] {
            let size = CGSize(width: 200 * scale, height: 200 * scale)
            let view = AnnotationDrawingView(frame: CGRect(origin: .zero, size: size))
            view.baseImageSize = CGSize(width: 200, height: 200)
            view.annotations = [ImageAnnotation(
                kind: .arrow(start: CGPoint(x: 0.2, y: 0.5), end: CGPoint(x: 0.8, y: 0.5)),
                color: .red, lineWidth: 2
            )]
            let pixels = 400
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            bitmap.size = size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            let centerColumn = (0..<pixels).filter { (bitmap.colorAt(x: 160, y: $0)?.alphaComponent ?? 0) > 0.5 }
            expect(centerColumn.count == 4, "Arrow shaft keeps its original width at scale \(scale)")
            // With a 14-point head, the upper wing crosses this pixel at every zoom.
            expect((bitmap.colorAt(x: 298, y: 188)?.alphaComponent ?? 0) > 0.1,
                   "Arrow head matches the export formula at scale \(scale)")
        }

        for (existing, commit) in [(true, true), (false, true), (true, false), (false, false)] {
            let view = AnnotationDrawingView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
            view.baseImageSize = view.bounds.size
            view.tool = .text
            let original = ImageAnnotation(
                kind: .text(content: "fixture", origin: CGPoint(x: 0.25, y: 0.5)),
                color: .red, lineWidth: 3
            )
            view.annotations = existing ? [original] : []
            var deleted: [UUID] = []
            var appended: [ImageAnnotation] = []
            var updated: [ImageAnnotation] = []
            view.onDeleteAnnotation = { deleted.append($0) }
            view.onAppendAnnotation = { appended.append($0) }
            view.onUpdateAnnotation = { updated.append($0) }
            let event = NSEvent.mouseEvent(
                with: .leftMouseDown, location: CGPoint(x: 105, y: 155), modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                clickCount: existing ? 2 : 1, pressure: 1
            )!
            view.mouseDown(with: event)
            guard let field = view.subviews.compactMap({ $0 as? NSTextField }).first else {
                failures.append("Text editor opens for existing=\(existing)")
                continue
            }
            field.stringValue = "   "
            _ = view.control(field, textView: NSTextView(), doCommandBy: commit
                ? #selector(NSResponder.insertNewline(_:)) : #selector(NSResponder.cancelOperation(_:)))
            expect(deleted == (existing && commit ? [original.id] : []),
                   "Empty text deletion respects existing=\(existing), commit=\(commit)")
            expect(appended.isEmpty && updated.isEmpty, "Empty or cancelled text never appends or overwrites")
            if !commit && existing {
                expect(view.annotations == [original], "Cancel preserves the original annotation")
            }
        }
        return CheckSupport.finish(failures: failures,
                                   successMessage: "ANNOTATION EDITING CHECKS PASSED",
                                   failureMessage: "ANNOTATION EDITING CHECKS FAILED")
    }
}
