import AppKit
import Quartz
import SwiftUI

/// Column view: one table per folder, side by side, with a preview after the last one.
final class ColumnView: NSScrollView, FileView {
  fileprivate final class Column: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    let model: FolderModel
    let table: FileTable
    unowned let owner: ColumnView
    var selected: Set<String> = []
    var updating = false

    init(_ model: FolderModel, _ owner: ColumnView) {
      self.model = model
      self.owner = owner
      table = FileTable(pane: owner.pane)
      super.init(frame: .zero)
      table.headerView = nil
      table.addTableColumn(NSTableColumn(identifier: .init("name")))
      table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
      table.dataSource = self
      table.delegate = self
      documentView = table
      hasVerticalScroller = true
      autohidesScrollers = true
      automaticallyAdjustsContentInsets = false
      model.onChange = { [weak self] fresh in self?.changed(fresh) }
    }

    required init?(coder: NSCoder) { fatalError() }

    func changed(_ fresh: Bool) {
      if owner.pane.waitsForRename(fresh: fresh) { return }
      show()
      if owner.pane.model === model { owner.pane.modelChanged(fresh: fresh, reloadView: false) }
    }

    func show() {
      updating = true
      table.reloadData()
      let rows = selected.isEmpty ? [] : (0..<(model.listing?.count ?? 0)).filter { model.listing?[$0].map { selected.contains($0.path) } ?? false }
      table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
      updating = false
    }

    var items: [Item] { table.selectedRowIndexes.compactMap { model.listing?[$0] } }

    func numberOfRows(in t: NSTableView) -> Int { model.listing?.count ?? 0 }
    func tableView(_ t: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FileRow() }

    func tableView(_ t: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
      guard let item = model.listing?[row] else { return nil }
      let cell = t.makeView(withIdentifier: .init("name"), owner: nil) as? NameCell ?? NameCell(pane: owner.pane)
      cell.identifier = .init("name")
      cell.showsChevron = true
      cell.hasTriangle = item.isFolder || item.isArchive
      cell.show(item, scale: window?.backingScaleFactor ?? 2)
      return cell
    }

    func tableViewSelectionDidChange(_ n: Notification) {
      if updating { return }
      selected = Set(items.map(\.path))
      owner.picked(self)
    }

    func tableView(_ t: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? { model.listing?[row].map(owner.pane.dragItem) }
    func tableView(_ t: NSTableView, draggingSession session: NSDraggingSession, willBeginAt at: NSPoint, forRowIndexes rows: IndexSet) { table.showNames(session, rows) }

    func tableView(_ t: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
      let target = op == .on ? model.listing?[row].flatMap { $0.isFolder ? $0 : nil } : nil
      t.setDropRow(target == nil ? -1 : row, dropOperation: .on)
      return owner.pane.dropOperation(info, into: target?.url ?? model.place.folder)
    }

    func tableView(_ t: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
      owner.pane.drop(info, into: row >= 0 ? model.listing?[row]?.url : model.place.folder)
    }
  }

  /// Drag handle between columns.
  private final class Divider: NSView {
    var onDrag: ((CGFloat) -> Void)?
    override func draw(_ r: NSRect) {
      NSColor.separatorColor.setFill()
      NSRect(x: 3, y: 0, width: 1, height: bounds.height).fill()
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func mouseDown(with e: NSEvent) {}
    override func mouseDragged(with e: NSEvent) { onDrag?(e.deltaX) }
  }

  fileprivate unowned let pane: PaneController
  private let strip = NSView()
  private var columns: [Column] = []
  private var dividers: [Divider] = []
  private var widths: [CGFloat] = []
  private var active = 0
  private var preview: NSHostingView<InfoPane>?

  init(pane: PaneController) {
    self.pane = pane
    super.init(frame: .zero)
    documentView = strip
    hasHorizontalScroller = true
    autohidesScrollers = true
    drawsBackground = true
    backgroundColor = .controlBackgroundColor
    automaticallyAdjustsContentInsets = false
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    arrangeColumns()
  }

  private func arrangeColumns() {
    var x: CGFloat = 0
    let h = contentSize.height
    for (i, c) in columns.enumerated() {
      c.frame = NSRect(x: x, y: 0, width: widths[i], height: h)
      c.table.sizeLastColumnToFit()
      x += widths[i]
      dividers[i].frame = NSRect(x: x - 3, y: 0, width: 7, height: h)
      x += 1
    }
    if let preview {
      preview.frame = NSRect(x: x, y: 0, width: max(280, contentSize.width - x), height: h)
      x += preview.frame.width
    }
    strip.frame = NSRect(x: 0, y: 0, width: max(x, contentSize.width), height: h)
  }

  // MARK: Columns

  /// Shows `place`: in the column that already has it, next to its parent, or on its own.
  func open(_ place: Place, _ arrangement: Arrangement) -> FolderModel {
    if let i = columns.firstIndex(where: { $0.model.place == place }) {
      trim(to: i + 1)
      active = min(active, i)
      return columns[i].model
    }
    let parent = place.parent.flatMap { p in columns.firstIndex { $0.model.place == p } }
    trim(to: parent.map { $0 + 1 } ?? 0)
    let model = FolderModel(place, arrangement)
    let column = Column(model, self)
    let divider = Divider()
    let index = columns.count
    divider.onDrag = { [weak self] dx in
      guard let self, self.widths.indices.contains(index) else { return }
      self.widths[index] = max(120, self.widths[index] + dx)
      self.arrangeColumns()
    }
    columns.append(column)
    dividers.append(divider)
    widths.append(240)
    if parent == nil { active = 0 }
    strip.addSubview(column)
    strip.addSubview(divider)
    arrangeColumns()
    model.go(place)
    DispatchQueue.main.async { self.strip.scrollToVisible(NSRect(x: self.strip.bounds.maxX - 1, y: 0, width: 1, height: 1)) }
    return model
  }

  private func trim(to n: Int) {
    for i in n..<max(n, columns.count) {
      columns[i].model.onChange = nil
      columns[i].removeFromSuperview()
      dividers[i].removeFromSuperview()
    }
    columns = Array(columns.prefix(n))
    dividers = Array(dividers.prefix(n))
    widths = Array(widths.prefix(n))
    preview?.removeFromSuperview()
    preview = nil
  }

  fileprivate func picked(_ column: Column) {
    guard let i = columns.firstIndex(of: column) else { return }
    active = i
    let items = column.items
    if items.count == 1, let inside = items[0].destination {
      pane.go(inside)
    } else {
      if pane.model !== column.model { pane.go(column.model.place) }
      trim(to: i + 1)
      if items.count == 1 {
        let host = NSHostingView(rootView: InfoPane(item: items[0]))
        strip.addSubview(host)
        preview = host
        arrangeColumns()
        DispatchQueue.main.async { self.strip.scrollToVisible(NSRect(x: self.strip.bounds.maxX - 1, y: 0, width: 1, height: 1)) }
      }
      arrangeColumns()
    }
    pane.selectionChanged()
  }

  func arrow(right: Bool) {
    let to = active + (right ? 1 : -1)
    guard columns.indices.contains(to) else { return }
    let column = columns[to]
    active = to
    window?.makeFirstResponder(column.table)
    if right, column.table.selectedRowIndexes.isEmpty, column.table.numberOfRows > 0 {
      column.table.selectRowIndexes([0], byExtendingSelection: false)
    } else {
      picked(column)
    }
  }

  /// Items in the column the selection is in, which may be left of the pane's folder.
  var activeCount: Int? { columns.indices.contains(active) ? columns[active].model.listing?.count : nil }
  func rearrange(_ a: Arrangement) { columns.forEach { $0.model.arrangement = a } }
  func reloadAll() { columns.forEach { $0.model.rearrange() } }

  // MARK: FileView

  /// Columns load by themselves. This catches up on what came in during a rename.
  func show(fresh: Bool) { if !fresh { columns.forEach { $0.show() } } }
  var keyView: NSView { columns.indices.contains(active) ? columns[active].table : self }
  var selection: [Item] { columns.indices.contains(active) ? columns[active].items : [] }

  func select(_ paths: Set<String>, reveal: Bool) {
    // After creating or pasting, the new items are in the pane's own folder.
    guard let i = columns.firstIndex(where: { $0.model === pane.model }) else { return }
    if !paths.isEmpty { active = i }
    let column = columns[active]
    column.selected = paths
    column.show()
    if reveal, let row = column.table.selectedRowIndexes.first { column.table.scrollRowToVisible(row) }
    if !paths.isEmpty { window?.makeFirstResponder(column.table) }
    pane.selectionChanged()
  }

  private func cell(_ path: String) -> NameCell? {
    for column in columns {
      guard let l = column.model.listing, let row = (0..<l.count).first(where: { l[$0]?.path == path }) else { continue }
      column.table.scrollRowToVisible(row)
      return column.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NameCell
    }
    return nil
  }

  func rename(_ path: String) { cell(path).map { _ = window?.makeFirstResponder($0.name) } }

  func frameOnScreen(of path: String) -> NSRect {
    guard let cell = cell(path), let window else { return .zero }
    return window.convertToScreen(cell.convert(cell.icon.frame, to: nil))
  }
}

/// Gallery view: one big preview, its details, and a film strip.
final class GalleryView: NSView, FileView {
  private unowned let pane: PaneController
  private let strip: IconView
  private let big = QLPreviewView(frame: .zero, style: .normal)!
  private let picture = NSImageView()
  private let info = NSHostingView(rootView: InfoPane(item: nil, showsPicture: false))
  private let line = NSBox()
  private var shown: String?

  init(pane: PaneController) {
    self.pane = pane
    strip = IconView(pane: pane, strip: true)
    super.init(frame: .zero)
    big.shouldCloseWithWindow = true
    picture.imageScaling = .scaleProportionallyUpOrDown
    line.boxType = .separator
    for v in [big, picture, info, strip, line] as [NSView] { addSubview(v) }
  }

  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let side: CGFloat = bounds.width > 620 ? 250 : 0
    let top = safeAreaInsets.top
    strip.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 76)
    line.frame = NSRect(x: 0, y: 76, width: bounds.width, height: 1)
    let stage = NSRect(x: 16, y: 92, width: bounds.width - side - 32, height: max(0, bounds.height - 108 - top))
    big.frame = stage
    let edge = min(320, stage.width, stage.height)
    picture.frame = NSRect(x: stage.midX - edge / 2, y: stage.midY - edge / 2, width: edge, height: edge)
    info.isHidden = side == 0
    info.frame = NSRect(x: bounds.width - side, y: 77, width: side, height: max(0, bounds.height - 77 - top))
  }

  private func preview() {
    let item = strip.selection.first
    if item?.path == shown { return }
    shown = item?.path
    info.rootView = InfoPane(item: item, showsPicture: false)
    let isFile = item.map { $0.kind == 0 && $0.archive == nil } ?? false
    big.isHidden = !isFile
    picture.isHidden = isFile
    big.previewItem = isFile ? item!.url as NSURL : nil
    picture.image = item.map(Icons.icon)
  }

  func show(fresh: Bool) {
    strip.show(fresh: fresh)
    // Something is always on stage.
    if strip.selection.isEmpty, let first = pane.model.listing?[0] { strip.select([first.path], reveal: true) }
    preview()
  }

  func move(_ dx: Int) { strip.move(dx, 0, extend: false) }
  func selectionMoved() { preview() }
  var keyView: NSView { strip.keyView }
  var selection: [Item] { strip.selection }
  func select(_ paths: Set<String>, reveal: Bool) { strip.select(paths, reveal: reveal) }
  func rename(_ path: String) {}
  func frameOnScreen(of path: String) -> NSRect { strip.frameOnScreen(of: path) }
}
