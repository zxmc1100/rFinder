import AppKit

/// Without Full Disk Access macOS asks separately for Desktop, Documents, Downloads and more.
enum Access {
  static let protected = ["Desktop", "Documents", "Downloads"].map { NSHomeDirectory() + "/" + $0 }

  /// Adding up a folder's size must not make macOS ask for files the user never opened.
  static func mayMeasure(_ path: String) -> Bool {
    if full { return true }
    let home = NSHomeDirectory()
    if path.hasPrefix(home + "/Library/") && !path.hasPrefix(home + "/Library/Mobile Documents/") { return false }
    if ["photoslibrary", "musiclibrary", "tvlibrary"].contains((path as NSString).pathExtension) { return false }
    let below = path == "/" ? path : path + "/"
    return !(protected + ["Library", "Pictures", "Music", "Movies"].map { home + "/" + $0 }).contains { $0 == path || $0.hasPrefix(below) }
  }

  /// Only an app with Full Disk Access can open this file, and trying doesn't make macOS ask. (macOS 27 has no such file per user.)
  static let full: Bool = {
    let file = Darwin.open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
    if file >= 0 { close(file) }
    return file >= 0
  }()

  /// macOS ties the switch to the signature it saw, so it can be on and still not count for this version.
  static let help = "Turn it on for rFinder, then reopen rFinder. If it is already on, remove rFinder from the list with – and add it again with +."

  static func openSettings() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
  }

  /// Asks once. False when the user went to System Settings to allow it.
  static func request() -> Bool {
    if UserDefaults.standard.bool(forKey: "askedForAccess") { return true }
    UserDefaults.standard.set(true, forKey: "askedForAccess")
    let alert = NSAlert()
    alert.messageText = "Allow rFinder to see all your files?"
    alert.informativeText =
      "Turn on rFinder under Full Disk Access in System Settings. Without it, macOS asks again for every protected folder and the Trash can’t be shown."
    alert.addButton(withTitle: "Open System Settings")
    alert.addButton(withTitle: "Not Now")
    if alert.runModal() != .alertFirstButtonReturn { return true }
    openSettings()
    return false
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
  static let shared = AppDelegate()
  static let startPlace = Place.folder(URL(fileURLWithPath: NSHomeDirectory()))
  private(set) var windows: [BrowserWindow] = []
  private var openedSomething = false

  func applicationWillFinishLaunching(_ n: Notification) {
    UserDefaults.standard.register(defaults: ["statusBar": true, "pathBar": true, "folderSizes": true, "viewMode": ViewMode.list.rawValue])
    NSApp.mainMenu = Menus.main()
    // The first time, the sidebar starts as a copy of Finder's.
    if UserDefaults.standard.stringArray(forKey: "favorites") == nil {
      let finder = FinderSidebar.favorites()
      if !finder.isEmpty { Prefs.favorites = finder }
    }
  }

  func applicationDidFinishLaunching(_ n: Notification) {
    let scripted = ProcessInfo.processInfo.environment["RF_SCRIPT"] != nil
    let event = NSAppleEventManager.shared().currentAppleEvent
    let atLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == keyAELaunchedAsLogInItem
    if !scripted && !atLogin { NSApp.activate() }
    let decided = Access.full || (!scripted && (atLogin || Access.request()))
    // Like Finder, it opens no window after login.
    if !openedSomething && !atLogin { newWindow(nil) }
    _ = RulesStore.shared
    Replacement.watch()
    if decided { SearchIndex.start() } else { indexOnReturn = !scripted }
  }

  /// The user went to System Settings. Allowing access there restarts the app; otherwise carry on without it.
  private var indexOnReturn = false
  func applicationDidBecomeActive(_ n: Notification) {
    if indexOnReturn {
      indexOnReturn = false
      SearchIndex.start()
    }
  }

  func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
    if !hasVisibleWindows { newWindow(nil) }
    return true
  }

  /// "Show in Finder" in other apps sends the same event as opening a file. So anything but folders is shown in its folder,
  /// and so are archives while rFinder stands in for Finder.
  func application(_ app: NSApplication, open urls: [URL]) {
    let places = urls.compactMap { url -> Place? in
      guard let place = Listing.item(at: url)?.destination else { return nil }
      if case .archive = place, Replacement.isOn { return nil }
      return place
    }
    if places.count < urls.count { reveal(urls) } else { places.forEach { _ = window(at: $0) } }
  }

  /// Shows files selected in their folder.
  func reveal(_ files: [URL]) {
    for (folder, urls) in Dictionary(grouping: files, by: { $0.deletingLastPathComponent().path }) {
      window(at: .folder(URL(fileURLWithPath: folder))).activePane?.reveal(Set(urls.map(\.path)))
    }
  }

  /// The window already showing a place, or a new one.
  private func window(at place: Place) -> BrowserWindow {
    openedSomething = true
    let w = windows.first { place.path != nil && $0.activePane?.model.place.path == place.path } ?? makeWindow(place)
    w.showWindow(nil)
    return w
  }

  func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
    if FileOps.shared.jobs.isEmpty { return .terminateNow }
    return FileOps.confirm("Files are still being copied.", "Quitting now leaves the copy unfinished.", "Quit Anyway") ? .terminateNow : .terminateCancel
  }

  func applicationWillTerminate(_ n: Notification) { try? FileManager.default.removeItem(at: FileOps.temporary) }

  func makeWindow(_ place: Place) -> BrowserWindow {
    let w = BrowserWindow(place)
    windows.append(w)
    return w
  }

  func closed(_ w: BrowserWindow) { windows.removeAll { $0 === w } }

  private var front: BrowserWindow? { NSApp.keyWindow?.windowController as? BrowserWindow ?? NSApp.mainWindow?.windowController as? BrowserWindow }

  @objc func newWindow(_ sender: Any?) {
    let old = NSApp.keyWindow
    let w = makeWindow(Self.startPlace)
    if let old, let new = w.window { new.setFrameTopLeftPoint(NSPoint(x: old.frame.minX + 24, y: old.frame.maxY - 24)) }
    w.showWindow(nil)
  }

  @objc func newTab(_ sender: Any?) { if let front { front.openTab(Self.startPlace) } else { newWindow(sender) } }
  @objc func showRules(_ sender: Any?) { RulesPanel.show() }
  @objc func showSettings(_ sender: Any?) { SettingsPanel.show() }
  @objc func emptyTrash(_ sender: Any?) { FileOps.shared.emptyTrash() }

  @objc func goTo(_ sender: NSMenuItem) {
    guard let path = sender.representedObject as? String else { return }
    if front == nil { newWindow(nil) }
    let place = path.isEmpty ? Place.recents : .folder(URL(fileURLWithPath: path))
    (front ?? windows.last)?.activePane?.go(place)
  }

  @objc func togglePref(_ sender: NSMenuItem) {
    switch sender.representedObject as? String {
    case "hidden": Prefs.showHidden.toggle()
    case "sizes": Prefs.folderSizes.toggle()
    case "path": Prefs.pathBar.toggle()
    case "status": Prefs.statusBar.toggle()
    default: break
    }
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    guard item.action == #selector(togglePref) else { return true }
    switch item.representedObject as? String {
    case "hidden": item.state = Prefs.showHidden ? .on : .off
    case "sizes": item.state = Prefs.folderSizes ? .on : .off
    case "path": item.title = Prefs.pathBar ? "Hide Path Bar" : "Show Path Bar"
    case "status": item.title = Prefs.statusBar ? "Hide Status Bar" : "Show Status Bar"
    default: break
    }
    return true
  }
}

/// The menu bar, in Finder's order and with Finder's shortcuts.
enum Menus {
  private typealias P = PaneController

  private static func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, tag: Int = 0, _ object: Any? = nil) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
    i.keyEquivalentModifierMask = mods
    i.tag = tag
    i.representedObject = object
    return i
  }

  static func views() -> [NSMenuItem] {
    ViewMode.allCases.map { item($0.title, #selector(P.setViewMode), "\($0.rawValue + 1)", tag: $0.rawValue) }
  }

  static func sorts() -> [NSMenuItem] {
    SortKey.allCases.map { item($0.title, #selector(P.sortBy), "\($0.rawValue + 1)", [.command, .control, .option], tag: Int($0.rawValue)) }
  }

  static func groups() -> [NSMenuItem] {
    GroupKey.allCases.map { item($0.title, #selector(P.groupBy), "\($0.rawValue)", [.command, .control], tag: Int($0.rawValue)) }
  }

  static func main() -> NSMenu {
    let bar = NSMenu()
    func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
      let m = NSMenu(title: title)
      items.forEach(m.addItem)
      let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      top.submenu = m
      bar.addItem(top)
      return m
    }
    func sub(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
      let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      i.submenu = NSMenu(title: title)
      items.forEach(i.submenu!.addItem)
      return i
    }
    func pref(_ title: String, _ name: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
      item(title, #selector(AppDelegate.togglePref), key, mods, name)
    }
    let line = { NSMenuItem.separator() }
    let home = NSHomeDirectory()
    let backspace = "\u{8}"
    let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
    let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
    let f5 = String(UnicodeScalar(NSF5FunctionKey)!)
    let f6 = String(UnicodeScalar(NSF6FunctionKey)!)

    _ = menu("rFinder", [
      item("About rFinder", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), line(),
      item("Settings…", #selector(AppDelegate.showSettings), ","), item("Downloads Rules…", #selector(AppDelegate.showRules), ",", [.command, .option]), line(),
      item("Empty Trash…", #selector(AppDelegate.emptyTrash), backspace, [.command, .shift]), line(),
      item("Hide rFinder", #selector(NSApplication.hide), "h"), item("Hide Others", #selector(NSApplication.hideOtherApplications), "h", [.command, .option]),
      item("Show All", #selector(NSApplication.unhideAllApplications)), line(), item("Quit rFinder", #selector(NSApplication.terminate), "q"),
    ])
    _ = menu("File", [
      item("New rFinder Window", #selector(AppDelegate.newWindow), "n"), item("New Folder", #selector(P.newFolder), "N"),
      item("New Folder with Selection", #selector(P.newFolderWithSelection), "n", [.command, .control]), item("New Tab", #selector(AppDelegate.newTab), "t"),
      item("Open", #selector(P.open(_:)), "o"), item("Open in New Tab", #selector(P.openInNewTab), "o", [.command, .control]),
      item("Close Window", #selector(NSWindow.performClose), "w"), line(), item("Get Info", #selector(P.getInfo), "i"),
      item("Rename", #selector(P.rename(_:))), item("Compress", #selector(P.compress)), item("Extract", #selector(P.extractHere)),
      item("Duplicate", #selector(P.duplicate(_:)), "d"), item("Make Alias", #selector(P.makeAlias), "a", [.command, .control]),
      item("Quick Look", #selector(P.showQuickLook), "y"), item("Show Original", #selector(P.showOriginal), "r"), item("Show in Apple’s Finder", #selector(P.revealInFinder)), line(),
      item("Copy to Other Pane", #selector(P.copyToOtherPane), f5, []), item("Move to Other Pane", #selector(P.moveToOtherPane), f6, []), line(),
      item("Share…", #selector(P.share)), item("Move to Trash", #selector(P.moveToTrash), backspace),
      item("Delete Immediately…", #selector(P.deleteImmediately), backspace, [.command, .option]), line(),
      sub("Tags", Tag.standard.map { t in
        let i = item(t.name, #selector(P.toggleTag(_:)), "", .command, t.name)
        i.image = t.dot()
        return i
      }), line(), item("Find", #selector(BrowserWindow.find), "f"),
    ])
    _ = menu("Edit", [
      item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "Z"), line(), item("Cut", #selector(NSText.cut), "x"),
      item("Copy", #selector(NSText.copy(_:)), "c"), item("Copy as Pathname", #selector(P.copyPathname), "c", [.command, .option]),
      item("Paste", #selector(NSText.paste), "v"), item("Move Item Here", #selector(P.pasteMove), "v", [.command, .option]),
      item("Select All", #selector(NSText.selectAll), "a"), item("Deselect All", #selector(P.deselectAllItems), "a", [.command, .option]),
    ])
    _ = menu("View", views() + [line(), sub("Group By", groups()), sub("Sort By", sorts()), line(),
      item("Show Dual Pane", #selector(BrowserWindow.toggleDualPane), "2", [.command, .option]),
      item("Show Preview", #selector(BrowserWindow.togglePreview), "P"), pref("Show Path Bar", "path", "p", [.command, .option]),
      pref("Hide Status Bar", "status", "/"), item("Toggle Sidebar", #selector(NSSplitViewController.toggleSidebar), "s", [.command, .control]), line(),
      pref("Show Hidden Files", "hidden", ".", [.command, .shift]), pref("Calculate All Sizes", "sizes"), line(),
      item("Customize Toolbar…", #selector(NSWindow.runToolbarCustomizationPalette)), item("Enter Full Screen", #selector(NSWindow.toggleFullScreen), "f", [.command, .control]),
    ])
    let go: [(String, String, String, NSEvent.ModifierFlags)] = [
      ("Recents", "", "F", .command), ("Documents", home + "/Documents", "O", .command), ("Desktop", home + "/Desktop", "D", .command),
      ("Downloads", home + "/Downloads", "l", [.command, .option]), ("Home", home, "H", .command), ("Computer", "/Volumes", "C", .command),
      ("Applications", "/Applications", "A", .command), ("Utilities", "/Applications/Utilities", "U", .command),
    ]
    _ = menu("Go", [item("Back", #selector(P.goBack), "["), item("Forward", #selector(P.goForward), "]"), item("Enclosing Folder", #selector(P.goUp), up), line()]
      + go.map { item($0.0, #selector(AppDelegate.goTo), $0.2, $0.3, $0.1) } + [line(), item("Go to Folder…", #selector(BrowserWindow.goToFolder), "G")])
    // ⌘↓ opens too. A hidden item keeps its shortcut.
    let open = item("Open Selection", #selector(P.open(_:)), down)
    open.isHidden = true
    open.allowsKeyEquivalentWhenHidden = true
    bar.items.last?.submenu?.addItem(open)
    NSApp.windowsMenu = menu("Window", [item("Minimize", #selector(NSWindow.performMiniaturize), "m"), item("Zoom", #selector(NSWindow.performZoom)), line(), item("Bring All to Front", #selector(NSApplication.arrangeInFront))])
    return bar
  }
}
