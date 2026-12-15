import AppKit

/// Finder's sidebar: Favorites, iCloud, Locations, Tags.
final class SidebarController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
  private final class Node {
    enum Kind { case section, place, tag, trash }
    let title: String
    let kind: Kind
    var place: Place?
    var symbol = "folder"
    var tag: Tag?
    var ejectable = false
    var children: [Node] = []
    init(_ title: String, _ kind: Kind, _ place: Place? = nil, symbol: String = "folder") {
      (self.title, self.kind, self.place, self.symbol) = (title, kind, place, symbol)
    }
  }

  weak var browser: BrowserWindow?
  private let outline = NSOutlineView()
  private var sections: [Node] = []
  private var syncing = false
  private static let rowType = NSPasteboard.PasteboardType("app.rfinder.favorite")

  override func loadView() {
    let scroll = NSScrollView()
    outline.headerView = nil
    outline.style = .sourceList
    outline.rowSizeStyle = .default
    outline.floatsGroupRows = false
    outline.indentationPerLevel = 0
    outline.allowsEmptySelection = true
    outline.addTableColumn(NSTableColumn(identifier: .init("main")))
    outline.outlineTableColumn = outline.tableColumns[0]
    outline.dataSource = self
    outline.delegate = self
    outline.registerForDraggedTypes(Cargo.types + [Self.rowType])
    outline.setDraggingSourceOperationMask([.move, .delete], forLocal: true)
    let menu = NSMenu()
    menu.delegate = self
    outline.menu = menu
    scroll.documentView = outline
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    view = scroll
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    rebuild()
    let n = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
      n.addObserver(self, selector: #selector(rebuild), name: name, object: nil)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(prefsChanged), name: Prefs.changed, object: nil)
  }

  @objc private func prefsChanged(_ n: Notification) {
    if n.object as? String == "favorites" { rebuild() }
  }

  private static func symbol(_ path: String) -> String {
    let home = NSHomeDirectory()
    return [
      "/Applications": "square.grid.3x3", home: "house", home + "/Desktop": "menubar.dock.rectangle", home + "/Documents": "doc",
      home + "/Downloads": "arrow.down.circle", home + "/Pictures": "photo", home + "/Movies": "film", home + "/Music": "music.note",
    ][path] ?? "folder"
  }

  @objc private func rebuild() {
    let fm = FileManager.default
    let favorites = Node("Favorites", .section)
    favorites.children = [Node("Recents", .place, .recents, symbol: "clock")]
    favorites.children += Prefs.favorites.filter(fm.fileExists(atPath:)).map {
      Node(fm.displayName(atPath: $0), .place, .folder(URL(fileURLWithPath: $0)), symbol: Self.symbol($0))
    }
    let cloud = Node("iCloud", .section)
    let drive = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Mobile Documents/com~apple~CloudDocs")
    if fm.fileExists(atPath: drive.path) { cloud.children = [Node("iCloud Drive", .place, .folder(drive), symbol: "icloud")] }
    let locations = Node("Locations", .section)
    let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsRootFileSystemKey]
    for url in fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes) ?? [] {
      guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
      let root = v.volumeIsRootFileSystem == true
      let symbol = v.volumeIsLocal == false ? "globe" : v.volumeIsInternal == true ? "internaldrive" : "externaldrive"
      let node = Node(v.volumeName ?? url.lastPathComponent, .place, .folder(url), symbol: symbol)
      node.ejectable = !root && (v.volumeIsEjectable == true || v.volumeIsRemovable == true || v.volumeIsInternal != true)
      locations.children.append(node)
    }
    let trash = URL(fileURLWithPath: NSHomeDirectory() + "/.Trash")
    locations.children.append(Node("Trash", .trash, .folder(trash), symbol: "trash"))
    let tags = Node("Tags", .section)
    tags.children = Tag.standard.map { tag in
      let n = Node(tag.name, .tag, .tag(tag.name))
      n.tag = tag
      return n
    }
    syncing = true
    sections = [favorites, cloud, locations, tags].filter { !$0.children.isEmpty }
    outline.reloadData()
    sections.forEach { outline.expandItem($0) }
    syncing = false
    sync()
  }

  /// Highlights the row for the folder being shown, if it has one.
  func sync() {
    guard let place = browser?.activePane?.model.place else { return }
    syncing = true
    defer { syncing = false }
    for row in 0..<outline.numberOfRows where (outline.item(atRow: row) as? Node)?.place == place {
      if outline.selectedRow != row { outline.selectRowIndexes([row], byExtendingSelection: false) }
      return
    }
    outline.deselectAll(nil)
  }

  // MARK: Outline

  func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? Node)?.children.count ?? (item == nil ? sections.count : 0) }
  func outlineView(_ o: NSOutlineView, child i: Int, ofItem item: Any?) -> Any { (item as? Node)?.children[i] ?? sections[i] }
  func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.kind == .section }
  func outlineView(_ o: NSOutlineView, isGroupItem item: Any) -> Bool { (item as? Node)?.kind == .section }
  func outlineView(_ o: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? Node)?.kind != .section }

  func outlineView(_ o: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
    guard let node = item as? Node else { return nil }
    let cell = NSTableCellView()
    let text = NSTextField(labelWithString: node.title)
    text.lineBreakMode = .byTruncatingTail
    text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    cell.textField = text
    let stack = NSStackView(views: [text])
    stack.spacing = 6
    if node.kind != .section {
      let image = NSImageView(image: node.tag?.dot() ?? NSImage(systemSymbolName: node.symbol, accessibilityDescription: nil) ?? NSImage())
      image.widthAnchor.constraint(equalToConstant: 20).isActive = true
      stack.insertArrangedSubview(image, at: 0)
      cell.imageView = image
    }
    if node.ejectable {
      let eject = NSButton(image: NSImage(systemSymbolName: "eject.fill", accessibilityDescription: "Eject")!, target: self, action: #selector(ejectClicked))
      eject.isBordered = false
      eject.contentTintColor = .secondaryLabelColor
      stack.addArrangedSubview(eject)
    }
    stack.translatesAutoresizingMaskIntoConstraints = false
    cell.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
      stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
    ])
    return cell
  }

  func outlineViewSelectionDidChange(_ n: Notification) {
    guard !syncing, let node = outline.item(atRow: outline.selectedRow) as? Node, let place = node.place else { return }
    browser?.activePane?.go(place)
    if let key = browser?.activePane?.fileView.keyView { view.window?.makeFirstResponder(key) }
  }

  // MARK: Menu

  private var clicked: Node? { outline.item(atRow: outline.clickedRow) as? Node }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    guard let node = clicked, node.kind != .section else { return }
    func add(_ title: String, _ action: Selector) { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
    add("Open in New Tab", #selector(openTab))
    if case .folder(let u)? = node.place {
      if node.kind == .trash { add("Empty Trash…", #selector(emptyTrash)) } else { add("Get Info", #selector(info)) }
      if u.path == RulesStore.folder.path { menu.addItem(withTitle: "Downloads Rules…", action: #selector(AppDelegate.showRules), keyEquivalent: "") }
      if Prefs.favorites.contains(u.path), !node.ejectable { add("Remove from Sidebar", #selector(removeFavorite)) }
    }
    if node.ejectable { add("Eject “\(node.title)”", #selector(ejectMenu)) }
  }

  @objc private func openTab() { clicked?.place.map { browser?.openTab($0) } }
  @objc private func emptyTrash() { FileOps.shared.emptyTrash() }
  @objc private func info() { clicked?.place?.folder.map(InfoPanel.show) }
  @objc private func removeFavorite() { (clicked?.place?.folder?.path).map { p in Prefs.favorites.removeAll { $0 == p } } }
  @objc private func ejectMenu() { clicked.map(eject) }
  @objc private func ejectClicked(_ sender: NSButton) { (outline.item(atRow: outline.row(for: sender)) as? Node).map(eject) }

  private func eject(_ node: Node) {
    guard let url = node.place?.folder else { return }
    FileManager.default.unmountVolume(at: url, options: [.allPartitionsAndEjectDisk, .withoutUI]) { error in
      if let error { DispatchQueue.main.async { FileOps.report("“\(node.title)” can’t be ejected.", [error.localizedDescription]) } }
    }
  }

  // MARK: Drag and drop

  func outlineView(_ o: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
    guard let node = item as? Node, let path = node.place?.folder?.path, Prefs.favorites.contains(path), !node.ejectable else { return nil }
    let p = NSPasteboardItem()
    p.setString(path, forType: Self.rowType)
    return p
  }

  func outlineView(_ o: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex i: Int) -> NSDragOperation {
    let node = item as? Node
    let between = node === sections.first && i > 0
    if info.draggingPasteboard.string(forType: Self.rowType) != nil { return between ? .move : [] }
    if between, case .files? = Cargo.read(info.draggingPasteboard) { return .link }
    if node?.kind == .trash { return .move }
    return i == NSOutlineViewDropOnItemIndex ? browser?.activePane?.dropOperation(info, into: node?.place?.folder) ?? [] : []
  }

  func outlineView(_ o: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex i: Int) -> Bool {
    let node = item as? Node
    var added: [String] = []
    if let path = info.draggingPasteboard.string(forType: Self.rowType) {
      added = [path]
    } else if case .files(let urls)? = Cargo.read(info.draggingPasteboard) {
      if node?.kind == .trash {
        FileOps.shared.trash(urls)
        return true
      }
      added = urls.filter(\.hasDirectoryPath).map(\.path)
    }
    guard i > 0 else { return browser?.activePane?.drop(info, into: node?.place?.folder) ?? false }
    if added.isEmpty { return false }
    // "Recents" is always first, and paths already listed move to the new spot.
    var list = Prefs.favorites
    let at = i - 1 - list.prefix(i - 1).filter(added.contains).count
    list.removeAll(where: added.contains)
    list.insert(contentsOf: added, at: min(max(0, at), list.count))
    Prefs.favorites = list
    return true
  }
}
