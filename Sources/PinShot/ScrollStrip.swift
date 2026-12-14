import AppKit

/// Compare full-height grayscale scanlines at reduced horizontal resolution.
/// Accept only one overlap so repeating patterns cannot silently skip a page.
struct ScrollStrip {
    private var sample: ScrollSample
    // Start of the last accepted viewport relative to the top of the assembled image.
    private var viewport = 0
    private let heightLimit: Int
    // Match every frame for motion, but reuse one join for nearby steps.
    // The saved pieces share their backing stores with the current preview.
    private struct PendingJoin {
        let sample: ScrollSample
        let pieces: [CGImage]
        let baseHeight: Int
        let top: Bool
    }
    private var pending: PendingJoin?
    var remainingHeight: Int { max(0, heightLimit - height) }
    var reachedLimit: Bool { remainingHeight == 0 }
    private(set) var isRevisiting = false
    private(set) var pieces: [CGImage]
    private let width: Int
    private(set) var height: Int

    init(_ first: CGImage, maximumHeight: Int = 48_000) throws {
        sample = try ScrollSample(first)
        pieces = [first]
        width = first.width
        height = first.height
        // Limit the full-size bitmap as well as its dimensions. Finishing and
        // exporting a capture can hold more than one copy of the image in memory.
        heightLimit = min(maximumHeight, 72_000_000 / first.width)
    }

    static func shift(_ old: [UInt64], _ next: [UInt64], fallback: () -> Int? = { nil }) -> Int? {
        match(old, next, fallback: fallback).distance
    }

    private enum Match {
        case offset(Int)
        case noMatch
        case ambiguous

        var distance: Int? {
            if case let .offset(distance) = self { return distance }
            return nil
        }
    }

    private static func match(_ old: [UInt64], _ next: [UInt64], fallback: () -> Int?) -> Match {
        guard old.count == next.count else { return .noMatch }
        if old == next { return .offset(0) }
        let minimum = max(12, old.count / 4)
        guard old.count > minimum else { return .noMatch }
        var found: Int?
        for (from, to, direction) in [(old, next, 1), (next, old, -1)] {
            for d in 1...(old.count-minimum) where from[d] == to[0] {
                let overlap = from[d...]
                guard overlap.elementsEqual(to.prefix(overlap.count)),
                      overlap.contains(where: { $0 != to[0] }) else { continue }
                guard found == nil else { return .ambiguous }
                found = d * direction
            }
        }
        // A blinking caret or hover highlight can invalidate an exact overlap.
        // Check whether distinct lines support a longer overlap even when a
        // shorter, repeated section matched exactly.
        func exactOrFallback() -> Match {
            if let distance = found ?? fallback() { return .offset(distance) }
            return .noMatch
        }
        var positions: [UInt64: Int] = [:]
        for (index, row) in old.enumerated() {
            positions[row] = positions[row] == nil ? index : -1
        }
        var votes: [Int: Int] = [:]
        for (index, row) in next.enumerated() {
            guard let previous = positions[row], previous >= 0 else { continue }
            votes[previous - index, default: 0] += 1
        }
        guard let best = votes.max(by: { $0.value < $1.value }),
              abs(best.key) <= old.count - minimum, best.value >= 8,
              !votes.contains(where: { $0.key != best.key && $0.value * 2 >= best.value }) else {
            return exactOrFallback()
        }
        let from = old.dropFirst(max(0, best.key))
        let to = next.dropFirst(max(0, -best.key))
        let matches = zip(from, to).reduce(0) { $0 + ($1.0 == $1.1 ? 1 : 0) }
        guard matches * 100 >= min(from.count, to.count) * 85 else { return exactOrFallback() }
        if let found, found != best.key {
            if old.count - abs(found) >= matches { return .offset(found) }
            // Repeated background rows count toward image agreement but cannot
            // establish motion. Require distinct evidence across the overlap
            // before replacing an exact match with a competing offset.
            guard best.value * 4 >= matches else { return .ambiguous }
        }
        return .offset(best.key)
    }

    mutating func append(_ frame: CGImage) throws -> Bool {
        guard !reachedLimit, frame.width == width, frame.height == sample.rows.count else { return false }
        let next = try ScrollSample(frame)
        guard let delta = try sample.offset(to: next) else { return false }
        if delta == 0 { return true }
        let start = viewport + delta
        let above = max(0, -start)
        let below = max(0, start + frame.height - height)
        let count = above + below
        isRevisiting = count == 0
        if count > 0 {
            let top = above > 0
            let atEdge = count == abs(delta)
            let base: PendingJoin
            if let pending, atEdge, pending.top == top,
               height + count - pending.baseHeight <= frame.height / 2 {
                base = pending
            } else {
                base = PendingJoin(sample: sample, pieces: pieces, baseHeight: height, top: top)
            }
            let growth = height + count - base.baseHeight
            let trim = atEdge ? base.sample.seamTrim(to: next, growth: growth, top: top)
                              : (frame.height - count) / 2
            let overflow = max(0, height + count - heightLimit)
            let strip = try Self.copyRows(frame, y: top ? overflow : frame.height - growth - trim,
                                          count: growth + trim - overflow)
            pieces = try Self.join(base.pieces, strip: strip, trimming: trim, top: top)
            height += count - overflow
            pending = atEdge && !reachedLimit && growth < frame.height / 2 ? base : nil
        } else {
            pending = nil
        }
        viewport = start + above
        sample = next
        return true
    }

    private static func join(_ pieces: [CGImage], strip: CGImage, trimming: Int, top: Bool) throws -> [CGImage] {
        var updated = pieces
        var remaining = trimming
        while remaining > 0 {
            let edge = top ? updated.removeFirst() : updated.removeLast()
            if edge.height > remaining {
                let kept = try copyRows(edge, y: top ? remaining : 0, count: edge.height - remaining)
                if top { updated.insert(kept, at: 0) }
                else { updated.append(kept) }
            }
            remaining -= edge.height
        }
        if top { updated.insert(strip, at: 0) }
        else { updated.append(strip) }
        return updated
    }

    private static func copyRows(_ frame: CGImage, y: Int, count: Int) throws -> CGImage {
        let width = frame.width
        // Copy the strip into its own backing store; a CGImage crop can retain the whole frame.
        guard let slice = frame.cropping(to: CGRect(x: 0, y: y, width: width, height: count)),
              let context = Self.canvas(width, count) else { throw ScreenshotError.imageLoadFailed }
        context.draw(slice, in: CGRect(x: 0, y: 0, width: width, height: count))
        guard let copy = context.makeImage() else { throw ScreenshotError.imageLoadFailed }
        return copy
    }

    private struct ScrollSample {
        static let stride = 96
        let rows: [UInt64]
        let pixels: [UInt8]
        let image: CGImage

        init(_ image: CGImage) throws {
            self.image = image
            let w = Self.stride, h = image.height
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
                  let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw ScreenshotError.imageLoadFailed }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let data = withExtendedLifetime(ctx) { Array(UnsafeBufferPointer(start: bytes, count: w * h)) }
            pixels = data
            rows = (0..<h).map { y in
                var hash: UInt64 = 14695981039346656037
                for x in 2..<w-2 { hash = (hash ^ UInt64(data[y*w+x])) &* 1099511628211 }
                return hash
            }
        }

        private func match(_ other: ScrollSample) -> Match {
            ScrollStrip.match(rows, other.rows) { approximateOffset(to: other) }
        }

        // Search near the middle of the overlap, away from sticky toolbars.
        // Prefer matching rows, then gaps between strokes. Copy source pixels
        // on either side of the cut without blending or redrawing any text.
        func seamTrim(to other: ScrollSample, growth: Int, top: Bool) -> Int {
            let overlap = rows.count - growth
            let center = overlap / 2
            let radius = min(48, overlap / 10)
            guard radius > 0 else { return center }
            let w = Self.stride
            var best = center, lowest = Int.max
            for trim in (center - radius)...(center + radius) {
                let oldY = top ? trim : rows.count - trim
                let newY = top ? oldY + growth : oldY - growth
                var score = abs(trim - center) * 4
                for line in -2...1 {
                    let i = (oldY + line) * w
                    let j = (newY + line) * w
                    for x in 2..<w-2 {
                        let a = Int(pixels[i+x]), b = Int(other.pixels[j+x])
                        score += abs(a - b) * 4 + abs(a - Int(pixels[i+x-1]))
                    }
                }
                if score < lowest { lowest = score; best = trim }
            }
            return best
        }

        func offset(to other: ScrollSample) throws -> Int? {
            if rows == other.rows { return 0 }
            let whole = match(other)
            // A cropped band can omit one of the conflicting candidates.
            if case .ambiguous = whole { return nil }
            if let distance = whole.distance, distance != 0 { return distance }

            // Resample each band at full signature density. Thin glyphs in a
            // remote session can disappear when sampling the entire desktop.
            let h = image.height, w = image.width
            guard h >= 80, w >= 96 else { return whole.distance }
            var movements = [Int]()
            var regions = Set<Int>()
            for (index, x) in [2, 18, 34, 50, 66, 82].enumerated() {
                // Keep more of the viewport for large jumps, then narrow the
                // search if tall toolbars obscure that overlap.
                for margin in [h / 10, h * 15 / 100, h / 5] {
                    let rect = CGRect(x: w*x/100, y: margin, width: w*16/100, height: h - 2*margin)
                    guard let a = image.cropping(to: rect), let b = other.image.cropping(to: rect) else { continue }
                    let old = try ScrollSample(a), new = try ScrollSample(b)
                    if old.rows == new.rows { break }
                    let band = old.match(new)
                    if case .ambiguous = band { break }
                    guard let distance = band.distance, distance != 0,
                          old.confirms(distance, to: new) else { continue }
                    movements.append(distance)
                    regions.insert(index / 2)
                    break
                }
            }
            guard let distance = movements.first else { return whole.distance }
            guard regions.count >= 2, movements.allSatisfy({ $0 == distance }) else { return nil }
            return distance
        }

        // Verify the entire overlapping band, including whitespace. Similar
        // lines of text can otherwise match a different page at a false offset.
        private func confirms(_ distance: Int, to other: ScrollSample) -> Bool {
            let start = max(0, distance)
            let end = rows.count + min(0, distance)
            var mismatch = 0, changed = 0, first = end, last = start
            for y in start..<end {
                for x in 2..<Self.stride-2 {
                    let i = y * Self.stride + x, j = i - distance * Self.stride
                    let value = Int(pixels[i])
                    if abs(value - Int(other.pixels[j])) > 32 { mismatch += 1 }
                    if abs(value - Int(other.pixels[i])) > 32 {
                        first = min(first, y)
                        last = y
                        changed += 1
                    }
                }
            }
            return changed >= 20 && last - first >= (end - start) / 3 && mismatch * 3 < changed
        }

        // Remote desktops often re-encode every row. Match high-contrast vertical
        // transitions, ignoring small changes in absolute brightness.
        private func approximateOffset(to other: ScrollSample) -> Int? {
            let n = rows.count, w = Self.stride
            guard n >= 40 else { return nil }
            let margin = max(3, n / 16)
            var anchors: [(index: Int, edge: Int)] = []
            let step = max(1, n / 96)
            for y in Swift.stride(from: margin, to: n - margin, by: step) {
                for x0 in [3, 33, 63] {
                    var strongest = 0, index = 0
                    for x in x0..<(x0 + 30) {
                        let i = y * w + x
                        let edge = Int(pixels[i+w]) - Int(pixels[i-w])
                        if abs(edge) > abs(strongest) { strongest = edge; index = i }
                    }
                    if abs(strongest) >= 36 { anchors.append((index, strongest)) }
                }
            }
            guard anchors.count >= 10 else { return nil }
            let limit = n * 3 / 4
            var best = 1.0, runnerUp = 1.0, offset = 0
            for delta in -limit...limit {
                var error = 0, count = 0
                for anchor in anchors {
                    let j = anchor.index - delta * w
                    guard j >= margin * w, j < (n - margin) * w else { continue }
                    let edge = Int(other.pixels[j+w]) - Int(other.pixels[j-w])
                    error += min(64, abs(anchor.edge - edge))
                    count += 1
                }
                guard count >= max(8, anchors.count / 6) else { continue }
                let score = Double(error) / Double(64 * count)
                if score < best {
                    runnerUp = best
                    best = score
                    offset = delta
                } else {
                    runnerUp = min(runnerUp, score)
                }
            }
            guard best < 0.34, runnerUp - best > 0.08 else { return nil }
            return offset
        }
    }

    private static func canvas(_ w: Int, _ h: Int) -> CGContext? {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    func image() throws -> CGImage {
        guard let ctx = Self.canvas(width, height) else { throw ScreenshotError.imageLoadFailed }
        var top = height
        for piece in pieces {
            top -= piece.height
            ctx.draw(piece, in: CGRect(x: 0, y: top, width: width, height: piece.height))
        }
        guard let image = ctx.makeImage() else { throw ScreenshotError.imageLoadFailed }
        return image
    }
}

@MainActor
final class ScrollPreview: NSView {
    var pieces: [CGImage] = [] { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        guard let first = pieces.first, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let height = pieces.reduce(0) { $0 + $1.height }
        let scale = min(bounds.width / CGFloat(first.width), bounds.height / CGFloat(height))
        var y = bounds.midY + CGFloat(height) * scale / 2
        let w = CGFloat(first.width) * scale
        let content = CGRect(x: bounds.midX - w/2, y: bounds.height - y, width: w, height: CGFloat(height) * scale)
        ctx.addPath(CGPath(roundedRect: content, cornerWidth: 4, cornerHeight: 4, transform: nil))
        ctx.clip()
        ctx.interpolationQuality = .high
        for part in pieces {
            let h = CGFloat(part.height) * scale
            y -= h
            ctx.draw(part, in: CGRect(x: bounds.midX-w/2, y: y, width: w, height: h))
        }
    }
}

@MainActor
final class ScrollCaptureControls: NSObject {
    let preview = ScrollPreview()
    private lazy var finishButton = NSButton(title: "完成", target: self, action: #selector(finish))
    let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 188, height: 174),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let label = NSTextField(labelWithString: "请在选区内向上或向下滚动")
    var result: Bool?

    func show(near rect: CGRect, on screen: NSScreen) {
        let f = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let size = panel.frame.size
        let x = min(max(rect.midX - size.width / 2, f.minX), f.maxX - size.width)
        let y = min(max(rect.maxY - size.height, f.minY), f.maxY - size.height)
        let candidates = [
            CGPoint(x: rect.maxX + 10, y: y),
            CGPoint(x: rect.minX - size.width - 10, y: y),
            CGPoint(x: x, y: rect.minY - size.height - 10),
            CGPoint(x: x, y: rect.maxY + 10)
        ]
        let origin = candidates.first { f.contains(CGRect(origin: $0, size: size)) }
            ?? CGPoint(x: f.maxX - size.width, y: y)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let surface = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        surface.material = .hudWindow
        surface.blendingMode = .behindWindow
        surface.state = .active
        surface.appearance = NSAppearance(named: .darkAqua)
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 16
        surface.layer?.cornerCurve = .continuous
        surface.layer?.masksToBounds = true
        surface.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.32).cgColor
        surface.layer?.borderWidth = 1
        surface.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        panel.contentView = surface

        preview.frame = CGRect(x: 10, y: 70, width: 168, height: 94)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.alignment = .center
        label.textColor = .labelColor
        label.frame = CGRect(x: 6, y: 45, width: 176, height: 18)
        let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancel))
        cancelButton.frame = CGRect(x: 10, y: 10, width: 80, height: 28)
        finishButton.frame = CGRect(x: 98, y: 10, width: 80, height: 28)
        for button in [cancelButton, finishButton] {
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 9
            button.layer?.cornerCurve = .continuous
            button.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
            button.contentTintColor = .white
            button.font = .systemFont(ofSize: 13, weight: .medium)
        }
        finishButton.isEnabled = false
        for view in [preview, label, cancelButton, finishButton] { surface.addSubview(view) }
        panel.setFrame(CGRect(origin: origin, size: size), display: false)
        panel.orderFrontRegardless()
    }

    func ready() {
        label.stringValue = "请在选区内向上或向下滚动"
        finishButton.layer?.backgroundColor = NSColor.systemBlue.cgColor
        finishButton.isEnabled = true
    }

    @objc private func finish() {
        finishButton.isEnabled = false
        label.stringValue = "正在核对最后一屏…"
        result = true
    }
    @objc private func cancel() { result = false }
}
