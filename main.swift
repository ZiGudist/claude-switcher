import AppKit
import ServiceManagement

/// A copy of Claude.app whose icon carries a badge, so its Dock icon tells it apart.
/// The copy keeps Anthropic's signature: only Finder's custom icon is added to it.
struct BadgedCopy {
    let path: String
    let badge: String
}

// One entry per Claude account. `dataDir == nil` means Claude's default data folder.
struct Profile {
    let title: String
    let dataDir: String?
    var copy: BadgedCopy? = nil

    var appPath: String { copy?.path ?? claudeAppPath }
}

let claudeBundleID = "com.anthropic.claudefordesktop"
let claudeAppPath = "/Applications/Claude.app"
let profiles = [
    Profile(title: "Claude – Personal", dataDir: nil),
    Profile(title: "Claude – The-code-1",
            dataDir: NSHomeDirectory() + "/Library/Application Support/Claude-Max",
            copy: BadgedCopy(path: "/Applications/Claude The-code-1.app", badge: "1")),
    Profile(title: "Claude – The-code-2",
            dataDir: NSHomeDirectory() + "/Library/Application Support/Claude-The-code-2",
            copy: BadgedCopy(path: "/Applications/Claude The-code-2.app", badge: "2")),
]

struct CopyError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func bundleVersion(_ appPath: String) -> String? {
    NSDictionary(contentsOfFile: appPath + "/Contents/Info.plist")?["CFBundleVersion"] as? String
}

/// The copy exists, matches Claude.app's version and still has its badge
/// (Claude's own updater replaces the whole bundle, dropping the badge).
func isCurrent(_ copy: BadgedCopy) -> Bool {
    guard let source = bundleVersion(claudeAppPath), bundleVersion(copy.path) == source else { return false }
    return FileManager.default.fileExists(atPath: copy.path + "/Icon\r")
}

/// Claude's icon with a round badge in its lower-right corner.
func badgedIcon(_ text: String) -> NSImage? {
    let side = 1024
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
    let size = CGFloat(side)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    NSWorkspace.shared.icon(forFile: claudeAppPath).draw(in: NSRect(x: 0, y: 0, width: size, height: size))

    let diameter = size * 0.42
    let circle = NSRect(x: size * 0.93 - diameter, y: size * 0.07, width: diameter, height: diameter)
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = size * 0.02
    shadow.shadowOffset = NSSize(width: 0, height: -size * 0.008)
    shadow.set()
    NSColor.white.setFill()
    NSBezierPath(ovalIn: circle).fill()
    NSShadow().set()
    NSColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 1).setFill()   // blue, apart from Claude's orange
    NSBezierPath(ovalIn: circle.insetBy(dx: diameter * 0.07, dy: diameter * 0.07)).fill()

    let label = NSAttributedString(string: text, attributes: [
        .font: NSFont.systemFont(ofSize: diameter * 0.62, weight: .heavy),
        .foregroundColor: NSColor.white,
    ])
    let labelSize = label.size()
    label.draw(at: NSPoint(x: circle.midX - labelSize.width / 2, y: circle.midY - labelSize.height / 2))
    NSGraphicsContext.restoreGraphicsState()

    let image = NSImage(size: NSSize(width: size, height: size))
    image.addRepresentation(bitmap)
    return image
}

/// Copies Claude.app to `copy.path` and gives the copy its badged icon.
/// Built under a temporary name and badged before it is ever launched.
func build(_ copy: BadgedCopy) throws {
    let fm = FileManager.default
    guard fm.fileExists(atPath: claudeAppPath) else { throw CopyError("Claude isn't installed in /Applications") }
    let staging = copy.path + ".building"
    try? fm.removeItem(atPath: staging)
    do {
        try fm.copyItem(atPath: claudeAppPath, toPath: staging)
        guard let icon = badgedIcon(copy.badge), NSWorkspace.shared.setIcon(icon, forFile: staging) else {
            throw CopyError("Couldn't set the badged icon")
        }
        if fm.fileExists(atPath: copy.path) { try fm.removeItem(atPath: copy.path) }
        try fm.moveItem(atPath: staging, toPath: copy.path)
    } catch {
        try? fm.removeItem(atPath: staging)
        throw error
    }
    unregister(copy.path)
}

/// Removes a badged copy from Launch Services. The copy shares Claude's bundle ID, and once
/// registered macOS prefers it for `claude://` links and for opening "Claude" by name,
/// which would send other accounts' sign-ins and links to it. The Dock keeps its badge.
func unregister(_ path: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath:
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
    process.arguments = ["-u", path]
    try? process.run()
    process.waitUntilExit()
}

/// The app macOS opens for `claude://` links: should always be the real Claude.
func claudeLinkHandler() -> String {
    NSWorkspace.shared.urlForApplication(toOpen: URL(string: "claude://")!)?.path ?? "none"
}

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

/// Opens Claude by path (not bundle ID: the badged copies share Claude's ID).
func launch(_ profile: Profile, appPath: String) {
    guard FileManager.default.fileExists(atPath: appPath) else {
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
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath), configuration: config) { _, _ in
        // Opening a copy by path registers it again; take it back out once it has started.
        guard appPath != claudeAppPath else { return }
        DispatchQueue.global(qos: .utility).async { unregister(appPath) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { unregister(appPath) }
    }
}

private var building = Set<String>()

/// Launches the profile, first (re)building its badged copy if it is missing or out of date.
/// If the copy can't be built, opens the regular Claude so the account is never blocked.
func launch(_ profile: Profile) {
    guard let copy = profile.copy, !isCurrent(copy) else {
        launch(profile, appPath: profile.appPath)
        return
    }
    guard !building.contains(copy.path) else { return }
    building.insert(copy.path)
    DispatchQueue.global(qos: .userInitiated).async {
        let result = Result { try build(copy) }
        DispatchQueue.main.async {
            building.remove(copy.path)
            if case .failure(let error) = result {
                let alert = NSAlert()
                alert.messageText = "Couldn't prepare \(profile.title)'s own Claude"
                alert.informativeText = error.localizedDescription + "\n\nOpening it in the regular Claude instead."
                alert.runModal()
                launch(profile, appPath: claudeAppPath)
            } else {
                launch(profile, appPath: copy.path)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private let openAllItem = NSMenuItem(title: "Open All Accounts at Launch", action: #selector(toggleOpenAll), keyEquivalent: "")
    private let openAllKey = "openAllAtLaunch"

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.global(qos: .utility).async {
            for case let copy? in profiles.map(\.copy) where FileManager.default.fileExists(atPath: copy.path) {
                unregister(copy.path)
            }
        }
        // On a Mac that stays on for Remote Control, bring every account's window back after a restart.
        if UserDefaults.standard.bool(forKey: openAllKey) {
            for (n, profile) in profiles.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(n) * 4) {
                    if runningInstance(for: profile) == nil { launch(profile) }
                }
            }
        }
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
        openAllItem.target = self
        menu.addItem(openAllItem)
        menu.addItem(NSMenuItem(title: "Quit Claude Switcher", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    // Tick the profiles that are currently running.
    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items where item.action == #selector(open(_:)) {
            item.state = runningInstance(for: profiles[item.tag]) != nil ? .on : .off
        }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        openAllItem.state = UserDefaults.standard.bool(forKey: openAllKey) ? .on : .off
    }

    @objc private func toggleOpenAll() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: openAllKey), forKey: openAllKey)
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

// `ClaudeSwitcher --check` prints which running Claude (and which app copy) belongs to each profile.
if CommandLine.arguments.contains("--check") {
    for profile in profiles {
        let app = runningInstance(for: profile)
        let state = app.map { "\($0.processIdentifier) (\($0.bundleURL?.path ?? "?"))" } ?? "not running"
        let copy = profile.copy.map { isCurrent($0) ? " · badged copy ready" : " · badged copy missing or out of date" } ?? ""
        print("\(profile.title): \(state)\(copy)")
    }
    print("claude:// links open: \(claudeLinkHandler())")
    exit(0)
}

// `ClaudeSwitcher --prepare` builds any badged copy that is missing or out of date, without launching it.
if CommandLine.arguments.contains("--prepare") {
    for case let copy? in profiles.map(\.copy) where !isCurrent(copy) {
        do { try build(copy); print("Built \(copy.path)") } catch { print("\(copy.path): \(error.localizedDescription)"); exit(1) }
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
