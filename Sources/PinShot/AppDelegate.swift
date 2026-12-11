import AppKit
import Darwin
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var managementWindow: NSWindow?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if managementWindow == nil {
            let controller = NSHostingController(rootView: ContentView(appModel: AppModel.shared))
            let window = NSWindow(contentViewController: controller)
            window.title = "PinShot"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            managementWindow = window
        }
        managementWindow?.makeKeyAndOrderFront(nil)
        sender.activate(ignoringOtherApps: true)
        return false
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--scroll-window-check") {
            Task { @MainActor in
                Darwin.exit(await ScrollWindowCheck.run() ? 0 : 1)
            }
            return
        }
        if CommandLine.arguments.contains("--lifecycle-check") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
                print("Lifecycle checks exceeded 30 seconds")
                Darwin.exit(1)
            }
            Task { @MainActor in
                Darwin.exit(await AsyncLifecycleChecks.run() ? 0 : 1)
            }
            return
        }
        if let didPass = QualityCheckRunner.runIfRequested(arguments: CommandLine.arguments) {
            Darwin.exit(didPass ? 0 : 1)
        }

        NSApp.setActivationPolicy(.accessory)
        AppModel.shared.start()

        if ProcessInfo.processInfo.environment["PINSHOT_CAPTURE_ON_LAUNCH"] == "1" {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                await AppModel.shared.captureAndPin()
            }
        }
    }
}
