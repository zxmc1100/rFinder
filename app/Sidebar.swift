import AppKit

/// Finder's sidebar: Recents, Favorites, Locations, Tags.
final class SidebarController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
  private final class Node {
    enum Kind { case section, place, tag, allTags, trash, airDrop }
    let title: String
    let kind: Kind
    var place: Place?
    var symbol = "folder"
    /// Takes the place of the symbol.
    var image: NSImage?
    var tag: Tag?
    var ejectable = false
    var isLocation = false
    var children: [Node] = []
    init(_ title: String, _ kind: Kind, _ place: Place? = nil, symbol: String = "folder") {
      (self.title, self.kind, self.place, self.symbol) = (title, kind, place, symbol)
    }
  }

  weak var browser: BrowserWindow?
  private let outline = NSOutlineView()
  private var sections: [Node] = []
  private var favorites = Node("Favorites", .section)
  private var syncing = false
  /// Filled by "All Tags…".
  private var allTags: [Tag]?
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

  /// Finder's own drawings, for the two that SF Symbols lacks.
  private static func finderIcon(_ name: String) -> NSImage? {
    let image = NSImage(contentsOfFile: "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/\(name).icns")
    image?.isTemplate = true
    image?.size = NSSize(width: 18, height: 18)
    return image
  }

  @objc private func rebuild() {
    let fm = FileManager.default
    let recents = Node("Recents", .place, .recents, symbol: "clock")
    favorites = Node("Favorites", .section)
    favorites.children = Prefs.favorites.filter(fm.fileExists(atPath:)).map {
      let node = Node(fm.displayName(atPath: $0), .place, .folder(URL(fileURLWithPath: $0)), symbol: Self.symbol($0))
      if $0 == "/Applications" { node.image = Self.finderIcon("SidebarApplicationsFolder") }
      return node
    }
    let drive = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Mobile Documents/com~apple~CloudDocs")
    let icloud = fm.fileExists(atPath: drive.path) ? Node("iCloud Drive", .place, .folder(drive), symbol: "icloud") : nil
    let trash = Node("Trash", .trash, .folder(URL(fileURLWithPath: Trash.home)), symbol: "trash")
    let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsRootFileSystemKey]
    var disks: [(path: String, isRoot: Bool, node: Node)] = []
    for url in fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes) ?? [] {
      guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
      let root = v.volumeIsRootFileSystem == true
      let symbol = v.volumeIsLocal == false ? "globe" : v.volumeIsInternal == true ? "internaldrive" : "externaldrive"
      let node = Node(v.volumeName ?? url.lastPathComponent, .place, .folder(url), symbol: symbol)
      node.ejectable = !root && (v.volumeIsEjectable == true || v.volumeIsRemovable == true || v.volumeIsInternal != true)
      disks.append((url.path, root, node))
    }
    // Finder's locations in Finder's order. What it hides stays hidden, except disks that were just connected.
    let finder = FinderSidebar.locations()
    let locations = Node("Locations", .section)
    for entry in finder {
      switch entry.url.absoluteString {
      case "x-apple-finder:icloud": icloud.map { locations.children.insert($0, at: 0) }
      case "nwnode://domain-AirDrop":
        let node = Node("AirDrop", .airDrop, symbol: "dot.radiowaves.left.and.right")
        node.image = Self.finderIcon("SidebarAirDrop")
        locations.children.append(node)
      case "x-finder:Trash": locations.children.append(trash)
      case _ where entry.url.isFileURL && entry.url.hasDirectoryPath:
        let path = entry.url.path
        if let disk = disks.first(where: { $0.path == path }) {
          locations.children.append(disk.node)
        } else if path.contains("/Library/CloudStorage/") {
          // "OneDrive-Company" is how the folder is called; Finder shows the service.
          let name = entry.name == entry.url.lastPathComponent ? String(entry.name.prefix { $0 != "-" }) : entry.name
          let node = Node(name, .place, .folder(entry.url), symbol: "cloud")
          node.image = entry.provider.flatMap(FinderSidebar.logo)
          locations.children.append(node)
        } else {
          locations.children.append(Node(fm.displayName(atPath: path), .place, .folder(entry.url), symbol: Self.symbol(path)))
        }
      default: break
      }
    }
    let listed = Set(locations.children.compactMap { $0.place?.path })
    locations.children += disks.filter { !listed.contains($0.path) && (finder.isEmpty || !$0.isRoot) }.map(\.node)
    if finder.isEmpty { locations.children.append(trash) }
    let cloud = Node("iCloud", .section)
    if let icloud, !locations.children.contains(where: { $0 === icloud }) { cloud.children = [icloud] }
    for node in locations.children { node.isLocation = true }
    let tags = Node("Tags", .section)
    tags.children = (allTags ?? Tag.standard).map { tag in
      let n = Node(tag.name, .tag, .tag(tag.name))
      n.tag = tag
      return n
    }
    if allTags == nil { tags.children.append(Node("All Tags…", .allTags, symbol: "circlebadge.2")) }
    syncing = true
    sections = [recents, favorites] + [cloud, locations, tags].filter { !$0.children.isEmpty }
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

  /// For the test script.
  func click(_ title: String) {
    let row = (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? Node)?.title == title }
    if let row { outline.selectRowIndexes([row], byExtendingSelection: false) }
  }
  var titles: [String] { sections.map { $0.kind == .section ? "\($0.title): \($0.children.map(\.title))" : $0.title } }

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
    text.allowsExpansionToolTips = true
    text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    cell.textField = text
    let stack = NSStackView(views: [text])
    stack.spacing = 6
    if node.kind != .section {
      let image = NSImageView(image: node.tag?.dot() ?? node.image ?? NSImage(systemSymbolName: node.symbol, accessibilityDescription: nil) ?? NSImage())
      image.widthAnchor.constraint(equalToConstant: 20).isActive = true
      if node.isLocation || node.kind == .allTags { image.contentTintColor = .secondaryLabelColor }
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
    if favorites.children.contains(where: { $0 === node }), let path = node.place?.path, FinderSidebar.isInCloud(path) {
      let badge = NSImageView(image: NSImage(systemSymbolName: "icloud", accessibilityDescription: "In iCloud Drive")!)
      badge.contentTintColor = .tertiaryLabelColor
      badge.translatesAutoresizingMaskIntoConstraints = false
      cell.addSubview(badge)
      NSLayoutConstraint.activate([
        badge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4), badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        stack.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -4),
      ])
    }
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
      stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
    ])
    return cell
  }

  func outlineViewSelectionDidChange(_ n: Notification) {
    guard !syncing, let node = outline.item(atRow: outline.selectedRow) as? Node else { return }
    if node.kind == .airDrop {
      // Only Finder has an AirDrop window.
      NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app/Contents/Applications/AirDrop.app"))
      return sync()
    }
    if node.kind == .allTags {
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        let tags = Tag.all()
        DispatchQueue.main.async {
          self?.allTags = tags
          self?.rebuild()
        }
      }
      return sync()
    }
    guard let place = node.place else { return }
    browser?.activePane?.go(place)
    if let key = browser?.activePane?.fileView.keyView { view.window?.makeFirstResponder(key) }
  }

  // MARK: Menu

  private var clicked: Node? { outline.item(atRow: outline.clickedRow) as? Node }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    guard let node = clicked, node.kind != .section, node.kind != .airDrop, node.kind != .allTags else { return }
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
    let between = node === favorites && i >= 0
    if info.draggingPasteboard.string(forType: Self.rowType) != nil { return between ? .move : [] }
    if between, case .files? = Cargo.read(info.draggingPasteboard) { return .link }
    if node?.kind == .trash { return .move }
    if node?.kind == .airDrop { return .copy }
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
      if node?.kind == .airDrop {
        NSSharingService(named: .sendViaAirDrop)?.perform(withItems: urls)
        return true
      }
      added = urls.filter(\.hasDirectoryPath).map(\.path)
    }
    guard node === favorites, i >= 0 else { return browser?.activePane?.drop(info, into: node?.place?.folder) ?? false }
    if added.isEmpty { return false }
    // Paths already listed move to the new spot.
    var list = Prefs.favorites
    let at = i - list.prefix(i).filter(added.contains).count
    list.removeAll(where: added.contains)
    list.insert(contentsOf: added, at: min(max(0, at), list.count))
    Prefs.favorites = list
    return true
  }
}
