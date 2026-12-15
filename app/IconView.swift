import AppKit

/// Two centred lines, the second cut in the middle so the extension stays visible,
/// with Finder's rounded highlight hugging each line.
final class IconLabel: NSView {
  var text = "" { didSet { needsDisplay = true } }
  var highlight: NSColor? { didSet { needsDisplay = true } }
  var tags: [Tag] = [] { didSet { needsDisplay = true } }
  static let font = NSFont.systemFont(ofSize: 12)
  static let lineHeight: CGFloat = 16
  override var isFlipped: Bool { true }

  override func draw(_ dirty: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    let color: NSColor = highlight == .selectedRust ? .white : .labelColor
    let string = NSAttributedString(string: text, attributes: [.font: Self.font, .foregroundColor: color])
    let width = Double(bounds.width - 10)
    let setter = CTTypesetterCreateWithAttributedString(string)
    let first = CTTypesetterSuggestLineBreak(setter, 0, width)
    var lines = [CTTypesetterCreateLine(setter, CFRange(location: 0, length: first))]
    if first < string.length {
      let rest = CTTypesetterCreateLine(setter, CFRange(location: first, length: string.length - first))
      let dots = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [.font: Self.font, .foregroundColor: color]))
      lines.append(CTLineCreateTruncatedLine(rest, width, .middle, dots) ?? rest)
    }
    for (i, line) in lines.enumerated() {
      let w = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
      let x = (bounds.width - w) / 2
      let top = CGFloat(i) * Self.lineHeight
      if let highlight {
        highlight.setFill()
        NSBezierPath(roundedRect: NSRect(x: x - 5, y: top, width: w + 10, height: Self.lineHeight), xRadius: 4, yRadius: 4).fill()
      }
      if i == 0 {
        for (n, tag) in tags.filter({ $0.color > 0 }).suffix(3).enumerated() {
          tag.dot(9).draw(in: NSRect(x: x - 14 - CGFloat(n) * 5, y: 3.5, width: 9, height: 9))
        }
      }
      context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
      context.textPosition = CGPoint(x: x, y: top + 12.5)
      CTLineDraw(line, context)
    }
  }
}

final class IconCell: NSCollectionViewItem {
  static let id = NSUserInterfaceItemIdentifier("icon")
  let picture = NSImageView()
  let label = IconLabel()
  private let plate = NSView()
  private(set) var item: Item?

  override func loadView() {
    view = NSView()
    plate.wantsLayer = true
    plate.layer?.cornerRadius = 8
    picture.imageScaling = .scaleProportionallyUpOrDown
    for v in [plate, picture, label] as [NSView] {
      (v as? NSImageView)?.unregisterDraggedTypes()
      view.addSubview(v)
    }
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    let showsLabel = !label.isHidden
    let side = min(view.bounds.width - 8, view.bounds.height - 8 - (showsLabel ? 2 * IconLabel.lineHeight + 6 : 0))
    let x = (view.bounds.width - side) / 2
    let bottom: CGFloat = showsLabel ? 2 * IconLabel.lineHeight + 8 : 4
    plate.frame = NSRect(x: x - 4, y: bottom - 3, width: side + 8, height: side + 7)
    picture.frame = NSRect(x: x, y: bottom, width: side, height: side)
    label.frame = NSRect(x: 0, y: 0, width: view.bounds.width, height: 2 * IconLabel.lineHeight + 1)
  }

  func show(_ item: Item, side: CGFloat) {
    self.item = item
    label.text = item.displayName
    Tag.show(item) { [weak self] in if self?.item?.path == item.path { self?.label.tags = $0 } }
    picture.image = Icons.icon(item)
    let preview = Thumbnails.load(item, side: side, scale: view.window?.backingScaleFactor ?? 2) { [weak self] in
      if self?.item?.path == item.path { self?.picture.image = $0 }
    }
    if let preview { picture.image = preview }
    view.alphaValue = item.isHidden ? 0.55 : 1
    view.setAccessibilityLabel(item.displayName)
    refresh()
    view.needsLayout = true
  }

  override var isSelected: Bool { didSet { refresh() } }
  override var highlightState: NSCollectionViewItem.HighlightState { didSet { refresh() } }

  func refresh() {
    let on = isSelected || highlightState == .forSelection || highlightState == .asDropTarget
    let active = view.window?.isKeyWindow == true && view.window?.firstResponder === collectionView
    label.highlight = on ? (active || highlightState == .asDropTarget ? .selectedRust : .unemphasizedSelectedContentBackgroundColor) : nil
    view.effectiveAppearance.performAsCurrentDrawingAppearance {
      plate.layer?.backgroundColor = on ? NSColor.quaternaryLabelColor.cgColor : nil
    }
  }
}

final class SectionHeader: NSView, NSCollectionViewElement {
  static let id = NSUserInterfaceItemIdentifier("header")
  let label = NSTextField(labelWithString: "")

  override init(frame: NSRect) {
    super.init(frame: frame)
    label.font = .systemFont(ofSize: 13, weight: .semibold)
    addSubview(label)
  }

  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    label.frame = NSRect(x: 20, y: 6, width: bounds.width - 40, height: 18)
  }
}

/// Positions are pure arithmetic, so a folder with 100,000 items lays out as fast as one with ten.
final class GridLayout: NSCollectionViewLayout {
  var cell = NSSize(width: 100, height: 120)
  var isStrip = false
  static let headerHeight: CGFloat = 30
  private static let margin: CGFloat = 14
  private(set) var columns = 1
  private var gap: CGFloat = 0
  private var counts: [Int] = []
  private var tops: [CGFloat] = []
  private var size = NSSize.zero
  private var hasHeaders = false

  override func prepare() {
    guard let view = collectionView else { return }
    counts = (0..<view.numberOfSections).map(view.numberOfItems(inSection:))
    if isStrip {
      columns = max(1, counts.first ?? 1)
      size = NSSize(width: CGFloat(columns) * cell.width, height: cell.height)
      tops = [0]
      return
    }
    let width = view.enclosingScrollView?.contentSize.width ?? view.bounds.width
    columns = max(1, Int((width - 2 * Self.margin) / cell.width))
    // Finder spreads the columns over the full width.
    gap = max(0, (width - 2 * Self.margin - CGFloat(columns) * cell.width) / CGFloat(columns))
    hasHeaders = counts.count > 1 || (view as? FileGrid)?.hasHeaders == true
    var y: CGFloat = 0
    tops = counts.map { n in
      defer { y += (hasHeaders ? Self.headerHeight : 0) + CGFloat((n + columns - 1) / columns) * cell.height + 10 }
      return y
    }
    size = NSSize(width: width, height: y + 10)
  }

  override var collectionViewContentSize: NSSize { size }
  override func shouldInvalidateLayout(forBoundsChange new: NSRect) -> Bool { !isStrip && new.width != size.width }

  private func frame(_ i: Int, _ section: Int) -> NSRect {
    if isStrip { return NSRect(x: CGFloat(i) * cell.width, y: 0, width: cell.width, height: cell.height) }
    return NSRect(
      x: Self.margin + gap / 2 + CGFloat(i % columns) * (cell.width + gap),
      y: tops[section] + (hasHeaders ? Self.headerHeight : 10) + CGFloat(i / columns) * cell.height, width: cell.width, height: cell.height)
  }

  override func layoutAttributesForItem(at path: IndexPath) -> NSCollectionViewLayoutAttributes? {
    guard path.section < counts.count, path.item < counts[path.section] else { return nil }
    let a = NSCollectionViewLayoutAttributes(forItemWith: path)
    a.frame = frame(path.item, path.section)
    return a
  }

  override func layoutAttributesForSupplementaryView(ofKind kind: NSCollectionView.SupplementaryElementKind, at path: IndexPath) -> NSCollectionViewLayoutAttributes? {
    guard hasHeaders, path.section < tops.count else { return nil }
    let a = NSCollectionViewLayoutAttributes(forSupplementaryViewOfKind: kind, with: path)
    a.frame = NSRect(x: 0, y: tops[path.section], width: size.width, height: Self.headerHeight)
    return a
  }

  override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
    var out: [NSCollectionViewLayoutAttributes] = []
    for section in counts.indices where counts[section] > 0 {
      let range: Range<Int>
      if isStrip {
        range = max(0, Int(rect.minX / cell.width))..<max(0, min(counts[section], Int(rect.maxX / cell.width) + 1))
      } else {
        let start = frame(0, section).minY
        let firstRow = max(0, Int((rect.minY - start) / cell.height))
        let lastRow = Int((rect.maxY - start) / cell.height)
        if hasHeaders, let h = layoutAttributesForSupplementaryView(ofKind: NSCollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: section)), h.frame.intersects(rect) {
          out.append(h)
        }
        if lastRow < 0 { continue }
        range = min(counts[section], firstRow * columns)..<min(counts[section], max(firstRow, lastRow + 1) * columns)
      }
      if range.isEmpty { continue }
      out += range.compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: section)) }
    }
    return out
  }
}

final class FileGrid: NSCollectionView {
  weak var pane: PaneController?
  var hasHeaders = false

  override func keyDown(with e: NSEvent) {
    if pane?.handleKey(e) != true { super.keyDown(with: e) }
  }

  override func becomeFirstResponder() -> Bool {
    let ok = super.becomeFirstResponder()
    if ok {
      pane?.activate()
      DispatchQueue.main.async { self.refreshHighlight() }
    }
    return ok
  }

  override func resignFirstResponder() -> Bool {
    DispatchQueue.main.async { self.refreshHighlight() }
    return super.resignFirstResponder()
  }

  func refreshHighlight() { visibleItems().forEach { ($0 as? IconCell)?.refresh() } }

  override func mouseDown(with e: NSEvent) {
    window?.makeFirstResponder(self)
    super.mouseDown(with: e)
    if e.clickCount == 2, indexPathForItem(at: convert(e.locationInWindow, from: nil)) != nil { pane?.doubleClicked(self) }
  }

  override func menu(for e: NSEvent) -> NSMenu? {
    window?.makeFirstResponder(self)
    if let hit = indexPathForItem(at: convert(e.locationInWindow, from: nil)) {
      if !selectionIndexPaths.contains(hit) { selectionIndexPaths = [hit] }
    } else {
      deselectAll(nil)
    }
    pane?.selectionChanged()
    return pane?.contextMenu()
  }
}

/// Icon view, and the film strip of gallery view.
class IconView: NSScrollView, FileView, NSCollectionViewDataSource, NSCollectionViewDelegate {
  unowned let pane: PaneController
  let grid = FileGrid()
  let layoutGrid = GridLayout()
  private let isStrip: Bool
  private var side: CGFloat { isStrip ? 48 : Prefs.iconSize }
  private var updating = false
  private var editor: NameField?
  private var anchor: IndexPath?

  init(pane: PaneController, strip: Bool = false) {
    self.pane = pane
    isStrip = strip
    super.init(frame: .zero)
    layoutGrid.isStrip = strip
    grid.pane = pane
    grid.collectionViewLayout = layoutGrid
    grid.register(IconCell.self, forItemWithIdentifier: IconCell.id)
    grid.register(SectionHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, withIdentifier: SectionHeader.id)
    grid.dataSource = self
    grid.delegate = self
    grid.isSelectable = true
    grid.allowsMultipleSelection = !strip
    grid.backgroundColors = [strip ? .clear : .controlBackgroundColor]
    grid.registerForDraggedTypes(Cargo.types)
    grid.setDraggingSourceOperationMask([.copy, .move, .generic, .link, .delete], forLocal: true)
    grid.setDraggingSourceOperationMask([.copy, .move, .generic, .link, .delete], forLocal: false)
    documentView = grid
    drawsBackground = !strip
    hasVerticalScroller = !strip
    hasHorizontalScroller = strip
    autohidesScrollers = true
    resize()
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(keyChanged), name: name, object: nil)
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  @objc private func keyChanged() { grid.refreshHighlight() }

  func resize() {
    layoutGrid.cell = isStrip ? NSSize(width: 60, height: 60) : NSSize(width: max(side + 40, 104), height: side + 2 * IconLabel.lineHeight + 26)
    layoutGrid.invalidateLayout()
  }

  // MARK: FileView

  var keyView: NSView { grid }
  var selection: [Item] { grid.selectionIndexPaths.map(position).sorted().compactMap { pane.model.listing?[$0] } }

  private func position(_ p: IndexPath) -> Int { (sections.isEmpty ? 0 : sections[p.section].start) + p.item }
  private func path(_ position: Int) -> IndexPath {
    let s = sections.lastIndex { $0.start <= position } ?? 0
    return IndexPath(item: position - (sections.isEmpty ? 0 : sections[s].start), section: s)
  }
  private var sections: [Listing.Section] { isStrip ? [] : pane.model.listing?.sections ?? [] }
  private var count: Int { pane.model.listing?.count ?? 0 }

  func show(fresh: Bool) {
    updating = true
    endEditing()
    resize()
    grid.hasHeaders = !sections.isEmpty
    grid.reloadData()
    updating = false
    if fresh {
      anchor = nil
      layoutSubtreeIfNeeded()
      contentView.scroll(to: NSPoint(x: 0, y: -contentView.contentInsets.top))
      reflectScrolledClipView(contentView)
    }
    select(pane.selectedPaths, reveal: false)
  }

  private func find(_ paths: Set<String>) -> Set<IndexPath> {
    guard !paths.isEmpty, let l = pane.model.listing else { return [] }
    return Set((0..<l.count).filter { l[$0].map { paths.contains($0.path) } ?? false }.map(path))
  }

  func select(_ paths: Set<String>, reveal: Bool) {
    let picked = find(paths)
    updating = true
    if picked != grid.selectionIndexPaths { grid.selectionIndexPaths = picked }
    updating = false
    if reveal, let first = picked.min() {
      grid.scrollToItems(at: [first], scrollPosition: isStrip ? .nearestVerticalEdge : .nearestHorizontalEdge)
    }
    pane.selectionChanged()
  }

  func rename(_ path: String) {
    guard !isStrip, let at = find([path]).first else { return }
    grid.scrollToItems(at: [at], scrollPosition: .nearestHorizontalEdge)
    layoutSubtreeIfNeeded()
    guard let cell = grid.item(at: at) as? IconCell, let item = cell.item else { return }
    endEditing()
    let field = NameField(pane: pane)
    field.item = item
    field.alignment = .center
    field.font = IconLabel.font
    field.frame = cell.view.convert(NSRect(x: 0, y: IconLabel.lineHeight - 1, width: cell.view.bounds.width, height: 18), to: grid)
    field.onEnd = { [weak self] in self?.endEditing() }
    grid.addSubview(field)
    cell.label.isHidden = true
    editor = field
    window?.makeFirstResponder(field)
  }

  private func endEditing() {
    let field = editor
    editor = nil
    field?.removeFromSuperview()
    grid.visibleItems().forEach { ($0 as? IconCell)?.label.isHidden = isStrip }
  }

  func frameOnScreen(of path: String) -> NSRect {
    guard let at = find([path]).first, let cell = grid.item(at: at) as? IconCell, let window else { return .zero }
    return window.convertToScreen(cell.view.convert(cell.picture.frame, to: nil))
  }

  /// Arrow keys; NSCollectionView only knows its own layouts.
  func move(_ dx: Int, _ dy: Int, extend: Bool) {
    if count == 0 { return }
    let selected = grid.selectionIndexPaths.map(position)
    let from = anchor.map(position) ?? (dx + dy > 0 ? selected.max() : selected.min())
    var to = 0
    if let from {
      let here = path(from)
      let columns = layoutGrid.columns
      let inSection = grid.numberOfItems(inSection: here.section)
      if dy == 0 {
        to = from + dx
      } else if dy > 0 {
        let lastRow = (inSection - 1) / columns
        if here.item / columns < lastRow {
          to = from + min(columns, inSection - 1 - here.item)
        } else {
          to = here.section + 1 < grid.numberOfSections ? position(IndexPath(item: 0, section: here.section + 1)) : from
        }
      } else {
        to = here.item >= columns ? from - columns : here.section > 0 ? position(IndexPath(item: 0, section: here.section)) - 1 : from
      }
      to = min(count - 1, max(0, to))
    }
    let target = path(to)
    anchor = target
    grid.selectionIndexPaths = extend ? grid.selectionIndexPaths.union([target]) : [target]
    grid.scrollToItems(at: [target], scrollPosition: isStrip ? .nearestVerticalEdge : .nearestHorizontalEdge)
    pane.selectionChanged()
  }

  // MARK: Collection view

  func numberOfSections(in c: NSCollectionView) -> Int { max(1, sections.count) }
  func collectionView(_ c: NSCollectionView, numberOfItemsInSection s: Int) -> Int {
    if sections.isEmpty { return count }
    return (s + 1 < sections.count ? sections[s + 1].start : count) - sections[s].start
  }

  func collectionView(_ c: NSCollectionView, itemForRepresentedObjectAt at: IndexPath) -> NSCollectionViewItem {
    let cell = c.makeItem(withIdentifier: IconCell.id, for: at) as! IconCell
    cell.label.isHidden = isStrip
    if let item = pane.model.listing?[position(at)] { cell.show(item, side: side) }
    return cell
  }

  func collectionView(_ c: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind, at: IndexPath) -> NSView {
    let header = c.makeSupplementaryView(ofKind: kind, withIdentifier: SectionHeader.id, for: at) as! SectionHeader
    header.label.stringValue = sections.indices.contains(at.section) ? sections[at.section].title : ""
    return header
  }

  func collectionView(_ c: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) {
    anchor = paths.count == 1 ? paths.first : anchor
    if !updating { pane.selectionChanged() }
  }

  func collectionView(_ c: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) {
    if !updating { pane.selectionChanged() }
  }

  // MARK: Drag and drop

  func collectionView(_ c: NSCollectionView, pasteboardWriterForItemAt at: IndexPath) -> NSPasteboardWriting? {
    pane.model.listing?[position(at)].map(pane.dragItem)
  }

  func collectionView(_ c: NSCollectionView, draggingSession session: NSDraggingSession, endedAt at: NSPoint, dragOperation operation: NSDragOperation) {
    pane.dragEnded(session.draggingPasteboard, operation)
  }

  private func target(_ at: IndexPath) -> Item? {
    guard at.item < grid.numberOfItems(inSection: at.section) else { return nil }
    return pane.model.listing?[position(at)].flatMap { $0.isFolder ? $0 : nil }
  }

  func collectionView(
    _ c: NSCollectionView, validateDrop info: NSDraggingInfo, proposedIndexPath at: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
    dropOperation op: UnsafeMutablePointer<NSCollectionView.DropOperation>
  ) -> NSDragOperation {
    let hit = grid.indexPathForItem(at: grid.convert(info.draggingLocation, from: nil))
    let folder = hit.flatMap(target)
    if let hit, folder != nil {
      at.pointee = hit as NSIndexPath
      op.pointee = .on
    } else {
      op.pointee = .before
    }
    pane.springLoad(folder?.destination, info)
    return pane.dropOperation(info, into: folder?.url ?? pane.model.place.folder)
  }

  func collectionView(_ c: NSCollectionView, acceptDrop info: NSDraggingInfo, indexPath at: IndexPath, dropOperation op: NSCollectionView.DropOperation) -> Bool {
    pane.drop(info, into: op == .on ? target(at)?.url : pane.model.place.folder)
  }
}
