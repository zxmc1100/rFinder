import AppKit
import Quartz

enum ViewMode: Int, CaseIterable {
  case icons, list, columns, gallery
  var title: String { ["as Icons", "as List", "as Columns", "as Gallery"][rawValue] }
  var symbol: String { ["square.grid.2x2", "list.bullet", "rectangle.split.3x1", "squares.below.rectangle"][rawValue] }
}

/// One browsing area: history, the current view, and every command on files.
/// Usually fills the window; two of them make the dual-pane mode.
final class PaneController: NSViewController, NSMenuItemValidation, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
  private struct Visit {
    let place: Place
    var selected: Set<String>
  }

  weak var browser: BrowserWindow?
  private(set) var model: FolderModel
  private(set) var mode = ViewMode(rawValue: Prefs.viewMode) ?? .icons
  private(set) var fileView: FileView!
  private(set) var selectedPaths: Set<String> = []
  private(set) var selectedSize: UInt64?
  private var backward: [Visit] = []
  private var forward: [Visit] = []
  /// Where search was started; leaving search returns here.
  private(set) var searchOrigin: Place?
  private var pending: (paths: Set<String>, rename: Bool, until: Date)?

  private let stack = NSStackView()
  private let scopeBar = NSStackView()
  private let trashBar = NSStackView()
  private let scope = NSSegmentedControl(labels: ["This Mac", ""], trackingMode: .selectOne, target: nil, action: nil)
  private let content = NSView()
  private let pathBar = PathBar()
  private let statusBar = StatusBar()
  private let message = NSStackView()
  private let messageText = NSTextField(wrappingLabelWithString: "")
  private let accessButton = NSButton(title: "Open Privacy Settings…", target: nil, action: nil)
  private let spinner = NSProgressIndicator()

  init(_ place: Place) {
    model = FolderModel(place, Prefs.arrangement)
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError() }

  // MARK: Layout

  override func loadView() {
    stack.setViews([scopeBar, trashBar, content, pathBar, statusBar], in: .leading)
    stack.orientation = .vertical
    stack.spacing = 0
    stack.distribution = .fill
    stack.detachesHiddenViews = true
    for v in stack.views { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    content.setContentHuggingPriority(.defaultLow, for: .vertical)

    let label = NSTextField(labelWithString: "Search:")
    label.textColor = .secondaryLabelColor
    scope.segmentStyle = .automatic
    scope.target = self
    scope.action = #selector(scopeChanged)
    scopeBar.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
    scopeBar.addArrangedSubview(label)
    scopeBar.addArrangedSubview(scope)
    scopeBar.isHidden = true

    let title = NSTextField(labelWithString: "Trash")
    title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
    title.textColor = .secondaryLabelColor
    trashBar.edgeInsets = NSEdgeInsets(top: 6, left: 18, bottom: 6, right: 18)
    trashBar.setViews([title], in: .leading)
    trashBar.setViews([NSButton(title: "Empty", target: nil, action: #selector(AppDelegate.emptyTrash))], in: .trailing)
    trashBar.isHidden = true

    messageText.alignment = .center
    messageText.textColor = .secondaryLabelColor
    messageText.preferredMaxLayoutWidth = 320
    accessButton.target = self
    accessButton.action = #selector(openPrivacySettings)
    spinner.style = .spinning
    spinner.controlSize = .small
    message.orientation = .vertical
    for v in [spinner, messageText, accessButton] as [NSView] { message.addArrangedSubview(v) }
    message.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(message)
    NSLayoutConstraint.activate([
      message.centerXAnchor.constraint(equalTo: content.centerXAnchor), message.centerYAnchor.constraint(equalTo: content.centerYAnchor),
    ])
    pathBar.pane = self
    statusBar.pane = self
    view = stack
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    useView(mode)
    NotificationCenter.default.addObserver(self, selector: #selector(prefsChanged), name: Prefs.changed, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(indexReady), name: SearchIndex.changed, object: nil)
    updateBars()
    if mode != .columns { model.go(model.place) }
  }

  /// Files scroll under the toolbar, but the search scope has to sit below it.
  override func viewWillLayout() {
    super.viewWillLayout()
    let top = scopeBar.isHidden && trashBar.isHidden ? 0 : view.safeAreaInsets.top
    if stack.edgeInsets.top != top { stack.edgeInsets.top = top }
  }

  func updateBars() {
    pathBar.isHidden = !(Prefs.pathBar || browser?.isDual == true)
    statusBar.isHidden = !Prefs.statusBar
  }

  @objc private func prefsChanged(_ n: Notification) {
    updateBars()
    switch n.object as? String {
    case "iconSize": (fileView as? IconView)?.show(fresh: false)
    case "showHidden", "foldersFirst", "folderSizes", "showExtensions":
      if let c = fileView as? ColumnView { c.reloadAll() } else { model.rearrange() }
    default: break
    }
    updateStatus()
  }

  private func useView(_ mode: ViewMode) {
    self.mode = mode
    let hadFocus = fileView.map { view.window?.firstResponder === $0.keyView } ?? true
    fileView?.removeFromSuperview()
    let place = model.place
    let arrangement = model.arrangement
    switch mode {
    case .icons: fileView = IconView(pane: self)
    case .list: fileView = ListView(pane: self)
    case .columns: fileView = ColumnView(pane: self)
    case .gallery: fileView = GalleryView(pane: self)
    }
    fileView.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(fileView, positioned: .below, relativeTo: message)
    // Tables and grids scroll under the toolbar; columns and the gallery start below it.
    let top = mode == .columns ? content.safeAreaLayoutGuide.topAnchor : content.topAnchor
    NSLayoutConstraint.activate([
      fileView.leadingAnchor.constraint(equalTo: content.leadingAnchor), fileView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      fileView.topAnchor.constraint(equalTo: top), fileView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
    if let columns = fileView as? ColumnView {
      // Columns bring their own models; keep what was selected.
      if !selectedPaths.isEmpty { pending = (selectedPaths, false, .now + 3) }
      model = columns.open(place, arrangement)
    } else {
      if model.onChange == nil || model.listing == nil || !(model.place == place) {
        let m = FolderModel(place, arrangement)
        model = m
        bindModel()
        m.go(place)
      } else {
        bindModel()
      }
      fileView.show(fresh: true)
      if !selectedPaths.isEmpty { fileView.select(selectedPaths, reveal: true) }
    }
    if hadFocus { view.window?.makeFirstResponder(fileView.keyView) }
  }

  private func bindModel() {
    model.onChange = { [weak self] fresh in self?.modelChanged(fresh: fresh, reloadView: true) }
  }

  // MARK: State

  /// Reloading the view would end a rename and save the half-typed name, so it waits for the rename to end,
  /// unless the item is gone.
  private var reloadAfterRename = false
  /// A table starts renaming a moment after a click on a name, even when that click turned into a drag.
  var clickBecameDrag = false
  private func startRename(_ path: String) {
    clickBecameDrag = false
    fileView.rename(path)
  }
  func renameEnded() {
    if reloadAfterRename { modelChanged(fresh: false, reloadView: true) }
  }

  func waitsForRename(fresh: Bool) -> Bool {
    let field = ((view.window?.firstResponder as? NSTextView)?.delegate as? NameField).flatMap { $0.pane === self ? $0 : nil }
    let isGone = field?.item.map { !FileOps.exists($0.url) } ?? false
    reloadAfterRename = field != nil && !fresh && !isGone
    if isGone { field?.cancelRename() }
    return reloadAfterRename
  }

  func modelChanged(fresh: Bool, reloadView: Bool) {
    if waitsForRename(fresh: fresh) { return }
    if reloadView { fileView.show(fresh: fresh) }
    if let p = pending, model.listing != nil {
      fileView.select(p.paths, reveal: true)
      if !fileView.selection.isEmpty {
        pending = nil
        if p.rename, let path = p.paths.first { DispatchQueue.main.async { self.startRename(path) } }
      } else if p.until < .now {
        pending = nil
      }
    }
    updateStatus()
    browser?.paneChanged(self)
  }

  func selectionChanged() {
    let items = selection
    selectedPaths = Set(items.map(\.path))
    let sizes = items.compactMap(\.knownSize)
    selectedSize = sizes.count == items.count && !items.isEmpty ? sizes.reduce(0, &+) : nil
    (fileView as? GalleryView)?.selectionMoved()
    updateStatus()
    browser?.paneChanged(self)
    if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible, QLPreviewPanel.shared().dataSource === self { refreshPreview() }
  }

  var selection: [Item] { fileView?.selection ?? [] }
  private var selectedURLs: [URL] { selection.filter { $0.archive == nil }.map(\.url) }

  private func updateStatus() {
    let total = (fileView as? ColumnView)?.activeCount ?? model.listing?.count ?? 0
    let searching = if case .search = model.place { true } else { false }
    spinner.isHidden = !(model.isLoading && model.listing == nil && model.error == nil)
    if spinner.isHidden { spinner.stopAnimation(nil) } else { spinner.startAnimation(nil) }
    accessButton.isHidden = model.error?.needsAccess != true
    if let e = model.error {
      messageText.stringValue = e.needsAccess ? "rFinder can’t show “\(model.place.title)” without Full Disk Access.\n\(Access.help)" : "“\(model.place.title)” can’t be opened.\n\(e.message)"
    } else if searching && total == 0 && model.listing != nil {
      messageText.stringValue = SearchIndex.ready ? "No Results" : "Indexing file names…"
    } else {
      messageText.stringValue = ""
    }
    messageText.isHidden = messageText.stringValue.isEmpty
    // Striped rows would run through the text.
    (fileView as? ListView)?.table.usesAlternatingRowBackgroundColors = messageText.isHidden
    trashBar.isHidden = total == 0 || model.place.folder?.path != Trash.home
    statusBar.update(total: total, selected: selectedPaths.count, size: selectedSize, showsSlider: mode == .icons)
    pathBar.update(selection.count == 1 ? selection[0] : nil)
    pathBar.alphaValue = browser?.activePane === self || browser?.isDual != true ? 1 : 0.45
  }

  func activate() { browser?.activate(self) }
  func refreshBars() { updateBars(); updateStatus() }

  // MARK: Navigation

  var canGoBack: Bool { !backward.isEmpty }
  var canGoForward: Bool { !forward.isEmpty }

  func go(_ place: Place, select: Set<String> = []) {
    if place == model.place && model.error == nil {
      if !select.isEmpty { reveal(select) }
      return
    }
    if case .search = model.place {} else { backward.append(Visit(place: model.place, selected: selectedPaths)) }
    forward = []
    if case .search = place {} else { endSearchUI() }
    open(place, select)
  }

  private func open(_ place: Place, _ select: Set<String>) {
    if !select.isEmpty { pending = (select, false, .now + 3) }
    if let columns = fileView as? ColumnView {
      model = columns.open(place, model.arrangement)
      modelChanged(fresh: true, reloadView: false)
    } else {
      selectedPaths = []
      model.go(place)
      browser?.paneChanged(self)
    }
  }

  /// Selects items that may only appear with the next reload.
  func reveal(_ paths: Set<String>, rename: Bool = false) {
    pending = (paths, rename, .now + 3)
    model.reload()
  }

  @objc func goBack(_ sender: Any?) { travel(\.backward, \.forward) }
  @objc func goForward(_ sender: Any?) { travel(\.forward, \.backward) }

  /// Key paths, not inout: opening the place makes the window read both lists, which Swift stops the app for during inout access.
  private func travel(_ from: ReferenceWritableKeyPath<PaneController, [Visit]>, _ to: ReferenceWritableKeyPath<PaneController, [Visit]>) {
    guard let visit = self[keyPath: from].popLast() else { return }
    if case .search = model.place {} else { self[keyPath: to].append(Visit(place: model.place, selected: selectedPaths)) }
    endSearchUI()
    open(visit.place, visit.selected)
  }

  @objc func goUp(_ sender: Any?) {
    guard let up = model.place.parent else { return }
    go(up, select: model.place.path.map { [$0] } ?? [])
  }

  func arrange(_ change: (inout Arrangement) -> Void) {
    var a = model.arrangement
    change(&a)
    Prefs.arrangement = a
    if let c = fileView as? ColumnView {
      a.group = .none
      c.rearrange(a)
    } else {
      model.arrangement = a
    }
  }

  @objc func setViewMode(_ sender: Any?) {
    let tag = (sender as? NSMenuItem)?.tag ?? (sender as? NSSegmentedControl)?.selectedSegment ?? (sender as? NSToolbarItemGroup)?.selectedIndex ?? 0
    guard let mode = ViewMode(rawValue: tag), mode != self.mode else { return }
    Prefs.viewMode = mode.rawValue
    useView(mode)
    updateStatus()
    browser?.paneChanged(self)
  }

  @objc func sortBy(_ sender: NSMenuItem) {
    guard let key = SortKey(rawValue: UInt8(sender.tag)) else { return }
    arrange { a in
      a.ascending = a.sort == key ? !a.ascending : key.startsAscending
      a.sort = key
    }
  }

  @objc func groupBy(_ sender: NSMenuItem) {
    guard let key = GroupKey(rawValue: UInt8(sender.tag)) else { return }
    arrange { $0.group = key }
  }

  // MARK: Search

  func search(_ text: String) {
    let query = text.trimmingCharacters(in: .whitespaces)
    if query.isEmpty { return endSearch() }
    if searchOrigin == nil {
      searchOrigin = model.place
      backward.append(Visit(place: model.place, selected: selectedPaths))
      let title = model.place.folder == nil ? "" : "“\(model.place.title)”"
      scope.segmentCount = title.isEmpty ? 1 : 2
      if !title.isEmpty { scope.setLabel(title, forSegment: 1) }
      scope.selectedSegment = 0
      scopeBar.isHidden = false
      if fileView is ColumnView { useView(.list) }
    }
    let dir = scope.selectedSegment == 1 ? searchOrigin?.folder : nil
    model.go(.search(query, scope: dir ?? URL(fileURLWithPath: "/")))
    browser?.paneChanged(self)
  }

  @objc private func scopeChanged() {
    if case .search(let q, _) = model.place { search(q) }
  }

  func endSearch() {
    guard let origin = searchOrigin else { return }
    if case .search = model.place { _ = backward.popLast() }
    endSearchUI()
    open(origin, [])
  }

  private func endSearchUI() {
    guard searchOrigin != nil else { return }
    searchOrigin = nil
    scopeBar.isHidden = true
    browser?.clearSearchField()
    if mode == .list, let saved = ViewMode(rawValue: Prefs.viewMode), saved != mode { useView(saved) }
  }

  @objc private func indexReady() {
    if case .search = model.place { model.reload() }
  }

  // MARK: Keyboard

  private var typed = ""
  private var typedAt = Date.distantPast

  /// True when the key was used.
  func handleKey(_ e: NSEvent) -> Bool {
    let flags = e.modifierFlags.intersection([.command, .option, .control])
    if !flags.isEmpty { return false }
    let shift = e.modifierFlags.contains(.shift)
    switch e.specialKey {
    case .carriageReturn?, .enter?, .newline?:
      rename(nil)
      return true
    case .tab? where browser?.isDual == true, .backTab? where browser?.isDual == true:
      browser?.switchPane()
      return true
    case .leftArrow?, .rightArrow?, .upArrow?, .downArrow?:
      let dx = e.specialKey == .rightArrow ? 1 : e.specialKey == .leftArrow ? -1 : 0
      let dy = e.specialKey == .downArrow ? 1 : e.specialKey == .upArrow ? -1 : 0
      switch fileView {
      case let v as IconView: v.move(dx, dy, extend: shift)
      case let v as GalleryView: v.move(dx + dy)
      case let v as ListView where dx != 0: v.arrow(open: dx > 0)
      case let v as ColumnView where dx != 0: v.arrow(right: dx > 0)
      default: return false
      }
      return true
    default: break
    }
    if e.characters == " " && (typed.isEmpty || typedAt.timeIntervalSinceNow < -1) {
      showQuickLook(nil)
      return true
    }
    guard let c = e.characters, let u = c.unicodeScalars.first, !CharacterSet.controlCharacters.contains(u), u.value < 0xF700 else { return false }
    typed = typedAt.timeIntervalSinceNow < -1 ? c : typed + c
    typedAt = .now
    typeSelect()
    return true
  }

  private func typeSelect() {
    guard let l = (fileView as? ColumnView).map({ _ in model.listing }) ?? model.listing else { return }
    for i in 0..<l.count {
      guard let item = l[i] else { continue }
      if item.displayName.range(of: typed, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil {
        fileView.select([item.path], reveal: true)
        return
      }
    }
  }

  // MARK: Opening

  @objc func doubleClicked(_ sender: Any?) {
    if let t = sender as? NSTableView, t.clickedRow < 0 { return }
    open(sender)
  }

  @objc func open(_ sender: Any?) {
    let items = selection
    if items.count == 1, let inside = items[0].destination { return go(inside) }
    var files: [URL] = []
    for item in items where item.archive == nil {
      if let inside = item.destination { browser?.openTab(inside) } else { files.append(item.url) }
    }
    files.forEach { NSWorkspace.shared.open($0) }
    let archived = items.filter { $0.archive != nil && !$0.isDirectory }
    if !archived.isEmpty { FileOps.shared.extractTemporarily(archived) { $0.forEach { NSWorkspace.shared.open($0) } } }
  }

  @objc func openInNewTab(_ sender: Any?) { selection.compactMap(\.destination).forEach { browser?.openTab($0) } }

  @objc private func openWith(_ sender: NSMenuItem) {
    guard let app = sender.representedObject as? URL else { return }
    NSWorkspace.shared.open(selectedURLs, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
  }

  @objc func showOriginal(_ sender: Any?) {
    guard let item = selection.first else { return }
    let url = item.isAlias ? item.resolved ?? item.url : item.url
    go(.folder(url.deletingLastPathComponent()), select: [url.path])
  }

  @objc func showPackageContents(_ sender: Any?) { selection.first.map { go(.folder($0.url)) } }
  @objc func revealInFinder(_ sender: Any?) {
    if Replacement.isOn { Replacement.showInFinder(selectedURLs) } else { NSWorkspace.shared.activateFileViewerSelecting(selectedURLs) }
  }
  @objc private func openPrivacySettings() {
    Access.openSettings()
  }

  // MARK: File commands

  private func selectLater(_ urls: [URL]) { reveal(Set(urls.map(\.path))) }

  @objc func newFolder(_ sender: Any?) {
    guard let dir = model.place.folder else { return }
    FileOps.shared.newFolder(in: dir) { [weak self] in self?.reveal([$0.path], rename: true) }
  }

  @objc func newFolderWithSelection(_ sender: Any?) {
    guard let dir = model.place.folder else { return }
    FileOps.shared.newFolder(in: dir, containing: selectedURLs) { [weak self] in self?.reveal([$0.path], rename: true) }
  }

  @objc func rename(_ sender: Any?) {
    let items = selection
    if items.count == 1, items[0].archive == nil { startRename(items[0].path) }
    if items.count > 1 { RenamePanel.show(selectedURLs, over: view.window) }
  }

  func commitRename(_ item: Item, to name: String) {
    let to = item.url.deletingLastPathComponent().appendingPathComponent(name)
    if FileOps.shared.rename([(item.url, to)]) { reveal([to.path]) }
  }

  @objc func duplicate(_ sender: Any?) { FileOps.shared.duplicate(selectedURLs) { [weak self] in self?.selectLater($0) } }
  @objc func makeAlias(_ sender: Any?) { FileOps.shared.makeAlias(selectedURLs) { [weak self] in self?.selectLater($0) } }
  @objc func compress(_ sender: Any?) { FileOps.shared.compress(selectedURLs) { [weak self] in self?.selectLater($0) } }
  /// The menu item turns into Put Back inside the Trash; the toolbar button can only delete there.
  @objc func moveToTrash(_ sender: Any?) {
    if selectedURLs.isEmpty { return }
    if !inTrash { return FileOps.shared.trash(selectedURLs) }
    if sender is NSMenuItem { FileOps.shared.putBack(selectedURLs) } else { FileOps.shared.delete(selectedURLs) }
  }
  var inTrash: Bool { (model.place.path ?? selection.first?.folder).map(Trash.contains) ?? false }
  @objc func deleteImmediately(_ sender: Any?) { if !selectedURLs.isEmpty { FileOps.shared.delete(selectedURLs) } }
  @objc func getInfo(_ sender: Any?) {
    let items = selection.filter { $0.archive == nil }
    if items.isEmpty, let dir = model.place.folder { return InfoPanel.show(dir) }
    items.prefix(10).forEach { InfoPanel.show($0.url) }
  }

  @objc func rotateLeft(_ sender: Any?) { QuickActions.rotate(selectedURLs, right: false) }
  @objc func rotateRight(_ sender: Any?) { QuickActions.rotate(selectedURLs, right: true) }
  @objc func createPDF(_ sender: Any?) { QuickActions.makePDF(selectedURLs) { [weak self] in self?.selectLater($0) } }
  @objc func convertImage(_ sender: Any?) {
    let urls = selectedURLs
    guard let how = QuickActions.askConversion(urls.count) else { return }
    QuickActions.convert(urls, how) { [weak self] in self?.selectLater($0) }
  }
  @objc func runWorkflow(_ sender: NSMenuItem) { (sender.representedObject as? URL).map { QuickActions.run($0, on: selectedURLs) } }

  private func quickActions(_ items: [Item]) -> [NSMenuItem] {
    func item(_ title: String, _ action: Selector, _ symbol: String) -> NSMenuItem {
      let m = NSMenuItem(title: title, action: action, keyEquivalent: "")
      m.target = self
      m.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      return m
    }
    let images = items.allSatisfy(QuickActions.isImage)
    var all: [NSMenuItem] = []
    if items.allSatisfy({ QuickActions.isImage($0) || QuickActions.isPDF($0) }) {
      all += [item("Rotate Left", #selector(rotateLeft), "rotate.left"), item("Rotate Right", #selector(rotateRight), "rotate.right")]
      if images || items.count > 1 { all.append(item("Create PDF", #selector(createPDF), "doc.richtext")) }
      if images { all.append(item("Convert Image…", #selector(convertImage), "photo")) }
    }
    return all + QuickActions.workflows(for: items).map { w in
      let m = item(w.title, #selector(runWorkflow), "gearshape")
      m.representedObject = w.file
      return m
    }
  }

  @objc func extractHere(_ sender: Any?) {
    for item in selection where item.isArchive {
      FileOps.shared.extract(item.url, to: item.url.deletingLastPathComponent()) { [weak self] in self?.selectLater($0) }
    }
  }

  @objc func copy(_ sender: Any?) {
    let items = selection
    if items.isEmpty { return }
    Cargo.board.clearContents()
    Cargo.board.writeObjects(items.enumerated().map { n, item in
      let p = NSPasteboardItem()
      if let archive = item.archive {
        p.setString("\(archive.path)\n\(item.inner)", forType: Cargo.type)
        return p
      }
      p.setString(item.url.absoluteString, forType: .fileURL)
      // As Finder does: apps that take only text get the name, and some look for the file only if there is a picture too.
      p.setString(item.displayName, forType: .string)
      if n == 0, let icon = Icons.icns(item) { p.setData(icon, forType: .init("com.apple.icns")) }
      return p
    })
  }

  @objc func copyPathname(_ sender: Any?) {
    let paths = selection.isEmpty ? [model.place.path].compactMap { $0 } : selection.map(\.path)
    Cargo.board.clearContents()
    Cargo.board.setString(paths.joined(separator: "\n"), forType: .string)
  }

  @objc func paste(_ sender: Any?) { paste(move: false) }
  @objc func pasteMove(_ sender: Any?) { paste(move: true) }

  private func paste(move: Bool) {
    guard let dir = model.place.folder, let cargo = Cargo.read(Cargo.board) else { return }
    FileOps.shared.transfer(cargo, to: dir, move: move) { [weak self] in self?.selectLater($0) }
  }

  @objc func copyToOtherPane(_ sender: Any?) { toOtherPane(move: false) }
  @objc func moveToOtherPane(_ sender: Any?) { toOtherPane(move: true) }

  private func toOtherPane(move: Bool) {
    guard let other = browser?.otherPane, let dir = other.model.place.folder else { return }
    let items = selection
    if let archive = items.first?.archive {
      FileOps.shared.transfer(.archived(archive, items.map(\.inner)), to: dir, move: false) { other.selectLater($0) }
    } else if !items.isEmpty {
      FileOps.shared.transfer(.files(selectedURLs), to: dir, move: move) { other.selectLater($0) }
    }
  }

  @objc func selectAllItems(_ sender: Any?) { (fileView.keyView as? NSTableView)?.selectAll(sender) ?? (fileView.keyView as? NSCollectionView)?.selectAll(sender) }
  @objc func deselectAllItems(_ sender: Any?) { fileView.select([], reveal: false) }

  @objc func share(_ sender: Any?) {
    let anchor = (sender as? NSView) ?? fileView.keyView
    guard !selectedURLs.isEmpty else { return }
    NSSharingServicePicker(items: selectedURLs).show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
  }

  // MARK: Tags

  @objc func toggleTag(_ sender: NSMenuItem) { (sender.representedObject as? String).map(toggleTag(named:)) }

  func toggleTag(named name: String) {
    let items = selection.filter { $0.archive == nil }
    let hasAll = items.allSatisfy { Tag.read($0.path).contains { $0.name == name } }
    for item in items {
      var names = Tag.read(item.path).map(\.name)
      names.removeAll { $0 == name }
      if !hasAll { names.append(name) }
      do { try Tag.write(names, to: item.url) } catch {
        return FileOps.report("The tag can’t be changed.", [error.localizedDescription])
      }
    }
    reveal(selectedPaths)
  }

  func tagItems() -> [NSMenuItem] {
    let items = selection.filter { $0.archive == nil }
    let tags = items.map { Set(Tag.read($0.path).map(\.name)) }
    return Tag.standard.map { tag in
      let m = NSMenuItem(title: tag.name, action: #selector(toggleTag(_:)), keyEquivalent: "")
      m.target = self
      m.image = tag.dot()
      m.representedObject = tag.name
      m.state = !tags.isEmpty && tags.allSatisfy { $0.contains(tag.name) } ? .on : .off
      return m
    }
  }

  // MARK: Context menu

  func contextMenu() -> NSMenu {
    let menu = NSMenu()
    let items = selection
    func add(_ title: String, _ action: Selector, _ symbol: String? = nil) {
      let m = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
      m.target = self
      m.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }
    func submenu(_ title: String, _ children: [NSMenuItem]) {
      let m = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
      m.submenu = NSMenu()
      children.forEach { m.submenu!.addItem($0) }
    }
    guard let first = items.first else {
      if inTrash {
        menu.addItem(withTitle: "Empty Trash…", action: #selector(AppDelegate.emptyTrash), keyEquivalent: "")
        menu.addItem(.separator())
        submenu("View", Menus.views())
        submenu("Sort By", Menus.sorts())
        submenu("Group By", Menus.groups())
        return menu
      }
      add("New Folder", #selector(newFolder))
      menu.addItem(.separator())
      add("Get Info", #selector(getInfo))
      if Cargo.read(Cargo.board) != nil { add("Paste", #selector(paste(_:))) }
      menu.addItem(.separator())
      submenu("View", Menus.views())
      submenu("Sort By", Menus.sorts())
      submenu("Group By", Menus.groups())
      if model.place.folder?.path == RulesStore.folder.path {
        menu.addItem(.separator())
        menu.addItem(withTitle: "Downloads Rules…", action: #selector(AppDelegate.showRules), keyEquivalent: "")
      }
      return menu
    }
    let what = items.count == 1 ? "“\(first.displayName)”" : "\(items.count) Items"
    add("Open", #selector(open(_:)))
    if items.contains(where: { $0.destination != nil }) { add("Open in New Tab", #selector(openInNewTab)) }
    if first.archive != nil {
      menu.addItem(.separator())
      add("Quick Look", #selector(showQuickLook))
      add("Copy", #selector(copy(_:)))
      return menu
    }
    if !first.isFolder {
      let apps = NSWorkspace.shared.urlsForApplications(toOpen: first.url).prefix(12)
      submenu("Open With", apps.map { app in
        let m = NSMenuItem(title: FileManager.default.displayName(atPath: app.path), action: #selector(openWith), keyEquivalent: "")
        m.target = self
        m.representedObject = app
        m.image = NSWorkspace.shared.icon(forFile: app.path)
        m.image?.size = NSSize(width: 16, height: 16)
        return m
      })
    }
    if items.count == 1, first.isPackage { add("Show Package Contents", #selector(showPackageContents)) }
    if items.count == 1, first.isAlias { add("Show Original", #selector(showOriginal)) }
    if searchOrigin != nil || model.place.folder == nil { add("Show in Enclosing Folder", #selector(showOriginal)) }
    menu.addItem(.separator())
    add(inTrash ? "Put Back" : "Move to Trash", #selector(moveToTrash), inTrash ? "trash.slash" : "trash")
    if inTrash {
      add("Delete Immediately…", #selector(deleteImmediately))
      menu.addItem(withTitle: "Empty Trash…", action: #selector(AppDelegate.emptyTrash), keyEquivalent: "")
    }
    menu.addItem(.separator())
    add("Get Info", #selector(getInfo))
    add(items.count == 1 ? "Rename" : "Rename…", #selector(rename(_:)))
    if !inTrash {
      if items.contains(where: \.isArchive) { add("Extract", #selector(extractHere)) }
      add("Compress \(what)", #selector(compress))
      add("Duplicate", #selector(duplicate(_:)))
      add("Make Alias", #selector(makeAlias))
    }
    add(inTrash ? "Quick Look \(what)" : "Quick Look", #selector(showQuickLook))
    if items.count > 1, !inTrash { add("New Folder with Selection (\(items.count) Items)", #selector(newFolderWithSelection)) }
    menu.addItem(.separator())
    add("Copy", #selector(copy(_:)))
    if !inTrash { add("Share…", #selector(share)) }
    menu.addItem(.separator())
    let row = NSMenuItem()
    row.view = TagRow(self, Set(Tag.read(first.path).map(\.name)))
    menu.addItem(row)
    let quick = inTrash ? [] : quickActions(items)
    if !quick.isEmpty {
      menu.addItem(.separator())
      submenu("Quick Actions", quick)
    }
    return menu
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    let items = selection
    let real = !items.isEmpty && items.allSatisfy { $0.archive == nil }
    let a = model.arrangement
    switch item.action {
    case #selector(goBack): return canGoBack
    case #selector(goForward): return canGoForward
    case #selector(goUp): return model.place.parent != nil
    case #selector(setViewMode):
      item.state = item.tag == mode.rawValue ? .on : .off
      return true
    case #selector(sortBy):
      item.state = item.tag == Int(a.sort.rawValue) ? .on : .off
      return true
    case #selector(groupBy):
      item.state = item.tag == Int(a.group.rawValue) ? .on : .off
      return mode == .icons || mode == .list
    case #selector(newFolder): return model.place.folder != nil && !inTrash
    case #selector(paste(_:)), #selector(pasteMove): return model.place.folder != nil && !inTrash && Cargo.read(Cargo.board) != nil
    case #selector(open(_:)), #selector(showQuickLook), #selector(copy(_:)), #selector(deselectAllItems): return !items.isEmpty
    case #selector(openInNewTab): return items.contains { $0.destination != nil }
    case #selector(extractHere): return !inTrash && items.contains(where: \.isArchive)
    case #selector(copyToOtherPane), #selector(moveToOtherPane):
      return !items.isEmpty && browser?.otherPane?.model.place.folder != nil && browser?.otherPane?.inTrash == false && (item.action == #selector(copyToOtherPane) || real)
    case #selector(moveToTrash):
      item.title = inTrash ? "Put Back" : "Move to Trash"
      return real
    case #selector(duplicate(_:)), #selector(makeAlias), #selector(compress), #selector(newFolderWithSelection): return real && !inTrash
    case #selector(deleteImmediately), #selector(rename(_:)), #selector(share), #selector(toggleTag(_:)), #selector(showOriginal),
      #selector(revealInFinder):
      return real
    default: return true
    }
  }

  // MARK: Drag and drop

  func dragItem(_ item: Item) -> NSPasteboardWriting { item.archive == nil ? item.url as NSURL : ArchivedItemPromise(item) }

  private var dragged: (number: Int, cargo: Cargo?) = (-1, nil)

  private func cargo(_ info: NSDraggingInfo) -> Cargo? {
    if dragged.number != info.draggingSequenceNumber { dragged = (info.draggingSequenceNumber, Cargo.read(info.draggingPasteboard)) }
    return dragged.cargo
  }

  /// The Dock's Trash only says "delete" and leaves the rest to the app the drag came from.
  func dragEnded(_ board: NSPasteboard, _ operation: NSDragOperation) {
    guard operation == .delete, case .files(let all)? = Cargo.read(board) else { return }
    let urls = all.filter { !Trash.contains($0.path) }
    if !urls.isEmpty { FileOps.shared.trash(urls) }
  }

  /// Finder's rule: move within a disk, copy between disks; Option copies, Command moves.
  func dropOperation(_ info: NSDraggingInfo, into dir: URL?) -> NSDragOperation {
    guard let dir, let cargo = cargo(info) else { return [] }
    guard case .files(let urls) = cargo else { return Trash.contains(dir.path) ? [] : .copy }
    if Trash.contains(dir.path) { return urls.contains { Trash.contains($0.path) } ? [] : .move }
    let mask = info.draggingSourceOperationMask
    if urls.contains(where: { dir.path == $0.path || dir.path.hasPrefix($0.path + "/") }) { return [] }
    if mask == .copy { return .copy }
    // Nothing will happen, but Finder accepts it too: the folder lights up and the drag doesn't fly back.
    if urls.allSatisfy({ $0.deletingLastPathComponent().path == dir.path }) { return .move }
    if mask == .generic { return .generic }
    let volume = { (u: URL) in (try? u.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject }
    return mask.contains(.move) && volume(urls[0]) == volume(dir) ? .move : .copy
  }

  func drop(_ info: NSDraggingInfo, into dir: URL?) -> Bool {
    let op = dropOperation(info, into: dir)
    guard let dir, !op.isEmpty, let cargo = cargo(info) else { return false }
    springLoad(nil, nil)
    let here = dir.path == model.place.folder?.path
    // Let the drag finish before a question about replacing can appear. Not a main-queue
    // block: a dialog opened from one would hold up the whole queue.
    RunLoop.main.perform { [weak self] in
      if Trash.contains(dir.path), case .files(let urls) = cargo { return FileOps.shared.trash(urls) }
      FileOps.shared.transfer(cargo, to: dir, move: op != .copy) { if here { self?.selectLater($0) } }
    }
    return true
  }

  private var spring: (place: Place, timer: Timer)?

  /// Holding a drag over a folder opens it.
  func springLoad(_ place: Place?, _ info: NSDraggingInfo?) {
    if place == spring?.place { return }
    spring?.timer.invalidate()
    spring = nil
    guard let place else { return }
    let timer = Timer(timeInterval: 0.9, repeats: false) { [weak self] _ in
      self?.spring = nil
      self?.go(place)
    }
    RunLoop.main.add(timer, forMode: .common)
    spring = (place, timer)
  }

  // MARK: Quick Look

  private var previews: [URL] = []

  @objc func showQuickLook(_ sender: Any?) {
    if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { return QLPreviewPanel.shared().orderOut(nil) }
    let items = selection
    if items.isEmpty { return }
    if items[0].archive != nil {
      FileOps.shared.extractTemporarily(items.filter { !$0.isDirectory }) { [weak self] files in
        self?.previews = files
        if !files.isEmpty { QLPreviewPanel.shared().makeKeyAndOrderFront(nil) }
      }
    } else {
      previews = items.map(\.url)
      QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
    }
  }

  private func refreshPreview() {
    let items = selection
    if items.isEmpty || items[0].archive != nil { return }
    previews = items.map(\.url)
    QLPreviewPanel.shared().reloadData()
  }

  override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
  override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
    panel.dataSource = self
    panel.delegate = self
  }
  override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
    panel.dataSource = nil
    panel.delegate = nil
  }

  func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previews.count }
  func previewPanel(_ panel: QLPreviewPanel!, previewItemAt i: Int) -> QLPreviewItem! { previews[i] as NSURL }
  func previewPanel(_ panel: QLPreviewPanel!, handle e: NSEvent!) -> Bool {
    // Arrow keys keep moving the selection underneath, as in Finder.
    guard e.type == .keyDown, previews.count <= 1, [.upArrow, .downArrow, .leftArrow, .rightArrow].contains(e.specialKey) else { return false }
    fileView.keyView.keyDown(with: e)
    return true
  }
  func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
    (item.previewItemURL?.path).map { fileView.frameOnScreen(of: $0) } ?? .zero
  }
}

/// The row of coloured dots at the bottom of Finder's context menu.
private final class TagRow: NSView {
  private let pane: PaneController

  init(_ pane: PaneController, _ current: Set<String>) {
    self.pane = pane
    super.init(frame: NSRect(x: 0, y: 0, width: 210, height: 28))
    for (i, tag) in Tag.standard.enumerated() {
      let b = NSButton(image: tag.dot(18, ring: current.contains(tag.name)), target: self, action: #selector(pick))
      b.isBordered = false
      b.tag = i
      b.toolTip = tag.name
      b.setAccessibilityLabel(tag.name)
      b.frame = NSRect(x: 14 + i * 26, y: 4, width: 20, height: 20)
      addSubview(b)
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  @objc private func pick(_ sender: NSButton) {
    enclosingMenuItem?.menu?.cancelTracking()
    let name = Tag.standard[sender.tag].name
    DispatchQueue.main.async { [pane] in pane.toggleTag(named: name) }
  }
}

/// Finder's path bar: double-click a folder to go there, drop files on it.
final class PathBar: NSView {
  weak var pane: PaneController?
  private let control = NSPathControl()
  private var places: [Place] = []
  private var shown: String?

  init() {
    super.init(frame: .zero)
    control.pathStyle = .standard
    control.isEditable = false
    control.font = .systemFont(ofSize: 11)
    control.target = self
    control.doubleAction = #selector(openClicked)
    control.focusRingType = .none
    control.translatesAutoresizingMaskIntoConstraints = false
    control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    addSubview(control)
    registerForDraggedTypes(Cargo.types)
    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 26), control.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      control.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10), control.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError() }

  override func draw(_ r: NSRect) {
    NSColor.separatorColor.setFill()
    NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
  }

  func update(_ item: Item?) {
    let path = item?.path ?? pane?.model.place.path ?? ""
    if path == shown { return }
    shown = path
    places = []
    var items: [NSPathControlItem] = []
    func add(_ title: String, _ icon: NSImage, _ place: Place) {
      let i = NSPathControlItem()
      i.title = title
      i.image = icon.copy() as? NSImage
      i.image?.size = NSSize(width: 16, height: 16)
      items.insert(i, at: 0)
      places.insert(place, at: 0)
    }
    var place = path.isEmpty ? nil : pane?.model.place
    if let item {
      let parent = item.archive == nil ? Place.folder(URL(fileURLWithPath: item.folder)) : place
      add(item.displayName, Icons.icon(item), item.destination ?? .folder(item.url))
      // The selected item sits in the folder shown, or in one opened below it.
      place = parent
    }
    while let p = place {
      if let path = p.path, Trash.isRoot(path) {
        add("Trash", Icons.icon(path: Trash.home), .folder(URL(fileURLWithPath: Trash.home)))
        break
      }
      add(p.title, p.path.map { Icons.icon(path: $0) } ?? Icons.folder, p)
      place = p.parent
    }
    control.pathItems = items
  }

  private func place(at i: NSPathControlItem?) -> Place? {
    i.flatMap { hit in control.pathItems.firstIndex { $0 === hit || $0.title == hit.title } }.map { places[$0] }
  }

  @objc private func openClicked() {
    guard let i = control.clickedPathItem, let target = place(at: i) else { return }
    if case .folder(let u) = target, (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true { pane?.open(nil) } else { pane?.go(target) }
  }

  private func folder(_ info: NSDraggingInfo) -> URL? {
    guard let cell = control.cell as? NSPathCell else { return nil }
    let at = control.convert(info.draggingLocation, from: nil)
    let hit = cell.pathComponentCell(at: at, withFrame: control.bounds, in: control)
    return hit.flatMap { c in cell.pathComponentCells.firstIndex(of: c) }.flatMap { places.indices.contains($0) ? places[$0].folder : nil }
  }

  override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation { pane?.dropOperation(info, into: folder(info)) ?? [] }
  override func performDragOperation(_ info: NSDraggingInfo) -> Bool { pane?.drop(info, into: folder(info)) ?? false }
}

final class StatusBar: NSView {
  weak var pane: PaneController?
  private let label = NSTextField(labelWithString: "")
  private let slider = NSSlider(value: Prefs.iconSize, minValue: 32, maxValue: 256, target: nil, action: nil)

  init() {
    super.init(frame: .zero)
    label.font = .systemFont(ofSize: 11)
    label.textColor = .secondaryLabelColor
    label.lineBreakMode = .byTruncatingTail
    slider.controlSize = .mini
    slider.target = self
    slider.action = #selector(zoom)
    slider.setAccessibilityLabel("Icon size")
    for v in [label, slider] {
      v.translatesAutoresizingMaskIntoConstraints = false
      addSubview(v)
    }
    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 24), label.centerXAnchor.constraint(equalTo: centerXAnchor),
      label.centerYAnchor.constraint(equalTo: centerYAnchor), label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 10),
      slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14), slider.centerYAnchor.constraint(equalTo: centerYAnchor),
      slider.widthAnchor.constraint(equalToConstant: 80),
    ])
  }

  required init?(coder: NSCoder) { fatalError() }

  override func draw(_ r: NSRect) {
    NSColor.separatorColor.setFill()
    NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
  }

  @objc private func zoom() { Prefs.iconSize = slider.doubleValue.rounded() }

  func update(total: Int, selected: Int, size: UInt64?, showsSlider: Bool) {
    slider.isHidden = !showsSlider
    var text = selected > 0 ? "\(selected.formatted()) of \(total.formatted()) selected" : Format.count(total)
    if let size { text += ", \(Format.size(size))" }
    if let dir = pane?.model.place.folder,
      let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage, free > 0
    {
      text += ", \(Format.size(UInt64(free))) available"
    }
    label.stringValue = text
  }
}
