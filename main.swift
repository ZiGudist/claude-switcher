import AppKit
import ServiceManagement

// One entry per Claude account. `dataDir == nil` means Claude's default data folder.
struct Profile {
    let title: String
    let dataDir: String?
}

let claudeBundleID = "com.anthropic.claudefordesktop"
let profiles = [
    Profile(title: "Claude – Personal", dataDir: nil),
    Profile(title: "Claude – The-code-1",
            dataDir: NSHomeDirectory() + "/Library/Application Support/Claude-Max"),
    Profile(title: "Claude – The-code-2",
            dataDir: NSHomeDirectory() + "/Library/Application Support/Claude-The-code-2"),
]

/// Command-line arguments of a process, read via sysctl(KERN_PROCARGS2).
func arguments(of pid: pid_t) -> [String] {
    var mib = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }

    let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
    var i = MemoryLayout<Int32>.size
    while i < size && buf[i] != 0 { i += 1 }   // skip executable path
    while i < size && buf[i] == 0 { i += 1 }   // skip padding

    var args: [String] = []
    while args.count < argc && i < size {
        let start = i
        while i < size && buf[i] != 0 { i += 1 }
        args.append(String(decoding: buf[start..<i], as: UTF8.self))
        i += 1
    }
    return args
}

/// The data folder a running Claude process uses (nil = default).
func dataDir(of pid: pid_t) -> String? {
    let args = arguments(of: pid)
    for (n, arg) in args.enumerated() {
        if arg.hasPrefix("--user-data-dir=") { return String(arg.dropFirst("--user-data-dir=".count)) }
        if arg == "--user-data-dir", n + 1 < args.count { return args[n + 1] }
    }
    return nil
}

func runningInstance(for profile: Profile) -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID)
        .first { !$0.isTerminated && dataDir(of: $0.processIdentifier) == profile.dataDir }
}

func hasVisibleWindow(_ pid: pid_t) -> Bool {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    return windows.contains {
        ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
    }
}

/// Bring an already-running instance forward, reopening its window if it was closed.
func focus(_ app: NSRunningApplication) {
    NSApp.yieldActivation(to: app)
    app.activate(options: [.activateAllWindows])
    let pid = app.processIdentifier
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
        guard !hasVisibleWindow(pid) else { return }
        // Same as clicking the Dock icon: asks Electron to reopen its main window.
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        let reopen = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                            eventID: AEEventID(kAEReopenApplication),
                                            targetDescriptor: target,
                                            returnID: AEReturnID(kAutoGenerateReturnID),
                                            transactionID: AETransactionID(kAnyTransactionID))
        _ = try? reopen.sendEvent(options: [.noReply], timeout: 2)
    }
}

func launch(_ profile: Profile) {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeBundleID) else {
        let alert = NSAlert()
        alert.messageText = "Claude isn't installed"
        alert.runModal()
        return
    }
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    if let dir = profile.dataDir {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        config.arguments = ["--user-data-dir=\(dir)"]
    }
    NSWorkspace.shared.openApplication(at: url, configuration: config)
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "person.2.circle", accessibilityDescription: "Claude Switcher")
        image?.isTemplate = true
        statusItem.button?.image = image

        let menu = NSMenu()
        menu.delegate = self
        for (n, profile) in profiles.enumerated() {
            let item = NSMenuItem(title: profile.title, action: #selector(open(_:)), keyEquivalent: "")
            item.tag = n
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem(title: "Quit Claude Switcher", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    // Tick the profiles that are currently running.
    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items where item.action == #selector(open(_:)) {
            item.state = runningInstance(for: profiles[item.tag]) != nil ? .on : .off
        }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func open(_ sender: NSMenuItem) {
        let profile = profiles[sender.tag]
        if let app = runningInstance(for: profile) {
            focus(app)
        } else {
            launch(profile)
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }
}

// `ClaudeSwitcher --check` prints which running Claude belongs to each profile.
if CommandLine.arguments.contains("--check") {
    for profile in profiles {
        let pid = runningInstance(for: profile).map { String($0.processIdentifier) } ?? "not running"
        print("\(profile.title): \(pid)")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
