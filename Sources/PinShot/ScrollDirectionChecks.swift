import AppKit

@MainActor
enum ScrollDirectionChecks {
    static func run(failures: inout [String]) {
        do {
            let page = NSImage(size: NSSize(width: 512, height: 1024))
            page.lockFocus()
            NSColor.white.setFill()
            NSRect(origin: .zero, size: page.size).fill()
            for row in 0..<40 {
                let line = "Row \(row)   " + String(repeating: "Test ", count: 1 + (row * 7) % 9)
                (line as NSString).draw(at: CGPoint(x: 15 + row % 6 * 9, y: row * 25),
                                       withAttributes: [.font: NSFont.systemFont(ofSize: 15),
                                                        .foregroundColor: NSColor.black])
            }
            page.unlockFocus()
            guard let source = page.cgImage else { throw ScreenshotError.imageLoadFailed }
            for (width, expectedHeight) in [(1_000, 48_000), (1_920, 37_500), (2_560, 28_125)] {
                guard let context = CGContext(data: nil, width: width, height: 64, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
                      let image = context.makeImage() else { throw ScreenshotError.imageLoadFailed }
                let strip = try ScrollStrip(image)
                CheckSupport.expect(strip.height + strip.remainingHeight == expectedHeight,
                                    "Long capture at \(width) px wide stops at \(expectedHeight) px",
                                    failures: &failures)
            }
            func slice(_ y: Int, _ height: Int = 320, quality: Double? = nil) throws -> CGImage {
                guard let part = source.cropping(to: CGRect(x: 0, y: y, width: source.width, height: height))
                else { throw ScreenshotError.imageLoadFailed }
                guard let quality else { return part }
                let bitmap = NSBitmapImageRep(cgImage: part)
                guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]),
                      let decoded = NSBitmapImageRep(data: data)?.cgImage else { throw ScreenshotError.imageLoadFailed }
                return decoded
            }

            var exact = try ScrollStrip(slice(200))
            var heights = [Int]()
            for y in [110, 160, 245, 130, 70] {
                _ = try exact.append(slice(y))
                heights.append(exact.height)
            }
            let actual = try exact.image()
            let reference = try ScrollStrip(slice(70, 495)).image()
            CheckSupport.expect(heights == [410, 410, 455, 455, 495] &&
                                actual.dataProvider?.data as Data? == reference.dataProvider?.data as Data?,
                                "Reverse scrolling preserves every row once and in order", failures: &failures)
            var smallSteps = try ScrollStrip(slice(0, 600))
            for y in stride(from: 50, through: 400, by: 50) {
                _ = try smallSteps.append(slice(y, 600))
            }
            let joined = try smallSteps.image()
            let original = try ScrollStrip(slice(0, 1000)).image()
            CheckSupport.expect(smallSteps.pieces.count <= 3 &&
                                joined.dataProvider?.data as Data? == original.dataProvider?.data as Data?,
                                "Small scrolls share a seam without altering the document", failures: &failures)
            for (start, end, expectedY) in [(100, 200, 100), (200, 100, 118)] {
                var limited = try ScrollStrip(slice(start, 600), maximumHeight: 682)
                let accepted = try limited.append(slice(end, 600))
                let stopped = try !limited.append(slice(start, 600))
                let actual = try limited.image()
                let expected = try ScrollStrip(slice(expectedY, 682)).image()
                CheckSupport.expect(accepted && stopped && limited.reachedLimit && limited.height == 682 &&
                                    actual.dataProvider?.data as Data? == expected.dataProvider?.data as Data?,
                                    "Final 82 rows are preserved in order at the limit from \(start)", failures: &failures)
            }
            var remote = try ScrollStrip(slice(200, quality: 0.71))
            _ = try remote.append(slice(200, quality: 0.46))
            _ = try remote.append(slice(640, quality: 0.6))
            CheckSupport.expect(remote.height == 320, "Static re-encoding and unrelated frames add no rows", failures: &failures)
            _ = try remote.append(slice(283, quality: 0.52))
            CheckSupport.expect(remote.height == 403, "JPEG-compressed scroll appends the correct distance", failures: &failures)
            _ = try remote.append(slice(167, quality: 0.66))
            CheckSupport.expect(remote.height == 436, "JPEG reverse scroll extends only the missing top", failures: &failures)
            try checkFixedRegions(failures: &failures)
        } catch {
            failures.append("Scroll fixture failed: " + error.localizedDescription)
        }
    }

    private static func checkFixedRegions(failures: inout [String]) throws {
        // Two scrolling columns, a fixed sidebar and fixed 60px toolbars.
        func frame(_ left: Int, _ middle: Int, height: Int = 600, bar: Int = 60,
                   pane: Range<Int> = 0..<256, jpeg: Double? = nil) throws -> CGImage {
            let width = 384
            guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
                  let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw ScreenshotError.imageLoadFailed }
            for y in 0..<height {
                for x in 0..<width {
                    let fixed = y < bar || y >= height - bar || !pane.contains(x)
                    let row = fixed ? (y >= height - bar ? y - height : y) : y + (x < 128 ? left : middle)
                    let key = UInt32(truncatingIfNeeded: row * 317 + x / 8) &* 2654435761
                    bytes[y * width + x] = UInt8(truncatingIfNeeded: (key ^ (key >> 11)) >> 16)
                }
            }
            guard let image = ctx.makeImage() else { throw ScreenshotError.imageLoadFailed }
            guard let jpeg else { return image }
            guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: jpeg]),
                  let decoded = NSBitmapImageRep(data: data)?.cgImage else { throw ScreenshotError.imageLoadFailed }
            return decoded
        }
        var strip = try ScrollStrip(frame(100, 100))
        _ = try strip.append(frame(200, 0))
        _ = try strip.append(frame(400, 100))
        CheckSupport.expect(strip.height == 600, "Conflicting panes and isolated movement cannot extend a page", failures: &failures)
        var heights = [Int]()
        for offset in [400, 100, 0] {
            _ = try strip.append(frame(offset, offset))
            heights.append(strip.height)
        }
        CheckSupport.expect(heights == [900, 900, 1000], "Fixed desktop chrome must not hide 300px of scrolling", failures: &failures)
        func body(_ image: CGImage) throws -> Data? {
            guard let crop = image.cropping(to: CGRect(x: 0, y: 0, width: 256, height: image.height)) else { return nil }
            return try ScrollStrip(crop).image().dataProvider?.data as Data?
        }
        let actual = try body(strip.image())
        let expected = try body(frame(0, 0, height: 1000))
        CheckSupport.expect(actual != nil && actual == expected, "Fixed toolbars appear only once and scroll rows stay ordered", failures: &failures)
        var compressed = try ScrollStrip(frame(100, 100, jpeg: 0.78))
        _ = try compressed.append(frame(100, 100, jpeg: 0.64))
        _ = try compressed.append(frame(400, 400, jpeg: 0.68))
        CheckSupport.expect(compressed.height == 900, "Re-encoded scroll with fixed panes grows by 300px", failures: &failures)
        for (bar, step) in [(110, 100), (60, 350)] {
            var fast = try ScrollStrip(frame(0, 0, bar: bar))
            _ = try fast.append(frame(step, step, bar: bar))
            let output = try body(fast.image())
            let target = try body(frame(0, 0, height: 600 + step, bar: bar))
            CheckSupport.expect(output != nil && output == target,
                                "No missing rows with \(bar)px toolbars and \(step)px movement", failures: &failures)
        }
        for (from, to) in [(551, 600), (449, 400), (575, 601)] {
            var lastStep = try ScrollStrip(frame(from, from, bar: 110))
            _ = try lastStep.append(frame(to, to, bar: 110))
            let output = try body(lastStep.image())
            let first = min(from, to)
            let target = try body(frame(first, first, height: 600 + abs(from - to), bar: 110))
            CheckSupport.expect(output != nil && output == target,
                                "Short final step under tall toolbars from \(from) to \(to)", failures: &failures)
        }
        let pane = 42..<205
        var split = try ScrollStrip(frame(0, 0, pane: pane))
        for y in [100, 300, 100, 0] { _ = try split.append(frame(y, y, pane: pane)) }
        CheckSupport.expect(split.height == 900, "A narrow scrolling document between fixed panes stays aligned", failures: &failures)

        // A fixed low-contrast badge at the old midpoint must not be sliced
        // through. The seam should move to a matching gap in either direction.
        func marked(_ offset: Int) throws -> CGImage {
            let page = try frame(offset, offset, bar: 0, pane: 0..<384)
            guard let ctx = CGContext(data: nil, width: 384, height: 600, bitsPerComponent: 8,
                                      bytesPerRow: 384, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { throw ScreenshotError.imageLoadFailed }
            ctx.draw(page, in: CGRect(x: 0, y: 0, width: 384, height: 600))
            ctx.setFillColor(gray: 0.2, alpha: 1)
            ctx.fill(CGRect(x: 100, y: 241, width: 90, height: 18))
            ctx.setFillColor(gray: 0.35, alpha: 1)
            ctx.fill(CGRect(x: 100, y: 341, width: 90, height: 18))
            guard let result = ctx.makeImage() else { throw ScreenshotError.imageLoadFailed }
            return result
        }
        for y in [0, 100] {
            var badge = try ScrollStrip(marked(y))
            _ = try badge.append(marked(100 - y))
            let cut = badge.pieces.first?.height ?? 0
            CheckSupport.expect(badge.height == 700 && abs(cut - 350) >= 9,
                                "Seam avoids cutting a fixed badge in direction \(100 - 2*y)", failures: &failures)
        }
    }
}
