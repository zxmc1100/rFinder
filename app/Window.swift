import AppKit
import SwiftUI

/// A Finder window: sidebar, toolbar, one pane (or two), optional preview.
final class BrowserWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSSearchFieldDelegate, NSMenuItemValidation {
  private let split = NSSplitViewController()
  private let panesController = NSSplitViewController()
  let sidebar = SidebarController()
  private let previewHost = NSHostingController(rootView: InfoPane(item: nil))
  private var previewItem: NSSplitViewItem!
  private(set) var panes: [PaneController] = []
  private(set) weak var activePane: PaneController?
  private let searchItem = NSSearchToolbarItem(itemIdentifier: .init("search"))
  private let navigation = NSToolbarItemGroup(
    itemIdentifier: .init("navigation"), images: ["chevron.left", "chevron.right"].map { NSImage(systemSymbolName: $0, accessibilityDescription: nil)! },
    selectionMode: .momentary, labels: ["Back", "Forward"], target: nil, action: nil)
  private let views = NSToolbarItemGroup(
    itemIdentifier: .init("views"), images: ViewMode.allCases.map { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: $0.title)! },
    selectionMode: .selectOne, labels: ["Icons", "List", "Columns", "Gallery"], target: nil, action: nil)

  var isDual: Bool { panes.count > 1 }
  var otherPane: PaneController? { panes.first { $0 !== activePane } }

  init(_ place: Place) {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 920, height: 520), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    super.init(window: window)
    window.delegate = self
    window.tabbingIdentifier = "browser"
    window.tabbingMode = .automatic
    window.isReleasedWhenClosed = false
    window.minSize = NSSize(width: 480, height: 280)

    sidebar.browser = self
    let side = NSSplitViewItem(sidebarWithViewController: sidebar)
    (side.minimumThickness, side.maximumThickness) = (150, 320)
    split.addSplitViewItem(side)
    split.addSplitViewItem(NSSplitViewItem(viewController: panesController))
    previewItem = NSSplitViewItem(inspectorWithViewController: previewHost)
    (previewItem.minimumThickness, previewItem.maximumThickness, previewItem.isCollapsed) = (220, 420, true)
    split.addSplitViewItem(previewItem)
    split.splitView.autosaveName = "sidebar"
    addPane(place)
    window.contentViewController = split
    window.setContentSize(NSSize(width: 920, height: 520))

    navigation.isNavigational = true
    navigation.target = self
    navigation.action = #selector(navigate)
    views.target = self
    views.action = #selector(pickView)
    searchItem.searchField.delegate = self
    let toolbar = NSToolbar(identifier: "browser")
    toolbar.delegate = self
    toolbar.displayMode = .iconOnly
    toolbar.allowsUserCustomization = true
    toolbar.autosavesConfiguration = true
    window.toolbar = toolbar
    window.toolbarStyle = .unified
    window.center()
    window.setFrameAutosaveName("browser")
    paneChanged(panes[0])
    window.initialFirstResponder = panes[0].fileView.keyView
  }

  required init?(coder: NSCoder) { fatalError() }

  // MARK: Panes

  private func addPane(_ place: Place) {
    let pane = PaneController(place)
    pane.browser = self
    panes.append(pane)
    if activePane == nil { activePane = pane }
    let item = NSSplitViewItem(viewController: pane)
    item.minimumThickness = 240
    panesController.addSplitViewItem(item)
  }

  @objc func toggleDualPane(_ sender: Any?) {
    if isDual {
      // The pane being used stays.
      guard let gone = otherPane, let item = panesController.splitViewItem(for: gone) else { return }
      panes.removeAll { $0 === gone }
      panesController.removeSplitViewItem(item)
    } else {
      addPane(activePane?.model.place ?? .folder(URL(fileURLWithPath: NSHomeDirectory())))
      let w = panesController.splitView.bounds.width
      panesController.splitView.setPosition(w / 2, ofDividerAt: 0)
    }
    panes.forEach { $0.refreshBars() }
  }

  func switchPane() {
    guard let other = otherPane else { return }
    window?.makeFirstResponder(other.fileView.keyView)
  }

  func activate(_ pane: PaneController) {
    guard activePane !== pane else { return }
    activePane = pane
    panes.forEach { $0.refreshBars() }
    paneChanged(pane)
  }

  /// Commands reach the active pane even while the sidebar or search field has focus.
  override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
    if let pane = activePane, pane.responds(to: action) { return pane }
    return super.supplementalTarget(forAction: action, sender: sender)
  }

  func paneChanged(_ pane: PaneController) {
    guard pane === activePane, let window else { return }
    window.title = pane.model.place.title
    window.representedURL = pane.model.place.folder
    window.standardWindowButton(.documentIconButton)?.image = pane.model.place.path.map { Icons.icon(path: $0) }
    (navigation.subitems[0].isEnabled, navigation.subitems[1].isEnabled) = (pane.canGoBack, pane.canGoForward)
    views.selectedIndex = pane.mode.rawValue
    sidebar.sync()
    if !previewItem.isCollapsed {
      let items = pane.selection
      let current = pane.model.place.folder.flatMap { Listing.item(at: $0) }
      previewHost.rootView = InfoPane(item: items.count == 1 ? items[0] : items.isEmpty ? current : nil, count: items.count)
    }
  }

  func openTab(_ place: Place) {
    let new = AppDelegate.shared.makeWindow(place)
    if let w = new.window { window?.addTabbedWindow(w, ordered: .above) }
    new.window?.makeKeyAndOrderFront(nil)
  }

  override func newWindowForTab(_ sender: Any?) { openTab(activePane?.model.place ?? AppDelegate.startPlace) }

  func windowWillClose(_ n: Notification) { AppDelegate.shared.closed(self) }
  func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { FileOps.shared.undo }

  // MARK: Toolbar

  @objc private func navigate(_ sender: NSToolbarItemGroup) {
    if sender.selectedIndex == 0 { activePane?.goBack(nil) } else { activePane?.goForward(nil) }
  }

  @objc private func pickView(_ sender: NSToolbarItemGroup) { activePane?.setViewMode(sender) }

  func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.toggleSidebar, .sidebarTrackingSeparator, .init("navigation"), .flexibleSpace, .init("views"), .init("arrange"), .space, .init("share"), .init("tags"), .init("actions"), .space, .init("search")]
  }

  func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(t) + ["trash", "newFolder", "quickLook", "info", "dual"].map { .init($0) }
  }

  func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
    func button(_ label: String, _ symbol: String, _ action: Selector) -> NSToolbarItem {
      let item = NSToolbarItem(itemIdentifier: id)
      (item.label, item.paletteLabel, item.toolTip) = (label, label, label)
      item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
      item.isBordered = true
      item.action = action
      return item
    }
    func menu(_ label: String, _ symbol: String, arrow: Bool = true, _ fill: @escaping () -> [NSMenuItem]) -> NSToolbarItem {
      let item = NSMenuToolbarItem(itemIdentifier: id)
      item.showsIndicator = arrow
      (item.label, item.paletteLabel, item.toolTip) = (label, label, label)
      item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
      item.menu = LiveMenu(fill)
      return item
    }
    switch id.rawValue {
    case "navigation": return navigation
    case "views": return views
    case "search": return searchItem
    case "arrange":
      return menu("Group", "square.grid.3x1.below.line.grid.1x2") { [.sectionHeader(title: "Group By")] + Menus.groups() + [.sectionHeader(title: "Sort By")] + Menus.sorts() }
    case "share": return button("Share", "square.and.arrow.up", #selector(shareFromToolbar))
    case "tags": return menu("Tags", "tag", arrow: false) { [weak self] in self?.activePane?.tagItems() ?? [] }
    case "actions":
      return menu("More", "ellipsis.circle") { [weak self] in
        guard let m = self?.activePane?.contextMenu() else { return [] }
        if Replacement.isOn {
          // Without a Dock icon macOS gives an app no menu bar.
          let all = NSMenuItem(title: "All Commands", action: nil, keyEquivalent: "")
          all.submenu = Menus.main()
          m.addItem(.separator())
          m.addItem(all)
        }
        return m.items.map { i in m.removeItem(i); return i }
      }
    case "trash": return button("Delete", "trash", #selector(PaneController.moveToTrash))
    case "newFolder": return button("New Folder", "folder.badge.plus", #selector(PaneController.newFolder))
    case "quickLook": return button("Quick Look", "eye", #selector(PaneController.showQuickLook))
    case "info": return button("Get Info", "info.circle", #selector(PaneController.getInfo))
    case "dual": return button("Dual Pane", "rectangle.split.2x1", #selector(toggleDualPane))
    default: return nil
    }
  }

  @objc private func shareFromToolbar(_ sender: Any?) { activePane?.share(nil) }

  // MARK: Search

  func controlTextDidChange(_ n: Notification) { activePane?.search(searchItem.searchField.stringValue) }
  func searchFieldDidEndSearching(_ f: NSSearchField) { activePane?.endSearch() }

  func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
    // Return and Down jump from the query into the results.
    guard s == #selector(insertNewline) || s == #selector(moveDown), let pane = activePane else { return false }
    window?.makeFirstResponder(pane.fileView.keyView)
    if pane.selection.isEmpty, let first = pane.model.listing?[0] { pane.fileView.select([first.path], reveal: true) }
    return true
  }

  func clearSearchField() {
    searchItem.searchField.stringValue = ""
    searchItem.endSearchInteraction()
  }

  @objc func find(_ sender: Any?) { searchItem.beginSearchInteraction() }

  // MARK: Window commands

  @objc func togglePreview(_ sender: Any?) {
    previewItem.animator().isCollapsed.toggle()
    if let pane = activePane { paneChanged(pane) }
  }

  @objc func goToFolder(_ sender: Any?) {
    let alert = NSAlert()
    alert.messageText = "Go to the folder:"
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
    field.stringValue = activePane?.model.place.path ?? "~/"
    alert.accessoryView = field
    alert.addButton(withTitle: "Go")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    guard let window else { return }
    alert.beginSheetModal(for: window) { [weak self] r in
      guard r == .alertFirstButtonReturn else { return }
      let path = ((field.stringValue as NSString).expandingTildeInPath as NSString).standardizingPath
      var isDir: ObjCBool = false
      guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
        return FileOps.report("The folder can’t be found.", [path])
      }
      let url = URL(fileURLWithPath: path)
      self?.activePane?.go(.folder(isDir.boolValue ? url : url.deletingLastPathComponent()), select: isDir.boolValue ? [] : [path])
    }
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(toggleDualPane): item.title = isDual ? "Hide Dual Pane" : "Show Dual Pane"
    case #selector(togglePreview): item.title = previewItem.isCollapsed ? "Show Preview" : "Hide Preview"
    default: break
    }
    return true
  }
}

/// A toolbar menu that is rebuilt every time it opens.
final class LiveMenu: NSMenu, NSMenuDelegate {
  private let fill: () -> [NSMenuItem]
  init(_ fill: @escaping () -> [NSMenuItem]) {
    self.fill = fill
    super.init(title: "")
    delegate = self
  }
  required init(coder: NSCoder) { fatalError() }
  func menuNeedsUpdate(_ menu: NSMenu) {
    removeAllItems()
    fill().forEach(addItem)
  }
}

extension Listing {
  /// One file as an `Item`, for panels that start from a URL.
  static func item(at url: URL) -> Item? {
    guard case .success(let l) = read(.folder(url.deletingLastPathComponent())) else { return nil }
    l.arrangeAll()
    return (0..<l.count).lazy.compactMap { l[$0] }.first { $0.name == url.lastPathComponent }
  }
}
