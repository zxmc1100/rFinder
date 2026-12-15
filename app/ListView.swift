import AppKit

/// What the pane needs from each of Finder's four views.
protocol FileView: NSView {
  /// The pane's model has new contents; `fresh` when it is a different place.
  func show(fresh: Bool)
  var selection: [Item] { get }
  func select(_ paths: Set<String>, reveal: Bool)
  func rename(_ path: String)
  var keyView: NSView { get }
  func frameOnScreen(of path: String) -> NSRect
}

/// File name that can be edited in place, with the extension left out of the selection.
final class NameField: NSTextField, NSTextFieldDelegate {
  weak var pane: PaneController?
  var item: Item? { didSet { stringValue = item?.displayName ?? "" } }
  var onEnd: (() -> Void)?
  private var cancelled = false
  private(set) var isRenaming = false { didSet { superview?.needsLayout = true } }

  /// Shown without it, so renaming neither shows nor loses it.
  private var hiddenExtension: String { item.map { String($0.name.dropFirst($0.displayName.count)) } ?? "" }

  /// While renaming, the box is as wide as the text, as in Finder.
  var renamingWidth: CGFloat { ceil((stringValue as NSString).size(withAttributes: [.font: font ?? .systemFont(ofSize: 13)]).width) + 8 }
  func controlTextDidChange(_ note: Notification) { superview?.needsLayout = true }

  convenience init(pane: PaneController) {
    self.init(labelWithString: "")
    self.pane = pane
    delegate = self
    isEditable = true
    focusRingType = .default
    lineBreakMode = .byTruncatingMiddle
    cell?.truncatesLastVisibleLine = true
    allowsExpansionToolTips = true
  }

  override func becomeFirstResponder() -> Bool {
    guard let item, item.archive == nil, let pane, pane.selection.count == 1, !pane.clickBecameDrag else {
      DispatchQueue.main.async { self.returnFocus() }
      return false
    }
    let shown = item.displayName
    stringValue = shown
    cancelled = false
    (drawsBackground, backgroundColor, textColor) = (true, .textBackgroundColor, .labelColor)
    guard super.becomeFirstResponder() else { return false }
    isRenaming = true
    let stem = item.isFolder || !hiddenExtension.isEmpty ? shown : (shown as NSString).deletingPathExtension
    DispatchQueue.main.async { self.currentEditor()?.selectedRange = NSRange(location: 0, length: (stem as NSString).length) }
    return true
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard selector == #selector(cancelOperation) else { return false }
    cancelRename()
    return true
  }

  func cancelRename() {
    cancelled = true
    window?.makeFirstResponder(pane?.fileView.keyView)
  }

  /// The window keeps the focus when a field gives it up or refuses it, and then the keyboard does nothing.
  private func returnFocus() {
    if let pane, let window = pane.view.window, window.firstResponder === window { window.makeFirstResponder(pane.fileView.keyView) }
  }

  func controlTextDidEndEditing(_ note: Notification) {
    drawsBackground = false
    isRenaming = false
    guard let item else { return }
    let typed = stringValue.replacingOccurrences(of: "/", with: ":")
    let name = typed.lowercased().hasSuffix(hiddenExtension.lowercased()) ? typed : typed + hiddenExtension
    stringValue = item.displayName
    if !cancelled && !typed.isEmpty && name != item.name { pane?.commitRename(item, to: name) }
    let ended = onEnd
    DispatchQueue.main.async {
      ended?()
      self.returnFocus()
      self.pane?.renameEnded()
    }
  }
}

/// Table shared by list and column view.
final class FileTable: NSTableView {
  weak var pane: PaneController?

  init(pane: PaneController) {
    super.init(frame: .zero)
    self.pane = pane
    style = .inset
    rowHeight = 24
    intercellSpacing = NSSize(width: 8, height: 0)
    allowsMultipleSelection = true
    allowsTypeSelect = false
    usesAutomaticRowHeights = false
    registerForDraggedTypes(Cargo.types)
    setDraggingSourceOperationMask([.copy, .move, .generic, .link, .delete], forLocal: true)
    setDraggingSourceOperationMask([.copy, .move, .generic, .link, .delete], forLocal: false)
    doubleAction = #selector(PaneController.doubleClicked(_:))
    target = pane
  }

  required init?(coder: NSCoder) { fatalError() }

  override func keyDown(with e: NSEvent) {
    if pane?.handleKey(e) != true { super.keyDown(with: e) }
  }

  override func becomeFirstResponder() -> Bool {
    let ok = super.becomeFirstResponder()
    if ok { pane?.activate() }
    return ok
  }

  override func mouseDown(with e: NSEvent) {
    pane?.clickBecameDrag = false
    super.mouseDown(with: e)
  }

  override func draggingSession(_ session: NSDraggingSession, endedAt at: NSPoint, operation: NSDragOperation) {
    super.draggingSession(session, endedAt: at, operation: operation)
    pane?.dragEnded(session.draggingPasteboard, operation)
  }

  /// Finder drags the icon and the name; a table would drag the whole row with its date and size.
  func showNames(_ session: NSDraggingSession, _ rows: IndexSet) {
    pane?.clickBecameDrag = true
    let rows = Array(rows)
    session.enumerateDraggingItems(options: [], for: self, classes: [NSPasteboardItem.self], searchOptions: [:]) { dragged, i, _ in
      guard rows.indices.contains(i), let (frame, picture) = self.dragPicture(rows[i]) else { return dragged.imageComponentsProvider = nil }
      dragged.setDraggingFrame(frame, contents: picture)
    }
  }

  /// Nil for rows scrolled out of view.
  func dragPicture(_ row: Int) -> (NSRect, NSImage)? {
    let column = max(0, self.column(withIdentifier: .init("name")))
    guard let cell = view(atColumn: column, row: row, makeIfNecessary: false) as? NameCell, let icon = cell.icon.image else { return nil }
    let name = NSAttributedString(string: cell.name.stringValue, attributes: [.font: cell.name.font ?? .systemFont(ofSize: 13), .foregroundColor: NSColor.white])
    let text = min(ceil(name.size().width), cell.name.frame.width)
    let size = NSSize(width: 16 + 4 + text + 12, height: 20)
    let picture = NSImage(size: size, flipped: false) { _ in
      icon.draw(in: NSRect(x: 0, y: 2, width: 16, height: 16))
      NSColor.selectedRust.setFill()
      NSBezierPath(roundedRect: NSRect(x: 20, y: 0, width: text + 12, height: 20), xRadius: 6, yRadius: 6).fill()
      name.draw(with: NSRect(x: 26, y: 5, width: text, height: 16), options: [.truncatesLastVisibleLine])
      return true
    }
    let at = convert(cell.icon.frame, from: cell)
    return (NSRect(x: at.minX, y: at.midY - 10, width: size.width, height: size.height), picture)
  }

  override func menu(for e: NSEvent) -> NSMenu? {
    window?.makeFirstResponder(self)
    let row = row(at: convert(e.locationInWindow, from: nil))
    if row < 0 { deselectAll(nil) } else if !selectedRowIndexes.contains(row) { selectRowIndexes([row], byExtendingSelection: false) }
    return pane?.contextMenu()
  }
}

/// Rounded like Finder's. The darker rust keeps folder icons and white text readable on it.
final class FileRow: NSTableRowView {
  override func drawSelection(in dirty: NSRect) {
    guard selectionHighlightStyle != .none else { return }
    (isEmphasized ? NSColor.selectedRust : .unemphasizedSelectedContentBackgroundColor).setFill()
    let r = bounds.insetBy(dx: 10, dy: 0)
    let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
    // Neighbouring selected rows join into one block.
    if isPreviousRowSelected { path.appendRect(NSRect(x: r.minX, y: r.minY, width: r.width, height: r.height / 2)) }
    if isNextRowSelected { path.appendRect(NSRect(x: r.minX, y: r.midY, width: r.width, height: r.height / 2)) }
    path.fill()
  }
}

final class NameCell: NSTableCellView {
  let triangle = NSButton()
  let icon = NSImageView()
  let dots = NSImageView()
  let name: NameField
  var depth = 0
  var hasTriangle = false
  var showsChevron = false
  private let chevron = NSImageView(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)!)

  init(pane: PaneController) {
    name = NameField(pane: pane)
    super.init(frame: .zero)
    triangle.isBordered = false
    triangle.imagePosition = .imageOnly
    triangle.contentTintColor = .secondaryLabelColor
    triangle.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
    chevron.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
    chevron.contentTintColor = .tertiaryLabelColor
    icon.imageScaling = .scaleProportionallyUpOrDown
    dots.imageAlignment = .alignRight
    for v in [triangle, icon, name, dots, chevron] as [NSView] { addSubview(v) }
    textField = name
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    var x: CGFloat = 0
    let h = bounds.height
    triangle.isHidden = !hasTriangle
    if !showsChevron {
      x = CGFloat(depth) * 16
      triangle.frame = NSRect(x: x, y: (h - 16) / 2, width: 14, height: 16)
      x += 17
    }
    icon.frame = NSRect(x: x, y: (h - 16) / 2, width: 16, height: 16)
    x += 22
    var right = bounds.width
    chevron.isHidden = !showsChevron || !hasTriangle
    if showsChevron {
      right -= 10
      chevron.frame = NSRect(x: right, y: (h - 10) / 2, width: 8, height: 10)
      right -= 4
    }
    if let image = dots.image {
      right -= image.size.width
      dots.frame = NSRect(x: right, y: (h - image.size.height) / 2, width: image.size.width, height: image.size.height)
      right -= 4
    }
    let room = max(20, right - x)
    name.frame = NSRect(x: x, y: (h - 17) / 2, width: name.isRenaming ? min(room, name.renamingWidth) : room, height: 17)
  }

  func show(_ item: Item, scale: CGFloat) {
    name.item = item
    icon.image = Icons.icon(item)
    if let preview = Thumbnails.load(item, side: 16, scale: scale, done: { [weak self] in
      if self?.name.item?.path == item.path { self?.icon.image = $0 }
    }) { icon.image = preview }
    alphaValue = item.isHidden ? 0.55 : 1
    Tag.show(item) { [weak self] in
      guard let self, self.name.item?.path == item.path else { return }
      self.dots.image = Self.dots($0)
      self.needsLayout = true
    }
    setAccessibilityLabel(item.displayName)
    needsLayout = true
  }

  /// Up to three overlapping dots, as in Finder.
  private static func dots(_ tags: [Tag]) -> NSImage? {
    let colored = tags.filter { $0.color > 0 }.suffix(3)
    if colored.isEmpty { return nil }
    return NSImage(size: NSSize(width: 10 + 5 * CGFloat(colored.count - 1), height: 10), flipped: false) { _ in
      for (i, tag) in colored.enumerated() { tag.dot(10).draw(in: NSRect(x: CGFloat(i) * 5, y: 0, width: 10, height: 10)) }
      return true
    }
  }
}

final class ListView: NSScrollView, FileView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
  private struct Row {
    let listing: Listing?
    let index: Int
    var depth = 0
    var title = ""
    var item: Item? { listing?[index] }
  }

  private unowned let pane: PaneController
  let table: FileTable
  private var rows: [Row] = []
  private var updating = false

  private static let columns: [(id: String, title: String, width: CGFloat, sort: SortKey?)] = [
    ("name", "Name", 300, .name), ("modified", "Date Modified", 170, .modified), ("size", "Size", 80, .size),
    ("kind", "Kind", 150, .kind), ("created", "Date Created", 170, .created), ("added", "Date Added", 170, .added),
    ("tags", "Tags", 120, nil),
  ]

  init(pane: PaneController) {
    self.pane = pane
    table = FileTable(pane: pane)
    super.init(frame: .zero)
    for c in Self.columns {
      let column = NSTableColumn(identifier: .init(c.id))
      (column.title, column.width, column.minWidth) = (c.title, c.width, c.id == "name" ? 140 : 60)
      if let s = c.sort { column.sortDescriptorPrototype = NSSortDescriptor(key: c.id, ascending: s.startsAscending) }
      if c.id == "size" { column.headerCell.alignment = .right }
      column.isHidden = ["created", "added", "tags"].contains(c.id)
      table.addTableColumn(column)
    }
    table.usesAlternatingRowBackgroundColors = true
    table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
    table.autosaveName = "list"
    table.autosaveTableColumns = true
    table.dataSource = self
    table.delegate = self
    let menu = NSMenu()
    menu.delegate = self
    table.headerView?.menu = menu
    documentView = table
    hasVerticalScroller = true
    hasHorizontalScroller = true
    autohidesScrollers = true
  }

  required init?(coder: NSCoder) { fatalError() }

  /// Name takes the room the other columns leave, as in Finder. Side-by-side panes also squeeze Kind and
  /// Date, without saving it: turning autosave back on brings the normal widths back.
  override func setFrameSize(_ size: NSSize) {
    let changed = size.width != frame.width
    super.setFrameSize(size)
    guard changed, size.width > 0 else { return }
    let dual = pane.browser?.isDual == true
    if table.autosaveTableColumns == dual { table.autosaveTableColumns = !dual }
    for id in dual ? ["name", "kind", "modified"] : ["name"] {
      let shown = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }
      guard let first = shown.first, let last = shown.last, let column = table.tableColumn(withIdentifier: .init(id)) else { continue }
      let spare = contentView.frame.width - table.rect(ofColumn: last).maxX - table.rect(ofColumn: first).minX
      if id == "name" || spare < 0 { column.width = max(column.minWidth, column.width + spare) }
    }
  }

  // MARK: FileView

  var keyView: NSView { table }
  var selection: [Item] { table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].item : nil } }

  func show(fresh: Bool) {
    updating = true
    let a = pane.model.arrangement
    if let c = Self.columns.first(where: { $0.sort == a.sort }) {
      table.sortDescriptors = [NSSortDescriptor(key: c.id, ascending: a.ascending)]
    }
    rebuild()
    table.reloadData()
    updating = false
    select(pane.selectedPaths, reveal: false)
    if fresh { scrollToTop() }
  }

  private func scrollToTop() {
    if !rows.isEmpty { table.scrollRowToVisible(0) }
    contentView.scroll(to: NSPoint(x: 0, y: -contentView.contentInsets.top))
    reflectScrolledClipView(contentView)
  }

  private func rebuild() {
    rows = []
    guard let listing = pane.model.listing else { return }
    rows.reserveCapacity(listing.count)
    func add(_ l: Listing, _ range: Range<Int>, _ depth: Int) {
      for i in range {
        rows.append(Row(listing: l, index: i, depth: depth))
        if !pane.model.expanded.isEmpty, let item = l[i], let child = pane.model.expanded[item.path] {
          add(child, 0..<child.count, depth + 1)
        }
      }
    }
    if listing.sections.isEmpty { return add(listing, 0..<listing.count, 0) }
    for (n, s) in listing.sections.enumerated() {
      rows.append(Row(listing: nil, index: 0, title: s.title))
      add(listing, s.start..<(n + 1 < listing.sections.count ? listing.sections[n + 1].start : listing.count), 0)
    }
  }

  private func row(of path: String) -> Int? { rows.firstIndex { $0.item?.path == path } }

  func select(_ paths: Set<String>, reveal: Bool) {
    updating = true
    defer { updating = false }
    let picked = paths.isEmpty ? IndexSet() : IndexSet(rows.indices.filter { rows[$0].item.map { paths.contains($0.path) } ?? false })
    if picked != table.selectedRowIndexes { table.selectRowIndexes(picked, byExtendingSelection: false) }
    if reveal, let first = picked.first { table.scrollRowToVisible(first) }
    pane.selectionChanged()
  }

  func rename(_ path: String) {
    guard let row = row(of: path) else { return }
    table.scrollRowToVisible(row)
    guard let cell = table.view(atColumn: table.column(withIdentifier: .init("name")), row: row, makeIfNecessary: true) as? NameCell else { return }
    window?.makeFirstResponder(cell.name)
  }

  func frameOnScreen(of path: String) -> NSRect {
    guard let row = row(of: path), table.rows(in: table.visibleRect).contains(row),
      let cell = table.view(atColumn: table.column(withIdentifier: .init("name")), row: row, makeIfNecessary: false) as? NameCell,
      let window
    else { return .zero }
    return window.convertToScreen(cell.convert(cell.icon.frame, to: nil))
  }

  // MARK: Table

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
  func tableView(_ t: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { rows[row].listing == nil ? nil : FileRow() }
  func tableView(_ t: NSTableView, isGroupRow row: Int) -> Bool { rows[row].listing == nil }
  func tableView(_ t: NSTableView, shouldSelectRow row: Int) -> Bool { rows[row].listing != nil }

  func tableView(_ t: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard let item = rows[row].item else {
      let label = NSTextField(labelWithString: rows[row].title)
      label.font = .systemFont(ofSize: 11, weight: .semibold)
      label.textColor = .secondaryLabelColor
      return label
    }
    guard let id = column?.identifier else { return nil }
    if id.rawValue == "name" {
      let cell = t.makeView(withIdentifier: id, owner: nil) as? NameCell ?? NameCell(pane: pane)
      cell.identifier = id
      cell.depth = rows[row].depth
      cell.hasTriangle = item.isFolder
      let open = pane.model.expanded[item.path] != nil
      cell.triangle.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: open ? "Collapse" : "Expand")
      cell.triangle.target = self
      cell.triangle.action = #selector(toggleTriangle)
      cell.show(item, scale: window?.backingScaleFactor ?? 2)
      return cell
    }
    let label = t.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? Self.textCell(id)
    if id.rawValue == "tags" {
      label.objectValue = item.path
      Tag.show(item) { [weak label] in
        if label?.objectValue as? String == item.path { label?.textField?.stringValue = $0.map(\.name).joined(separator: ", ") }
      }
      return label
    }
    let text: String =
      switch id.rawValue {
      case "modified": Format.date(item.modified)
      case "created": Format.date(item.created)
      case "added": Format.date(item.added)
      case "size": Format.size(item.knownSize)
      default: Kinds.name(item)
      }
    label.textField?.stringValue = text
    return label
  }

  private static func textCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
    let cell = NSTableCellView()
    let text = NSTextField(labelWithString: "")
    text.textColor = .secondaryLabelColor
    text.lineBreakMode = .byTruncatingTail
    if id.rawValue == "size" {
      text.alignment = .right
      text.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    }
    text.translatesAutoresizingMaskIntoConstraints = false
    cell.addSubview(text)
    cell.textField = text
    cell.identifier = id
    NSLayoutConstraint.activate([
      text.leadingAnchor.constraint(equalTo: cell.leadingAnchor), text.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
      text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
    ])
    return cell
  }

  func tableViewSelectionDidChange(_ n: Notification) {
    if !updating { pane.selectionChanged() }
  }

  func tableView(_ t: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
    guard !updating, let d = table.sortDescriptors.first, let c = Self.columns.first(where: { $0.id == d.key }), let sort = c.sort else { return }
    pane.arrange { ($0.sort, $0.ascending) = (sort, d.ascending) }
  }

  // MARK: Disclosure

  @objc private func toggleTriangle(_ sender: NSButton) { toggle(table.row(for: sender)) }

  private func toggle(_ row: Int) {
    guard rows.indices.contains(row), let item = rows[row].item, item.isFolder else { return }
    if pane.model.expanded[item.path] != nil {
      pane.model.collapse(item)
      show(fresh: false)
    } else {
      pane.model.expand(item) { [weak self] in self?.show(fresh: false) }
    }
  }

  /// Right opens the selected folders, left closes them or jumps to the enclosing one.
  func arrow(open: Bool) {
    for row in table.selectedRowIndexes.reversed() {
      guard let item = rows[row].item else { continue }
      let isOpen = pane.model.expanded[item.path] != nil
      if item.isFolder && isOpen != open {
        toggle(row)
      } else if !open, table.selectedRowIndexes.count == 1, rows[row].depth > 0,
        let up = rows[..<row].lastIndex(where: { $0.depth < rows[row].depth })
      {
        table.selectRowIndexes([up], byExtendingSelection: false)
        table.scrollRowToVisible(up)
      }
    }
  }

  // MARK: Drag and drop

  func tableView(_ t: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? { rows[row].item.map(pane.dragItem) }
  func tableView(_ t: NSTableView, draggingSession session: NSDraggingSession, willBeginAt at: NSPoint, forRowIndexes rows: IndexSet) { table.showNames(session, rows) }

  func tableView(_ t: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
    let target = op == .on && rows.indices.contains(row) ? rows[row].item.flatMap { $0.isFolder ? $0 : nil } : nil
    t.setDropRow(target == nil ? -1 : row, dropOperation: .on)
    pane.springLoad(target?.destination, info)
    return pane.dropOperation(info, into: target?.url ?? pane.model.place.folder)
  }

  func tableView(_ t: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
    pane.drop(info, into: row >= 0 ? rows[row].item?.url : pane.model.place.folder)
  }

  // MARK: Column chooser

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    for column in table.tableColumns where column.identifier.rawValue != "name" {
      let item = menu.addItem(withTitle: column.title, action: #selector(toggleColumn), keyEquivalent: "")
      item.target = self
      item.representedObject = column
      item.state = column.isHidden ? .off : .on
    }
  }

  @objc private func toggleColumn(_ sender: NSMenuItem) { (sender.representedObject as? NSTableColumn)?.isHidden.toggle() }
}
