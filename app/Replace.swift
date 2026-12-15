import AppKit
import ServiceManagement

/// Lets rFinder stand in for Finder, and puts everything back when turned off.
/// macOS fixes Finder's icon as the first one in the Dock and Finder as the app that opens folders (macOS 27 refuses any
/// change, with paramErr). So rFinder hides its own icon and takes over every window Finder opens.
enum Replacement {
  private static let finder = "com.apple.finder"
  private static let me = Bundle.main.bundleIdentifier!
  private static let d = UserDefaults.standard
  private static let workspace = NSWorkspace.shared

  static var isOn: Bool { d.bool(forKey: "replacesFinder") }

  /// What is missing for it to work fully, in words for the settings window.
  private(set) static var problem: String?

  static func turn(_ on: Bool, then done: @escaping () -> Void = {}) {
    problem = nil
    if on, Bundle.main.bundlePath.contains("/AppTranslocation/") {
      problem = "Move rFinder to the Applications folder and open it from there first."
      return finish(done)
    }
    d.set(on, forKey: "replacesFinder")
    setViewer(on)
    setDock(on)
    do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() } catch {
      // Turning off something that was never registered is no problem.
      if on { problem = "rFinder can’t open at login: \(error.localizedDescription)" }
    }
    if on { askToControlFinder { finish(done) } } else { finish(done) }
    watch()
  }

  private static func finish(_ done: @escaping () -> Void) { DispatchQueue.main.async(execute: done) }

  // MARK: The parts

  /// The app that "Show in Finder" in other apps talks to.
  private static func setViewer(_ on: Bool) {
    let key = "NSFileViewer" as CFString
    let (any, user, host) = (kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    let current = CFPreferencesCopyValue(key, any, user, host) as? String
    if on == (current == me) { return }
    if on { d.set(current, forKey: "previousViewer") }
    CFPreferencesSetValue(key, (on ? me : d.string(forKey: "previousViewer")) as CFString?, any, user, host)
    CFPreferencesSynchronize(any, user, host)
  }

  /// One icon is enough: Finder's, which can't be removed and opens rFinder. Turning off puts a pinned rFinder icon back.
  private static func setDock(_ on: Bool) {
    let dock = "com.apple.dock" as CFString
    let key = "persistent-apps" as CFString
    if var tiles = CFPreferencesCopyAppValue(key, dock) as? [[String: Any]] {
      let old = tiles.firstIndex { ($0["tile-data"] as? [String: Any])?["bundle-identifier"] as? String == me }
      if on, let old {
        d.set(tiles.remove(at: old), forKey: "dockTile")
        d.set(old, forKey: "dockIndex")
      } else if !on, old == nil, let tile = d.dictionary(forKey: "dockTile") {
        tiles.insert(tile, at: min(d.integer(forKey: "dockIndex"), tiles.count))
        d.removeObject(forKey: "dockTile")
      }
      if tiles.contains(where: { ($0["tile-data"] as? [String: Any])?["bundle-identifier"] as? String == me }) != (old != nil) {
        CFPreferencesSetAppValue(key, tiles as CFArray, dock)
        CFPreferencesAppSynchronize(dock)
        // The Dock reads its icons only when it starts; macOS starts it again at once.
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").forEach { kill($0.processIdentifier, SIGTERM) }
      }
    }
    // Nil while `--restore-finder` runs, which has no windows.
    guard let app = NSApp, app.isRunning else { return }
    let window = app.keyWindow
    app.setActivationPolicy(on ? .accessory : .regular)
    // macOS puts the app in the background when its kind changes.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
      app.activate()
      window?.makeKeyAndOrderFront(nil)
    }
  }

  /// Without this permission Finder windows stay where they are. Asking blocks, so it stays off the main thread.
  private static func askToControlFinder(_ done: @escaping () -> Void) {
    DispatchQueue.global().async {
      let target = NSAppleEventDescriptor(bundleIdentifier: finder)
      let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, true)
      DispatchQueue.main.async {
        if status == OSStatus(errAEEventNotPermitted) {
          problem = "Windows that Finder opens can’t be moved to rFinder. Allow it in System Settings › Privacy & Security › Automation."
        }
        done()
      }
    }
  }

  // MARK: Taking over Finder's windows

  private static var observer: Any?
  private static var timer: Timer?
  private static var seen: Set<Int> = []
  private static var leaveAlone = false
  private static var finderInFront = false

  /// Finder comes to the front when its Dock icon or the Trash is clicked. Any window it then opens is handed over.
  static func watch() {
    if let observer { workspace.notificationCenter.removeObserver(observer) }
    (observer, timer) = (nil, { timer?.invalidate(); return nil }())
    guard isOn else { return }
    observer = workspace.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      timer?.invalidate()
      timer = nil
      let left = finderInFront
      finderInFront = app?.bundleIdentifier == finder
      if !finderInFront {
        if left { leaveAlone = false }
        return
      }
      if leaveAlone { return }
      // rFinder has no icon of its own in ⌘Tab either. So when Finder comes forward without a click (that would be the
      // desktop) and opens nothing, rFinder's windows on this desktop come forward instead.
      let clicked = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp) < 0.5
      var ticks = 0
      seen = []
      look()
      let t = Timer(timeInterval: 0.2, repeats: true) { _ in
        look()
        ticks += 1
        if ticks == 3, !clicked, seen.isEmpty,
          AppDelegate.shared.windows.contains(where: { $0.window?.isVisible == true && $0.window?.isOnActiveSpace == true })
        { comeForward() }
      }
      t.tolerance = 0.1
      RunLoop.main.add(t, forMode: .common)
      timer = t
    }
  }

  private static func look() {
    guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
      let pid = NSRunningApplication.runningApplications(withBundleIdentifier: finder).first?.processIdentifier
    else { return }
    let windows = list.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }
    let new = Set(windows.compactMap { $0[kCGWindowNumber as String] as? Int }).subtracting(seen)
    if new.isEmpty { return }
    seen.formUnion(new)
    takeOver()
  }

  /// Closes Finder's windows and answers one line for each: "S" a selected file, "W" a folder, "D" the default window.
  /// AirDrop has no counterpart here, so it stays, and so does the Trash while rFinder may not read it.
  private static let script = """
    tell application "Finder"
      set canShowTrash to \(Access.full)
      set out to ""
      if (count Finder windows) = 0 then return out
      try
        repeat with f in (get selection as alias list)
          set out to out & "S" & POSIX path of f & linefeed
        end repeat
      end try
      repeat with i from (count Finder windows) to 1 by -1
        set w to Finder window i
        set entry to "D"
        try
          set entry to "W" & POSIX path of (target of w as alias)
        end try
        if name of w is not "AirDrop" and (canShowTrash or entry does not end with "/.Trash/") then
          set out to out & entry & linefeed
          close w
        end if
      end repeat
      return out
    end tell
    """

  private static func takeOver() {
    run(script) { answer in
      let lines = answer.split(separator: "\n").map(String.init)
      if lines.isEmpty { return }
      let paths = { (kind: String) in lines.filter { $0.hasPrefix(kind) }.map { URL(fileURLWithPath: String($0.dropFirst())) } }
      let selected = paths("S")
      let parents = Set(selected.map { $0.deletingLastPathComponent().path })
      let folders = paths("W").filter { !parents.contains($0.path) }
      if !selected.isEmpty { AppDelegate.shared.reveal(selected) }
      if !folders.isEmpty { AppDelegate.shared.application(NSApp, open: folders) }
      comeForward()
    }
  }

  /// Opening an app through Launch Services also brings it forward from the background. With no window open it makes one.
  private static func comeForward() {
    let how = NSWorkspace.OpenConfiguration()
    how.activates = true
    workspace.openApplication(at: Bundle.main.bundleURL, configuration: how)
  }

  /// For the few things only Finder can do: shows files there and leaves its windows alone until it is in the background again.
  static func showInFinder(_ urls: [URL]) {
    leaveAlone = true
    let files = urls.map { "POSIX file \"" + $0.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\" as alias" }
    run("tell application \"Finder\"\nreveal {\(files.joined(separator: ", "))}\nactivate\nend tell")
  }

  /// `osascript` in its own process, because a permission question would freeze this one.
  private static func run(_ script: String, _ done: @escaping (String) -> Void = { _ in }) {
    let p = Process()
    let out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", script]
    (p.standardOutput, p.standardError) = (out, FileHandle.nullDevice)
    DispatchQueue.global(qos: .userInitiated).async {
      guard (try? p.run()) != nil else { return }
      let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      p.waitUntilExit()
      DispatchQueue.main.async { done(text) }
    }
  }
}
