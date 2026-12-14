import AppKit
import Carbon
import CoreGraphics
import Foundation

@MainActor
enum QualityCheckRunner {
    enum Suite: CaseIterable {
        case unit
        case integration
        case system
        case acceptance

        var title: String {
            switch self {
            case .unit:
                return "UNIT CHECKS"
            case .integration:
                return "INTEGRATION CHECKS"
            case .system:
                return "SYSTEM CHECKS"
            case .acceptance:
                return "ACCEPTANCE CHECKS"
            }
        }
    }

    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Bool? {
        let suites = requestedSuites(from: arguments)
        guard !suites.isEmpty else { return nil }

        if suites == [.system] {
            return SelfCheckRunner.run()
        }

        if suites == [.acceptance] {
            return AcceptanceCheckRunner.run()
        }

        return run(suites: suites)
    }

    private static func requestedSuites(from arguments: [String]) -> [Suite] {
        if arguments.contains("--all-checks") {
            return Suite.allCases
        }

        var suites: [Suite] = []

        if arguments.contains("--unit-check") {
            suites.append(.unit)
        }

        if arguments.contains("--integration-check") {
            suites.append(.integration)
        }

        if arguments.contains("--system-check") || arguments.contains("--self-check") {
            suites.append(.system)
        }

        if arguments.contains("--acceptance-check") {
            suites.append(.acceptance)
        }

        return suites
    }

    private static func run(suites: [Suite]) -> Bool {
        var failures: [String] = []

        for suite in suites {
            print("== \(suite.title) ==")

            switch suite {
            case .unit:
                runUnitChecks(failures: &failures)
            case .integration:
                runIntegrationChecks(failures: &failures)
            case .system:
                CheckSupport.expect(SelfCheckRunner.run(), "System self-check passes", failures: &failures)
            case .acceptance:
                CheckSupport.expect(AcceptanceCheckRunner.run(), "Acceptance workflow passes", failures: &failures)
            }
        }

        return CheckSupport.finish(
            failures: failures,
            successMessage: "ALL REQUESTED CHECKS PASSED",
            failureMessage: "QUALITY CHECKS FAILED"
        )
    }

    private static func checkOCRCompletion(failures: inout [String]) {
        guard let fixture = CheckSupport.makeFixtureImage() else {
            failures.append("Missing OCR lifecycle fixture")
            return
        }
        let model = AppModel.shared
        let originalCaptures = model.captures
        let originalStatus = model.statusMessage
        let originalSelection = model.selectedCaptureID
        defer {
            model.captures = originalCaptures
            model.statusMessage = originalStatus
            model.selectedCaptureID = originalSelection
        }
        let item = CaptureItem(image: fixture.image, cgImage: fixture.cgImage,
                               originalRect: CGRect(x: 0, y: 0, width: 100, height: 100))
        model.captures = [item]
        model.statusMessage = "Newer action"
        model.completeOCR(for: item, text: "Recognized fixture")
        CheckSupport.expect(item.recognizedText == "Recognized fixture" && !item.isRecognizingText,
                            "Active OCR completion updates its capture", failures: &failures)
        CheckSupport.expect(model.statusMessage == "Newer action",
                            "OCR does not overwrite a newer action status", failures: &failures)
        model.captures = []
        item.isRecognizingText = true
        model.completeOCR(for: item, text: "Stale result")
        CheckSupport.expect(item.recognizedText == "Recognized fixture" && item.isRecognizingText,
                            "Closed captures reject stale OCR completion", failures: &failures)
        model.completeCancelledChooser(for: item)
        CheckSupport.expect(model.statusMessage == "Newer action",
                            "Closing a chooser owner does not report a deleted capture as pinned",
                            failures: &failures)
        model.captures = [item]
        model.completeCancelledChooser(for: item)
        CheckSupport.expect(model.statusMessage == "Capture pinned",
                            "Cancelling a chooser preserves the live capture status", failures: &failures)
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        if let annotated = CheckSupport.makeAnnotatedCapture() {
            model.captures = [annotated, item]
            model.selectedCaptureID = annotated.id
            let expectedPNG = AnnotationRenderer.render(item: annotated)?.pngData
            model.copyAndCloseCapture(annotated, to: clipboard)
            let copied = ClipboardImageReader.read(from: clipboard)?.cgImage
            CheckSupport.expect(copied?.width == annotated.cgImage.width
                                && copied?.height == annotated.cgImage.height,
                                "Copy and close writes a readable image at original resolution",
                                failures: &failures)
            CheckSupport.expect(expectedPNG != nil && clipboard.data(forType: .png) == expectedPNG,
                                "Copied PNG preserves the rendered annotations", failures: &failures)
            CheckSupport.expect(model.captures.count == 1 && model.captures.first === item,
                                "Successful copy closes only the copied capture", failures: &failures)
        }
        let invalid = CaptureItem(image: NSImage(size: .zero), cgImage: fixture.cgImage,
                                  originalRect: .zero)
        model.captures = [invalid, item]
        model.copyAndCloseCapture(invalid, to: clipboard)
        CheckSupport.expect(model.captures.contains(where: { $0 === invalid }),
                            "Failed image rendering preserves the capture", failures: &failures)
        let manager = PinPanelManager()
        CheckSupport.expect(manager.captureID(forWindowIdentifier: nil) == nil
                            && manager.captureID(forWindowIdentifier: UUID().uuidString) == nil,
                            "Non-pin windows cannot receive pin magnification", failures: &failures)
    }

    private static func runUnitChecks(failures: inout [String]) {
        ScrollDirectionChecks.run(failures: &failures)
        let numberedRows = (0..<90).map(UInt64.init)
        let repeatingRows = (0..<110).map { UInt64($0 % 60) }
        CheckSupport.expect(ScrollStrip.shift(Array(repeatingRows.prefix(100)),
                                             Array(repeatingRows.suffix(100)), fallback: { 50 }) == nil,
                            "Ambiguous repeated rows cannot select the opposite direction", failures: &failures)
        let oldPage = (0..<100).map(UInt64.init)
        var nextPage = Array(oldPage[20..<95]) + oldPage[0..<25]
        nextPage[37] = 999
        CheckSupport.expect(ScrollStrip.shift(oldPage, nextPage) == 20 &&
                            ScrollStrip.shift(nextPage, oldPage) == -20,
                            "A short exact repeat cannot outweigh a longer verified overlap", failures: &failures)
        var sparsePage = Array(repeating: UInt64(0), count: 100)
        sparsePage.replaceSubrange(31..<39, with: (1...8).map(UInt64.init))
        sparsePage[80] = 100
        var sparseNext = Array(sparsePage.suffix(25)) + Array(repeating: UInt64(0), count: 75)
        sparseNext.replaceSubrange(41..<49, with: (1...8).map(UInt64.init))
        sparseNext[60] = 200
        sparseNext[90] = 100
        CheckSupport.expect(ScrollStrip.shift(sparsePage, sparseNext) == nil &&
                            ScrollStrip.shift(sparseNext, sparsePage) == nil,
                            "Matching blank rows cannot resolve conflicting scroll directions", failures: &failures)
        do {
            func sparseFrame(_ rows: [UInt64]) throws -> CGImage {
                let width = 192
                let data = Data(rows.flatMap { row in
                    Array(repeating: UInt8((1...8).contains(row) ? row + 63 : row), count: width)
                })
                guard let provider = CGDataProvider(data: data as CFData),
                      let image = CGImage(width: width, height: rows.count, bitsPerComponent: 8, bitsPerPixel: 8,
                                         bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: [], provider: provider, decode: nil,
                                         shouldInterpolate: false, intent: .defaultIntent) else {
                    throw ScreenshotError.imageLoadFailed
                }
                return image
            }
            let first = try sparseFrame(sparsePage)
            let second = try sparseFrame(sparseNext)
            var strip = try ScrollStrip(first)
            let accepted = try strip.append(second)
            CheckSupport.expect(!accepted && strip.height == first.height,
                                "Fallback bands cannot override ambiguous full-frame movement", failures: &failures)
        } catch {
            failures.append("Sparse scroll fixture failed: " + error.localizedDescription)
        }
        let blank = Array(repeating: UInt64(0), count: 25)
        CheckSupport.expect(ScrollStrip.shift(Array(numberedRows[1...75]) + blank,
                                             blank + (101...175).map(UInt64.init)) == nil,
                            "Blank trailing rows alone are never a scroll anchor", failures: &failures)
        var changedRows = Array(numberedRows[20..<80])
        changedRows[0] = 110
        changedRows[13] = 120
        CheckSupport.expect(ScrollStrip.shift(Array(numberedRows[0..<60]), changedRows) == 20,
                            "A few changed rows do not block scrolling capture", failures: &failures)
        CheckSupport.expect(ScrollStrip.shift(Array(repeating: 1, count: 60),
                                             Array(repeating: 1, count: 59) + [2]) == nil,
                            "A blank overlap alone cannot establish the scroll distance", failures: &failures)
        do {
            let pixels = Data((0..<90).flatMap { Array(repeating: UInt8($0 * 2), count: 96) })
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let page = CGImage(width: 96, height: 90, bitsPerComponent: 8, bitsPerPixel: 8,
                                     bytesPerRow: 96, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: [], provider: provider, decode: nil,
                                     shouldInterpolate: false, intent: .defaultIntent),
                  let first = page.cropping(to: CGRect(x: 0, y: 0, width: 96, height: 60)),
                  let second = page.cropping(to: CGRect(x: 0, y: 30, width: 96, height: 60)) else {
                throw ScreenshotError.imageLoadFailed
            }
            var strips = try ScrollStrip(first)
            let accepted = try strips.append(second)
            let actual = try strips.image()
            let reference = try ScrollStrip(page).image()
            CheckSupport.expect(accepted && actual.height == 90 && actual.dataProvider?.data as Data? == reference.dataProvider?.data as Data?,
                                "Stitched pixels match every source row in original order", failures: &failures)
        } catch { failures.append("Scrolling pixel fixture failed: " + error.localizedDescription) }
        CheckSupport.expect(ScrollStrip.shift(Array(numberedRows[0..<60]), Array(numberedRows[20..<80])) == 20,
                            "Scrolling capture aligns consecutive numbered rows", failures: &failures)
        CheckSupport.expect(ScrollStrip.shift(Array(numberedRows[0..<40]), Array(numberedRows[50..<90])) == nil,
                            "Scrolling capture rejects a gap", failures: &failures)
        let dialogTestWindow = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        dialogTestWindow.level = .statusBar
        let dialogResult = PinPanelManager.withLoweredWindows([dialogTestWindow]) {
            dialogTestWindow.level == .normal
        }
        CheckSupport.expect(dialogResult && dialogTestWindow.level == .statusBar,
                            "File dialog lowers pins and restores their level", failures: &failures)
        enum DialogCheckError: Error { case cancelled }
        do {
            try PinPanelManager.withLoweredWindows([dialogTestWindow]) { throw DialogCheckError.cancelled }
        } catch {}
        CheckSupport.expect(dialogTestWindow.level == .statusBar,
                            "File dialog restores pins after failure", failures: &failures)
        CheckSupport.expect(AnnotationEditingChecks.run(), "Annotation editing regression checks pass",
                            failures: &failures)
        let primaryTop: CGFloat = 900
        for rect in [
            CGRect(x: -1600, y: 100, width: 300, height: 200),
            CGRect(x: 1440, y: 50, width: 300, height: 200),
            CGRect(x: 50, y: 1000, width: 300, height: 200),
            CGRect(x: 50, y: -700, width: 300, height: 200)
        ] {
            let converted = ScreenCoordinateConverter.appKitToQuartz(rect, primaryScreenTop: primaryTop)
            CheckSupport.expect(converted.minX == rect.minX && converted.minY == primaryTop - rect.maxY
                                && converted.size == rect.size,
                                "External display region preserves global position and point dimensions",
                                failures: &failures)
        }
        SelectionLifecycleChecks.run(failures: &failures)
        checkOCRCompletion(failures: &failures)
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        CheckSupport.expect(ClipboardImageReader.read(from: clipboard) == nil,
                            "Empty clipboard does not create a pin", failures: &failures)
        clipboard.setString("https://example.com/image.png", forType: .string)
        CheckSupport.expect(ClipboardImageReader.read(from: clipboard) == nil,
                            "Clipboard text and URL strings are not treated as images", failures: &failures)
        if let fixture = CheckSupport.makeFixtureImage() {
            for (type, data) in [(NSPasteboard.PasteboardType.png, fixture.image.pngData),
                                 (.tiff, fixture.image.tiffRepresentation)] {
                clipboard.clearContents()
                guard let data else {
                    failures.append("Could not encode clipboard fixture")
                    continue
                }
                clipboard.setData(data, forType: type)
                let restored = ClipboardImageReader.read(from: clipboard)?.cgImage
                CheckSupport.expect(restored?.width == fixture.cgImage.width && restored?.height == fixture.cgImage.height,
                                    "Clipboard \(type.rawValue) preserves image pixel dimensions", failures: &failures)
            }
        } else {
            failures.append("Could not create clipboard image fixture")
        }
        let tinySize = PinPanelLayout.preferredSize(
            originalRect: CGRect(x: 0, y: 0, width: 45, height: 30), zoom: 1,
            visibleFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            showToolbar: true, showInspector: false
        )
        CheckSupport.expect(tinySize.width >= 176 && tinySize.height < 100,
                            "Tiny capture has space for compact controls without a tall toolbar", failures: &failures)
        let leftScreen = CGRect(x: -1280, y: 0, width: 1280, height: 800)
        let edgeFrame = PinPanelLayout.clampedFrame(
            CGRect(x: -60, y: -50, width: 176, height: 100), within: leftScreen)
        CheckSupport.expect(leftScreen.contains(edgeFrame),
                            "Expanded pin stays visible on a negative-coordinate screen", failures: &failures)

        if let defaults = CheckSupport.makeUserDefaultsSuite(
            prefix: "PinShotQuality.Unit",
            failureMessage: "Could not create isolated UserDefaults suite for unit checks.",
            failures: &failures
        ) {
            let preferences = AppPreferences(userDefaults: defaults)
            CheckSupport.expect(preferences.launchAtLoginEnabled, "Launch-at-login defaults to enabled", failures: &failures)
            CheckSupport.expect(preferences.showSetupGuideOnLaunch, "Setup guide defaults to shown on first launch", failures: &failures)

            let configuration = HotKeyConfiguration(
                keyCode: 9,
                modifiers: 3,
                display: "Command + Shift + V"
            )
            preferences.saveHotKeyConfiguration(configuration)
            CheckSupport.expect(
                preferences.loadHotKeyConfiguration() == configuration,
                "Hotkey configuration round-trips through preferences",
                failures: &failures
            )

            defaults.set(Data("invalid-json".utf8), forKey: "PinShot.hotKeyConfiguration")
            CheckSupport.expect(
                preferences.loadHotKeyConfiguration() == .default,
                "Invalid hotkey data falls back to the default shortcut",
                failures: &failures
            )

            preferences.markSetupGuideDismissed()
            CheckSupport.expect(!preferences.showSetupGuideOnLaunch, "Setup guide dismissal persists", failures: &failures)

            preferences.resetSetupGuide()
            CheckSupport.expect(preferences.showSetupGuideOnLaunch, "Setup guide can be reset for later display", failures: &failures)
        }

        let historyTitle = CaptureHistoryFormatter.title(
            for: "  Hello from PinShot OCR  ",
            createdAt: Date(timeIntervalSince1970: 1_711_360_000)
        )
        CheckSupport.expect(historyTitle == "Hello from PinShot OCR", "History formatter trims OCR snippets", failures: &failures)

        let fallbackTitle = CaptureHistoryFormatter.title(
            for: CaptureText.noTextRecognized,
            createdAt: Date(timeIntervalSince1970: 1_711_360_000)
        )
        CheckSupport.expect(fallbackTitle.hasPrefix("Capture "), "History formatter falls back for placeholder OCR text", failures: &failures)

        if let item = CheckSupport.makeAnnotatedCapture(recognizedText: "  PinShot release note  ", textOverlay: "Demo") {
            item.translatedText = "已翻译完成"
            item.translationError = "Translation failed"
            CheckSupport.expect(!item.hasTranslatedText && !CaptureHistoryFilter.translated.includes(item),
                                "Failed translation is excluded from completed results and history", failures: &failures)
            item.translationError = nil
            CheckSupport.expect(
                CaptureHistoryFormatter.detail(for: item) == "OCR · Translated · Annotated",
                "History formatter summarizes OCR, translation, and annotations",
                failures: &failures
            )
            CheckSupport.expect(
                CaptureHistoryFormatter.searchableText(for: item).contains("release note"),
                "History formatter builds searchable content from OCR text",
                failures: &failures
            )
            CheckSupport.expect(
                CaptureHistoryFormatter.suggestedFileStem(for: item).hasPrefix("PinShot-") &&
                    !CaptureHistoryFormatter.suggestedFileStem(for: item).contains("release note"),
                "Masked image filenames do not expose original OCR text",
                failures: &failures
            )
            CheckSupport.expect(CaptureHistoryFilter.text.includes(item), "Text history filter includes OCR-ready captures", failures: &failures)
            CheckSupport.expect(CaptureHistoryFilter.translated.includes(item), "Translated history filter includes translated captures", failures: &failures)
            CheckSupport.expect(CaptureHistoryFilter.annotated.includes(item), "Annotated history filter includes marked captures", failures: &failures)
            CheckSupport.expect(
                CaptureTextExportKind.recognized.text(from: item) == item.recognizedText,
                "Recognized text export returns OCR content",
                failures: &failures
            )
            CheckSupport.expect(
                CaptureTextExportKind.translated.text(from: item) == item.translatedText,
                "Translated text export returns translated content",
                failures: &failures
            )
        } else {
            failures.append("Could not create annotated capture fixture for history filter checks.")
        }

        let inferredRect = CapturePlacementResolver.inferredRect(
            imagePixelSize: CGSize(width: 600, height: 300),
            initialMouseLocation: CGPoint(x: 20, y: 18),
            screenVisibleFrame: CGRect(x: 0, y: 0, width: 250, height: 180),
            screenScale: 2
        )
        CheckSupport.expect(
            inferredRect.minX >= 0 && inferredRect.minY >= 0 && inferredRect.maxX <= 250 && inferredRect.maxY <= 180,
            "Capture placement clamps into the visible frame",
            failures: &failures
        )

        let appKitSelection = CGRect(x: -240, y: 120, width: 320, height: 180)
        let wideImageRect = CapturePlacementResolver.inferredRect(
            imagePixelSize: CGSize(width: 2000, height: 500), initialMouseLocation: .zero,
            screenVisibleFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), screenScale: 1)
        CheckSupport.expect(wideImageRect.size == CGSize(width: 1280, height: 320),
                            "Large clipboard image preserves aspect ratio for annotation alignment", failures: &failures)
        let selectionRoundTrip = ScreenCoordinateConverter.quartzToAppKit(
            ScreenCoordinateConverter.appKitToQuartz(appKitSelection)
        )
        CheckSupport.expect(
            selectionRoundTrip.integral == appKitSelection.integral,
            "Smart selection coordinates round-trip across screen coordinate systems",
            failures: &failures
        )
        CheckSupport.expect(
            CGRect(x: 10, y: 10, width: 1, height: 12).nonEmptySelection == nil &&
                CGRect(x: 10, y: 10, width: 40, height: 12).nonEmptySelection != nil,
            "Smart selection rejects empty drags and keeps valid regions",
            failures: &failures
        )

        let chooserOrigin = CaptureChooserLayout.origin(
            anchorPoint: CGPoint(x: 120, y: 10),
            visibleFrame: CGRect(x: 0, y: 0, width: 400, height: 320)
        )
        CheckSupport.expect(chooserOrigin.y > 10, "Capture chooser flips below the anchor near the bottom edge", failures: &failures)

        let panelSize = PinPanelLayout.preferredSize(
            originalRect: CGRect(x: 0, y: 0, width: 640, height: 360),
            zoom: 1.5,
            visibleFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            showToolbar: true,
            showInspector: true
        )
        CheckSupport.expect(
            panelSize.width <= 1280 * 0.94 && panelSize.height <= 800 * 0.94 && panelSize.height > 360,
            "Pin panel layout stays within bounds while adding editing chrome",
            failures: &failures
        )

        let modifiers = HotKeyConfiguration.carbonModifiers(from: [.command, .shift, .option, .control])
        CheckSupport.expect(
            modifiers == UInt32(cmdKey | shiftKey | optionKey | controlKey),
            "Carbon modifiers preserve all supported flags",
            failures: &failures
        )

        let display = HotKeyConfiguration.displayString(
            for: UInt16(kVK_ANSI_P),
            modifiers: [.control, .command, .shift]
        )
        CheckSupport.expect(display == "Command + Shift + Control + P", "Hotkey display uses stable modifier ordering", failures: &failures)
        CheckSupport.expect(HotKeyConfiguration.keyName(for: 999) == "KeyCode 999", "Unknown key names use a stable fallback", failures: &failures)

        CheckSupport.expect(TranslationSupport.plan(for: CaptureText.noTextRecognized) == nil, "Placeholder OCR text does not create a translation plan", failures: &failures)
        CheckSupport.expect(
            TranslationSupport.plan(for: "Hello PinShot, this sentence should translate to Chinese.")?.label == "English -> Chinese (Simplified)",
            "English OCR text targets simplified Chinese translation",
            failures: &failures
        )
        CheckSupport.expect(
            TranslationSupport.plan(for: "这是一个用于测试翻译方向的中文句子。")?.label == "Chinese (Simplified) -> English",
            "Chinese OCR text targets English translation",
            failures: &failures
        )

        let sensitiveMatches = SensitiveContentRedactionSupport.matches(
            in: "Email support@pinshot.app Phone +86 138 0013 8000 Link https://pinshot.app/demo/ABC123456789 Order AB20260326000123"
        )
        let detectedKinds = Set(sensitiveMatches.map(\.kind))
        CheckSupport.expect(detectedKinds.contains(.email), "Sensitive matcher detects email addresses", failures: &failures)
        CheckSupport.expect(detectedKinds.contains(.phoneNumber), "Sensitive matcher detects phone numbers", failures: &failures)
        CheckSupport.expect(detectedKinds.contains(.link), "Sensitive matcher detects links", failures: &failures)
        CheckSupport.expect(detectedKinds.contains(.identifier), "Sensitive matcher detects long IDs or order numbers", failures: &failures)

        let mergedRegions = SensitiveContentRedactionSupport.mergedRegions(
            from: [
                CGRect(x: 0.10, y: 0.20, width: 0.18, height: 0.08),
                CGRect(x: 0.27, y: 0.21, width: 0.16, height: 0.08),
                CGRect(x: 0.70, y: 0.65, width: 0.12, height: 0.10)
            ]
        )
        CheckSupport.expect(mergedRegions.count == 2, "Nearby sensitive boxes merge into cleaner redaction regions", failures: &failures)
        CheckSupport.expect(
            SensitiveContentRedactionSupport.normalizedRegion(CGRect(x: 0.5, y: 0.5, width: 0, height: 0)) == nil,
            "Empty sensitive regions are ignored before rendering",
            failures: &failures
        )
    }

    private static func runIntegrationChecks(failures: inout [String]) {
        let firstService = HotKeyService()
        let competingService = HotKeyService()
        let probe = HotKeyService()
        defer {
            firstService.unregister()
            competingService.unregister()
            probe.unregister()
        }
        let modifiers = UInt32(cmdKey | shiftKey | optionKey | controlKey)
        let originalKey = HotKeyConfiguration(keyCode: UInt32(kVK_F18), modifiers: modifiers, display: "Test F18")
        let occupiedKey = HotKeyConfiguration(keyCode: UInt32(kVK_F19), modifiers: modifiers, display: "Test F19")
        let originalRegistered = firstService.register(configuration: originalKey) {}
        let occupiedRegistered = competingService.register(configuration: occupiedKey) {}
        CheckSupport.expect(originalRegistered && occupiedRegistered, "Isolated shortcut fixtures register", failures: &failures)
        if originalRegistered && occupiedRegistered {
            CheckSupport.expect(!firstService.register(configuration: occupiedKey) {},
                                "Conflicting shortcut registration reports failure", failures: &failures)
            CheckSupport.expect(!probe.register(configuration: originalKey) {},
                                "Failed replacement leaves the original shortcut registered", failures: &failures)
            competingService.unregister()
            CheckSupport.expect(firstService.register(configuration: occupiedKey) {},
                                "Shortcut replacement succeeds after conflict is removed", failures: &failures)
            CheckSupport.expect(probe.register(configuration: originalKey) {},
                                "Successful replacement releases the old shortcut", failures: &failures)
        }
        guard let fixture = CheckSupport.makeFixtureImage() else {
            failures.append("Could not create image fixture for integration checks.")
            return
        }

        let item = CaptureItem(
            image: fixture.image,
            cgImage: fixture.cgImage,
            originalRect: CGRect(origin: .zero, size: fixture.image.size),
            recognizedText: "Annotated capture"
        )
        item.isRecognizingText = false
        item.annotations = [
            ImageAnnotation(
                kind: .rectangle(CGRect(x: 0.08, y: 0.12, width: 0.42, height: 0.48)),
                color: .red,
                lineWidth: 4
            ),
            ImageAnnotation(
                kind: .text(content: "Pin", origin: CGPoint(x: 0.56, y: 0.58)),
                color: .blue,
                lineWidth: 3,
                fontSize: 24
            )
        ]

        let basePNGData = fixture.image.pngData
        let renderedPNGData = AnnotationRenderer.pngData(item: item)
        CheckSupport.expect(renderedPNGData?.isEmpty == false, "Annotation renderer exports PNG data", failures: &failures)
        CheckSupport.expect(renderedPNGData != basePNGData, "Annotated PNG output differs from the original image", failures: &failures)

        let mosaicImage = MosaicRenderer.makeImage(
            baseCGImage: fixture.cgImage,
            normalizedRect: CGRect(x: 0.72, y: 0.68, width: 0.5, height: 0.5)
        )
        CheckSupport.expect(mosaicImage != nil, "Mosaic renderer produces an image for a clamped selection", failures: &failures)

        let invalidMosaicImage = MosaicRenderer.makeImage(
            baseCGImage: fixture.cgImage,
            normalizedRect: CGRect(x: 1.2, y: 1.2, width: 0.001, height: 0.001)
        )
        CheckSupport.expect(invalidMosaicImage == nil, "Mosaic renderer safely rejects empty or out-of-bounds selections", failures: &failures)

        CheckSupport.expect((mosaicImage?.width ?? 0) > 0 && (mosaicImage?.height ?? 0) > 0, "Mosaic renderer output has valid dimensions", failures: &failures)

        let jpegData = AnnotationRenderer.render(item: item)?.jpegData
        CheckSupport.expect(jpegData?.isEmpty == false, "Rendered captures can be exported as JPEG data", failures: &failures)
    }
}
