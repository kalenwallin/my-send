import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UserNotifications

@main
struct MySendApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    // The panel belongs to the delegate, because a SwiftUI menu bar icon can't accept dropped files.
    var body: some Scene { Settings { EmptyView() } }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate, @preconcurrency
    UNUserNotificationCenterDelegate, NSDraggingDestination
{
    private let hub = Hub()
    private let popover = NSPopover()
    private var item: NSStatusItem!
    private var watch: AnyCancellable?
    /// Files that launched the app. They wait until the menu bar icon is in place. Nil after that.
    private var early: [URL]? = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.action = #selector(toggle)
        item.button?.target = self
        // Dragging files over the icon opens the panel, so they can be dropped on a device.
        item.button?.window?.registerForDraggedTypes([.fileURL])
        item.button?.window?.delegate = self
        watch = hub.$transfers.map { $0.contains(where: \.isRunning) }.removeDuplicates().sink { [weak self] busy in
            let image = NSImage(
                systemSymbolName: busy ? "paperplane.fill" : "paperplane", accessibilityDescription: busy ? "MySend, busy" : "MySend")
            self?.item.button?.image = image
        }

        popover.behavior = .transient
        popover.delegate = self
        let panel = NSHostingController(rootView: Panel(hub: hub))
        panel.sizingOptions = .preferredContentSize
        popover.contentViewController = panel
        NSApp.servicesProvider = self
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [self] in
            let files = early ?? []
            early = nil
            if !files.isEmpty { stage(files) }
        }

        guard Environment.home == nil else { return }
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        // Register once so turning it off in System Settings sticks.
        guard !UserDefaults.standard.bool(forKey: "loginItem") else { return }
        do {
            try SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: "loginItem")
        } catch { NSLog("Login item: \(error)") }
    }

    // MARK: Panel

    @objc private func toggle() {
        if popover.isShown { popover.performClose(nil) } else { show() }
    }

    private func show() {
        guard let button = item?.button, !popover.isShown else { return }
        hub.visible = true
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate()
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        hub.visible = false
        hub.staged = nil
    }

    private func stage(_ urls: [URL]) {
        hub.visible = true
        hub.stage(urls)
        show()
    }

    // MARK: Files from elsewhere

    /// Files opened with MySend: `open -a MySend photo.jpg`, or Open With in Finder.
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if early != nil { early! += files } else if !files.isEmpty { stage(files) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        show()
        return false
    }

    /// Services > Send with MySend, in Finder's right-click menu.
    @objc func sendFiles(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        if let urls = files(on: board) { stage(urls) }
    }

    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        show()
        return .copy
    }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let urls = files(on: sender.draggingPasteboard) else { return false }
        stage(urls)
        return true
    }

    private func files(on board: NSPasteboard) -> [URL]? {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.isEmpty == false ? urls : nil
    }

    // MARK: Notifications

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler done: @escaping () -> Void
    ) {
        reveal(response.notification.request.content.userInfo["paths"] as? [String] ?? [])
        done()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void
    ) { done([.banner, .sound]) }
}

@MainActor
func reveal(_ paths: [String]) {
    let there = paths.filter(FileManager.default.fileExists)
    if there.isEmpty { NSWorkspace.shared.open(Environment.downloads) }
    else { NSWorkspace.shared.activateFileViewerSelecting(there.map { URL(filePath: $0) }) }
}
