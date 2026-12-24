import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var scopeVC: ScopeViewController!

    func applicationDidFinishLaunching(_ note: Notification) {
        scopeVC = ScopeViewController()
        window = Self.makeWindow(contentViewController: scopeVC)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func makeWindow(contentViewController: NSViewController) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 920),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "FeedTap"
        window.minSize = NSSize(width: 600, height: 450)
        window.contentViewController = contentViewController
        return window
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ note: Notification) {
        DLManager.shared().stopCapture()
        DLManager.shared().stopOutput()
    }
}
