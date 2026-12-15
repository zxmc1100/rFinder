import AppKit
import RFEngine

struct JobStatus: Decodable {
  enum State: String, Decodable { case waiting, running, paused, done, failed, cancelled }
  var id: UInt64
  var state: State
  var phase: String
  var current: String
  var files, files_done, bytes, bytes_done: UInt64
  var errors: [String]
  var created: [String]
  var moved: [[String]]

  var isFinished: Bool { state == .done || state == .failed || state == .cancelled }
  var fraction: Double? {
    if bytes > 0 { return min(1, Double(bytes_done) / Double(bytes)) }
    return files > 0 ? Double(files_done) / Double(files) : nil
  }
}

private struct Request: Encodable {
  var op: String
  var pairs: [[String]]?
  var verify: Bool?
  var archive: String?
  var inner: [String]?
  var dest: String?
  var paths: [String]?
}

/// What a drag or paste carries.
enum Cargo {
  case files([URL])
  case archived(URL, [String])

  static let type = NSPasteboard.PasteboardType("app.rfinder.archived")
  static let types: [NSPasteboard.PasteboardType] = [.fileURL, type]
  static var board = NSPasteboard.general

  static func read(_ board: NSPasteboard) -> Cargo? {
    let archived = (board.pasteboardItems ?? []).compactMap { $0.string(forType: type)?.components(separatedBy: "\n") }
    if let first = archived.first, first.count == 2 {
      return .archived(URL(fileURLWithPath: first[0]), archived.compactMap { $0.count == 2 ? $0[1] : nil })
    }
    let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    return urls.isEmpty ? nil : .files(urls.map(\.standardizedFileURL))
  }
}

/// Lets items inside an archive be dragged to other apps; they are extracted on drop.
final class ArchivedItemPromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
  private var item: Item!
  private static let queue = OperationQueue()

  convenience init(_ item: Item) {
    self.init()
    self.item = item
    fileType = item.isDirectory ? "public.folder" : "public.data"
    delegate = self
  }

  override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
    super.writableTypes(for: pasteboard) + [Cargo.type]
  }

  override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
    type == Cargo.type ? "\(item.archive!.path)\n\(item.inner)" : super.pasteboardPropertyList(forType: type)
  }

  func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType fileType: String) -> String { item.name }
  func operationQueue(for p: NSFilePromiseProvider) -> OperationQueue { Self.queue }

  func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
    DispatchQueue.main.async { [item] in
      FileOps.shared.extractTemporarily([item!]) { files in
        do {
          guard let file = files.first else { throw CocoaError(.fileReadCorruptFile) }
          try FileManager.default.moveItem(at: file, to: url)
          completionHandler(nil)
        } catch { completionHandler(error) }
      }
    }
  }
}

/// Everything that changes files. Work runs in the engine's queue; undo is app-wide, as in Finder.
final class FileOps: ObservableObject {
  static let shared = FileOps()
  let undo = UndoManager()

  struct Job: Identifiable {
    let id: UInt64
    let title: String
    let started = Date()
    var status: JobStatus?
    let done: (JobStatus) -> Void
  }
  @Published private(set) var jobs: [Job] = []
  private var timer: Timer?

  // MARK: Copy and move

  func transfer(_ cargo: Cargo, to dir: URL, move: Bool, then select: @escaping ([URL]) -> Void = { _ in }) {
    switch cargo {
    case .archived(let archive, let inner): extract(archive, inner, to: dir, then: select)
    case .files(let urls):
      var pairs: [(URL, URL)] = []
      var replaced: [URL] = []
      var forAll: Choice?
      for src in urls {
        let here = src.deletingLastPathComponent().path == dir.path
        if here && move { continue }
        let dst = dir.appendingPathComponent(src.lastPathComponent)
        if here {
          pairs.append((src, Self.copyName(src)))
        } else if !Self.exists(dst) {
          pairs.append((src, dst))
        } else {
          switch forAll ?? ask(src, dst, move: move, many: urls.count > 1, forAll: &forAll) {
          case .stop: return
          case .skip: continue
          case .keepBoth: pairs.append((src, Engine.unique(dst)))
          case .merge where Self.isFolder(src) && Self.isFolder(dst): pairs.append((src, dst))
          case .merge, .replace:
            replaced.append(dst)
            pairs.append((src, dst))
          }
        }
      }
      if pairs.isEmpty { return }
      let what = pairs.count == 1 ? "“\(pairs[0].0.lastPathComponent)”" : Format.count(pairs.count)
      let run = { (trashed: [(URL, URL)]) in
        let request = Request(op: move ? "move" : "copy", pairs: pairs.map { [$0.path, $1.path] }, verify: Prefs.verifyCopies)
        self.submit(request, "\(move ? "Moving" : "Copying") \(what) to “\(dir.lastPathComponent)”") { status in
          self.undo.beginUndoGrouping()
          // Undo runs last-in first-out: what was replaced returns after its spot is free again.
          if !trashed.isEmpty { self.registerMove(trashed, "Replace") }
          let moved = status.moved.map { (URL(fileURLWithPath: $0[0]), URL(fileURLWithPath: $0[1])) }
          let created = status.created.map { URL(fileURLWithPath: $0) }
          if !moved.isEmpty { self.registerMove(moved, "Move of \(what)") }
          if !created.isEmpty { self.registerCreated(created, "Copy of \(what)") }
          self.undo.endUndoGrouping()
          select(pairs.map(\.1))
        }
      }
      // Replaced items go to the Trash, never straight to nothing.
      if replaced.isEmpty { run([]) } else { trashItems(replaced) { $0.count == replaced.count ? run($0) : self.putBack($0) } }
    }
  }

  func duplicate(_ urls: [URL], then select: @escaping ([URL]) -> Void) {
    for (dir, files) in Dictionary(grouping: urls, by: { $0.deletingLastPathComponent() }) {
      transfer(.files(files), to: dir, move: false, then: select)
    }
  }

  private enum Choice { case keepBoth, replace, merge, skip, stop }

  private func ask(_ src: URL, _ dst: URL, move: Bool, many: Bool, forAll: inout Choice?) -> Choice {
    let alert = NSAlert()
    let name = dst.lastPathComponent
    let folders = Self.isFolder(src) && Self.isFolder(dst)
    alert.messageText = "\(folders ? "A folder" : "An item") named “\(name)” already exists in this location. Do you want to replace it with the one you’re \(move ? "moving" : "copying")?"
    alert.informativeText = folders ? "Merge keeps the files of both folders. A replaced folder goes to the Trash." : "The replaced item goes to the Trash."
    var choices: [Choice] = []
    func button(_ title: String, _ c: Choice) {
      alert.addButton(withTitle: title)
      choices.append(c)
    }
    button("Keep Both", .keepBoth)
    if folders { button("Merge", .merge) }
    button("Replace", .replace)
    if many { button("Skip", .skip) }
    button("Stop", .stop)
    alert.buttons.last?.keyEquivalent = "\u{1b}"
    if many {
      alert.showsSuppressionButton = true
      alert.suppressionButton?.title = "Apply to All"
    }
    let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    let choice = choices.indices.contains(index) ? choices[index] : .stop
    if alert.suppressionButton?.state == .on { forAll = choice }
    return choice
  }

  static func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

  private static func isFolder(_ url: URL) -> Bool {
    let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
    return v?.isDirectory == true && v?.isPackage != true
  }

  /// "name copy.ext", then "name copy 2.ext".
  private static func copyName(_ url: URL) -> URL {
    let ext = isFolder(url) ? "" : url.pathExtension
    let stem = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
    let isCopy = stem.range(of: #" copy( \d+)?$"#, options: .regularExpression) != nil
    let name = (isCopy ? stem : stem + " copy") + (ext.isEmpty ? "" : "." + ext)
    return Engine.unique(url.deletingLastPathComponent().appendingPathComponent(name))
  }

  // MARK: Trash and delete

  func trash(_ urls: [URL]) {
    trashItems(urls) { done in
      if !done.isEmpty { self.registerMove(done, "Move to Trash") }
    }
  }

  /// Calls back with (original, where it is in the Trash).
  private func trashItems(_ urls: [URL], _ done: @escaping ([(URL, URL)]) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      let (moved, failed) = Self.trashNow(urls)
      DispatchQueue.main.async {
        done(moved)
        if let first = failed.first { self.offerDelete(failed.map(\.0), because: first.1) }
      }
    }
  }

  private static func trashNow(_ urls: [URL]) -> ([(URL, URL)], [(URL, Error)]) {
    var moved: [(URL, URL)] = []
    var failed: [(URL, Error)] = []
    for url in urls {
      do {
        var to: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &to)
        if let to = to as URL? { moved.append((url, to)) }
      } catch { failed.append((url, error)) }
    }
    return (moved, failed)
  }

  private func offerDelete(_ urls: [URL], because error: Error) {
    // Only disks without a Trash qualify; a permission problem must not turn into a delete.
    guard (error as? CocoaError)?.code == .featureUnsupported else { return Self.report("The item can’t be moved to the Trash.", [error.localizedDescription]) }
    delete(urls)
  }

  func delete(_ urls: [URL]) {
    let what = urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : "these \(urls.count) items"
    guard Self.confirm("Are you sure you want to delete \(what)?", "This will be deleted immediately. You can’t undo this action.", "Delete") else { return }
    submit(Request(op: "delete", paths: urls.map(\.path)), "Deleting \(what)") { _ in }
  }

  func putBack(_ urls: [URL]) {
    DispatchQueue.global(qos: .userInitiated).async {
      let known = Trash.origins(urls)
      DispatchQueue.main.async { RunLoop.main.perform { self.putBack(urls, known) } }
    }
  }

  /// Items without a known place go where the user says.
  private func putBack(_ urls: [URL], _ known: [URL: URL]) {
    var pairs = urls.compactMap { url in known[url].map { (url, $0) } }
    let lost = urls.filter { known[$0] == nil }
    if !lost.isEmpty {
      let panel = NSOpenPanel()
      (panel.canChooseFiles, panel.canChooseDirectories, panel.canCreateDirectories, panel.prompt) = (false, true, true, "Put Back Here")
      panel.message = "rFinder can’t tell where \(lost.count == 1 ? "“\(lost[0].lastPathComponent)” was" : "\(lost.count) items were"). Choose a folder."
      if panel.runModal() == .OK, let dir = panel.url { pairs += lost.map { ($0, dir.appendingPathComponent($0.lastPathComponent)) } }
    }
    if pairs.isEmpty { return }
    let moves = pairs.map { [$0.0.path, Engine.unique($0.1).path] }
    submit(Request(op: "move", pairs: moves, verify: false), "Putting back \(Format.count(moves.count))") { s in
      let done = s.moved.map { (URL(fileURLWithPath: $0[0]), URL(fileURLWithPath: $0[1])) }
      if !done.isEmpty { self.registerMove(done, "Put Back") }
    }
  }

  func emptyTrash() {
    guard (try? FileManager.default.contentsOfDirectory(atPath: Trash.home)) != nil else {
      return Self.report("rFinder can’t open the Trash.", ["It needs Full Disk Access in System Settings › Privacy & Security. " + Access.help])
    }
    let files = Trash.items(Trash.home) + Trash.elsewhere()
    guard !files.isEmpty, Self.confirm("Are you sure you want to permanently erase the items in the Trash?", "You can’t undo this action.", "Empty Trash") else { return }
    submit(Request(op: "delete", paths: files), "Emptying the Trash") { _ in }
  }

  // MARK: Create, rename, archives

  func newFolder(in dir: URL, containing urls: [URL] = [], then: @escaping (URL) -> Void) {
    let url = Engine.unique(dir.appendingPathComponent(urls.isEmpty ? "untitled folder" : "New Folder With Items"))
    do {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
      registerCreated([url], "New Folder")
      if urls.isEmpty { then(url) } else { transfer(.files(urls), to: url, move: true) { _ in then(url) } }
    } catch { Self.report("The folder can’t be created.", [error.localizedDescription]) }
  }

  func makeAlias(_ urls: [URL], then select: @escaping ([URL]) -> Void) {
    var made: [URL] = []
    for url in urls {
      let alias = Engine.unique(url.deletingLastPathComponent().appendingPathComponent(url.deletingPathExtension().lastPathComponent + " alias"))
      do {
        let data = try url.bookmarkData(options: .suitableForBookmarkFile)
        try URL.writeBookmarkData(data, to: alias)
        made.append(alias)
      } catch { Self.report("The alias can’t be created.", [error.localizedDescription]) }
    }
    if made.isEmpty { return }
    registerCreated(made, "Make Alias")
    select(made)
  }

  @discardableResult
  func rename(_ pairs: [(URL, URL)], _ name: String = "Rename") -> Bool {
    let moving = pairs.filter { $0.0 != $0.1 }
    if moving.isEmpty { return true }
    if case .failure(let e) = Engine.answer(Bool.self, rf_rename_apply(Engine.json(moving.map { [$0.path, $1.path] }), false)) {
      Self.report("The name can’t be changed.", [e.message])
      return false
    }
    undo.registerUndo(withTarget: self) { $0.rename(moving.map { ($1, $0) }, name) }
    undo.setActionName(name)
    return true
  }

  func extract(_ archive: URL, _ inner: [String] = [], to dir: URL, then select: @escaping ([URL]) -> Void) {
    submit(Request(op: "extract", archive: archive.path, inner: inner, dest: dir.path), "Extracting from “\(archive.lastPathComponent)”") { s in
      let made = s.created.map { URL(fileURLWithPath: $0) }
      if !made.isEmpty { self.registerCreated(made, "Extract") }
      select(made)
    }
  }

  static let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("rFinder-\(getpid())")

  /// For opening or previewing something inside an archive.
  func extractTemporarily(_ items: [Item], _ done: @escaping ([URL]) -> Void) {
    guard let archive = items.first?.archive else { return done([]) }
    let dir = Self.temporary.appendingPathComponent(UUID().uuidString)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    submit(Request(op: "extract", archive: archive.path, inner: items.map(\.inner), dest: dir.path), "Opening “\(items[0].name)”") { s in
      done(s.created.map { URL(fileURLWithPath: $0) })
    }
  }

  func compress(_ urls: [URL], then select: @escaping ([URL]) -> Void) {
    guard let first = urls.first else { return }
    let dir = first.deletingLastPathComponent()
    let zip = Engine.unique(dir.appendingPathComponent((urls.count == 1 ? first.lastPathComponent : "Archive") + ".zip"))
    let p = Process()
    // The same tool and format Finder's own Compress uses for one item; bsdtar handles several.
    p.executableURL = URL(fileURLWithPath: urls.count == 1 ? "/usr/bin/ditto" : "/usr/bin/bsdtar")
    p.currentDirectoryURL = dir
    p.arguments = urls.count == 1
      ? ["-c", "-k", "--sequesterRsrc", "--keepParent", first.path, zip.path]
      : ["-c", "--format", "zip", "-f", zip.path, "--"] + urls.map(\.lastPathComponent)
    p.terminationHandler = { p in
      DispatchQueue.main.async {
        if p.terminationStatus == 0 {
          self.registerCreated([zip], "Compress")
          select([zip])
        } else {
          try? FileManager.default.removeItem(at: zip)
          Self.report("The archive can’t be created.", [])
        }
      }
    }
    do { try p.run() } catch { Self.report("The archive can’t be created.", [error.localizedDescription]) }
  }

  // MARK: Downloads rules

  func organize(_ all: [PlannedMove]) {
    // Only the system call may put things in the Trash.
    let trashed = all.filter { $0.destination.contains("/.Trash/") }
    if !trashed.isEmpty { trash(trashed.map { URL(fileURLWithPath: $0.source) }) }
    let planned = all.filter { !$0.destination.contains("/.Trash/") }
    if planned.isEmpty { return }
    for dir in Set(planned.map { ($0.destination as NSString).deletingLastPathComponent }) {
      try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }
    submit(Request(op: "move", pairs: planned.map { [$0.source, $0.destination] }, verify: Prefs.verifyCopies), "Organizing Downloads") { s in
      let moved = s.moved.map { (URL(fileURLWithPath: $0[0]), URL(fileURLWithPath: $0[1])) }
      if !moved.isEmpty { self.registerMove(moved, "Organize Downloads") }
    }
  }

  // MARK: Undo

  /// Undo moves the second of each pair back to the first; doing that registers the redo.
  private func registerMove(_ pairs: [(URL, URL)], _ name: String) {
    undo.registerUndo(withTarget: self) { ops in
      let trashing = pairs.allSatisfy { Trash.contains($0.0.path) }
      if trashing {
        ops.registerMove(Self.trashNow(pairs.map(\.1)).0, name)
      } else {
        ops.registerMove(pairs.map { ($1, $0) }, name)
        ops.putBack(pairs)
      }
    }
    undo.setActionName(name)
  }

  private func putBack(_ pairs: [(URL, URL)]) {
    if pairs.isEmpty { return }
    submit(Request(op: "move", pairs: pairs.map { [$1.path, $0.path] }, verify: false), "Putting back \(Format.count(pairs.count))") { _ in }
  }

  func registerCreated(_ urls: [URL], _ name: String) {
    undo.registerUndo(withTarget: self) { ops in
      let (moved, failed) = Self.trashNow(urls.filter(Self.exists))
      if !moved.isEmpty { ops.registerMove(moved, name) }
      if let first = failed.first { Self.report("The item can’t be moved to the Trash.", [first.1.localizedDescription]) }
    }
    undo.setActionName(name)
  }

  // MARK: Jobs

  private func submit(_ request: Request, _ title: String, done: @escaping (JobStatus) -> Void) {
    let id = rf_job_submit(Engine.json(request))
    guard id != 0 else { return Self.report("The operation can’t be started.", []) }
    jobs.append(Job(id: id, title: title, done: done))
    if timer == nil {
      let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.poll() }
      RunLoop.main.add(t, forMode: .common)
      timer = t
    }
  }

  private func poll() {
    var finished: [(Job, JobStatus)] = []
    for i in jobs.indices {
      guard let s = Engine.decode(JobStatus.self, rf_job_status(jobs[i].id)) else { continue }
      jobs[i].status = s
      if s.isFinished { finished.append((jobs[i], s)) }
    }
    jobs.removeAll { j in finished.contains { $0.0.id == j.id } }
    if jobs.isEmpty {
      timer?.invalidate()
      timer = nil
    }
    JobsPanel.shared.update()
    for (job, status) in finished {
      rf_job_forget(job.id)
      job.done(status)
      if status.state == .failed { Self.report("Some items could not be processed.", status.errors) }
    }
  }

  static func report(_ message: String, _ details: [String]) {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = message
    alert.informativeText = details.prefix(5).joined(separator: "\n") + (details.count > 5 ? "\n… and \(details.count - 5) more" : "")
    alert.runModal()
  }

  static func confirm(_ message: String, _ info: String, _ action: String) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    (alert.messageText, alert.informativeText) = (message, info)
    alert.addButton(withTitle: action).hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
  }
}

extension Request {
  fileprivate init(op: String, pairs: [[String]]? = nil, paths: [String]? = nil) {
    self.init(op: op, pairs: pairs, verify: nil, archive: nil, inner: nil, dest: nil, paths: paths)
  }
}
