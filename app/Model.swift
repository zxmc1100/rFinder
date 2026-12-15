import AppKit
import RFEngine

/// FSEvents for a folder and everything below it. Calls back on `queue` with the changed folders.
final class Watcher {
  private var stream: FSEventStreamRef?
  private let handler: ([String], _ rescan: Bool) -> Void

  init(_ paths: [String], latency: Double, queue: DispatchQueue = .main, _ handler: @escaping ([String], Bool) -> Void) {
    self.handler = handler
    var context = FSEventStreamContext()
    context.info = Unmanaged.passUnretained(self).toOpaque()
    let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
      let me = Unmanaged<Watcher>.fromOpaque(info!).takeUnretainedValue()
      let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
      let lost = (0..<count).contains { Int(flags[$0]) & kFSEventStreamEventFlagMustScanSubDirs != 0 }
      me.handler(paths.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }, lost)
    }
    let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
    stream = FSEventStreamCreate(
      nil, callback, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
      FSEventStreamCreateFlags(flags))
    if let stream {
      FSEventStreamSetDispatchQueue(stream, queue)
      FSEventStreamStart(stream)
    }
  }

  deinit {
    if let stream {
      FSEventStreamStop(stream)
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
    }
  }
}

/// A flag Rust polls to give up on a long walk.
private final class StopFlag: @unchecked Sendable {
  let pointer = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
  init() { pointer.initialize(to: false) }
  deinit { pointer.deallocate() }
}

/// One open folder: loads off the main thread and stays current.
final class FolderModel {
  private(set) var place: Place
  private(set) var listing: Listing?
  private(set) var error: EngineError?
  private(set) var isLoading = false
  /// Folders opened with a disclosure triangle in list view, by path.
  private(set) var expanded: [String: Listing] = [:]
  var arrangement: Arrangement { didSet { if arrangement != oldValue { rearrange() } } }
  /// True when the place itself changed rather than its contents.
  var onChange: ((Bool) -> Void)?

  private var generation = 0
  private var dirty = false
  private var watcher: Watcher?
  private var stop = StopFlag()
  private static let sizeQueue: OperationQueue = {
    let q = OperationQueue()
    (q.maxConcurrentOperationCount, q.qualityOfService) = (3, .utility)
    return q
  }()
  private struct FolderSize {
    let modified: Int64
    let size: UInt64
    /// Not measured again before this, so that a folder something keeps writing to can't keep the disk busy.
    let ready: Date
    var stale = false
  }
  private static var sizes: [String: FolderSize] = [:]
  private var measuring: Set<String> = []
  private var changedMeanwhile: Set<String> = []

  init(_ place: Place, _ arrangement: Arrangement) {
    (self.place, self.arrangement) = (place, arrangement)
  }

  deinit { stop.pointer.pointee = true }

  func go(_ place: Place) {
    let old = self.place
    self.place = place
    (expanded, measuring, changedMeanwhile) = ([:], [], [])
    stop.pointer.pointee = true
    stop = StopFlag()
    if place != old || watcher == nil { watch() }
    load(fresh: true)
  }

  func reload() { load(fresh: false) }

  private func load(fresh: Bool) {
    // A folder being filled changes constantly: finish this read, then do one more.
    if isLoading && !fresh {
      dirty = true
      return
    }
    generation += 1
    isLoading = true
    let (g, place, arrangement) = (generation, place, arrangement)
    if fresh {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
        guard let self, g == self.generation, self.isLoading else { return }
        self.listing = nil
        self.error = nil
        self.onChange?(true)
      }
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Listing.read(place)
      if case .success(let l) = result { l.arrange(arrangement) }
      DispatchQueue.main.async {
        guard let self, g == self.generation else { return }
        self.isLoading = false
        switch result {
        case .success(let l): (self.listing, self.error) = (l, nil)
        case .failure(let e): (self.listing, self.error) = (nil, e)
        }
        if arrangement != self.arrangement { self.listing?.arrange(self.arrangement) }
        self.applySizes(visiting: fresh)
        self.onChange?(fresh)
        if self.dirty {
          self.dirty = false
          self.load(fresh: false)
        }
      }
    }
  }

  func rearrange() {
    listing?.arrange(arrangement)
    expanded.values.forEach { $0.arrange(arrangement) }
    applySizes()
    onChange?(false)
  }

  func expand(_ item: Item, _ done: @escaping () -> Void) {
    guard let target = item.destination else { return }
    let arrangement = arrangement
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard case .success(let l) = Listing.read(target) else { return }
      l.arrange(arrangement)
      DispatchQueue.main.async {
        self?.expanded[item.path] = l
        self?.applySizes()
        done()
      }
    }
  }

  func collapse(_ item: Item) {
    expanded = expanded.filter { $0.key != item.path && !$0.key.hasPrefix(item.path + "/") }
  }

  private func watch() {
    watcher = nil
    let root: URL
    switch place {
    case .folder(let u): root = u
    case .archive(let u, _): root = u.deletingLastPathComponent()
    default: return
    }
    // FSEvents reports real paths, while the folder may have been reached through a link.
    let real = root.path.withCString { realpath($0, nil) }.map { p in defer { free(p) }; return String(cString: p) } ?? root.path
    let isTrash = root.path == Trash.home
    watcher = Watcher([real] + (isTrash ? Trash.watched : []), latency: 0.2) { [weak self] paths, rescan in
      guard let self else { return }
      self.sizesChanged(below: paths.map { real == root.path ? $0 : root.path + $0.dropFirst(real.count) })
      if rescan || paths.contains(where: { $0 == real || isTrash && Trash.isRoot($0) }) { self.reload() }
      for (path, _) in self.expanded where real == root.path && paths.contains(path) {
        let gone = !FileManager.default.fileExists(atPath: path)
        if gone { self.expanded[path] = nil } else { self.refreshExpanded(path) }
      }
    }
  }

  private func refreshExpanded(_ path: String) {
    let arrangement = arrangement
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard case .success(let l) = Listing.read(.folder(URL(fileURLWithPath: path))) else { return }
      l.arrange(arrangement)
      DispatchQueue.main.async {
        guard let self, self.expanded[path] != nil else { return }
        self.expanded[path] = l
        self.applySizes()
        self.onChange?(false)
      }
    }
  }

  /// "Calculate All Sizes": known sizes right away, the rest as they come in.
  /// Nothing watches a folder while it isn't shown, so `visiting` it measures again behind the old numbers.
  /// True when a number shown has changed.
  @discardableResult private func applySizes(visiting: Bool = false) -> Bool {
    guard Prefs.folderSizes, let listing, case .folder = place else { return false }
    let now = Date()
    var (news, next) = (false, Date.distantFuture)
    for l in [listing] + expanded.values {
      for item in l.folders where !item.isCloudOnly && Access.mayMeasure(item.path) {
        if let known = Self.sizes[item.path] {
          if known.size != item.size {
            l.setSize(known.size, id: item.id)
            news = true
          }
          if visiting { Self.sizes[item.path]?.stale = true }
          if !visiting && !known.stale && known.modified == item.modified { continue }
          if known.ready > now {
            next = min(next, known.ready)
            continue
          }
        }
        measure(item)
      }
    }
    if next < .distantFuture { updateSizes(after: next.timeIntervalSince(now)) }
    if news && (arrangement.sort == .size || arrangement.group == .size) {
      listing.arrange(arrangement)
      expanded.values.forEach { $0.arrange(arrangement) }
    }
    return news
  }

  private func measure(_ item: Item) {
    if !measuring.insert(item.path).inserted { return }
    let stop = stop
    Self.sizeQueue.addOperation { [weak self] in
      if stop.pointer.pointee || (try? item.url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false { return }
      let start = Date()
      let size = rf_tree_size(item.path, stop.pointer)
      if stop.pointer.pointee { return }
      let ready = Date() + max(5, -start.timeIntervalSinceNow * 10)
      DispatchQueue.main.async {
        guard let self, !stop.pointer.pointee else { return }
        self.measuring.remove(item.path)
        Self.sizes[item.path] = FolderSize(modified: item.modified, size: size, ready: ready, stale: self.changedMeanwhile.remove(item.path) != nil)
        self.updateSizes(after: 0.2)
      }
    }
  }

  /// A change deep inside a folder changes the size of every folder above it.
  private func sizesChanged(below paths: [String]) {
    if !Prefs.folderSizes { return }
    var done: Set<String> = []
    for path in paths {
      var p = path
      while p.count > 1, done.insert(p).inserted {
        Self.sizes[p]?.stale = true
        if measuring.contains(p) { changedMeanwhile.insert(p) }
        p = (p as NSString).deletingLastPathComponent
      }
    }
    updateSizes(after: 1)
  }

  private var sizeUpdate = Date.distantFuture
  private func updateSizes(after delay: TimeInterval) {
    let at = Date() + delay
    if at >= sizeUpdate { return }
    sizeUpdate = at
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, self.sizeUpdate == at else { return }
      self.sizeUpdate = .distantFuture
      if self.applySizes() { self.onChange?(false) }
    }
  }
}

/// Keeps the engine's filename index in step with the disk.
enum SearchIndex {
  private(set) static var ready = false
  static let changed = Notification.Name("rfinder.index")
  private static let queue = DispatchQueue(label: "rfinder.index", qos: .utility)
  private static var watcher: Watcher?

  static func start() {
    let home = NSHomeDirectory()
    let cloud = home + "/Library/Mobile Documents/com~apple~CloudDocs"
    let roots = [home, "/Applications", "/System/Applications"] + (FileManager.default.fileExists(atPath: cloud) ? [cloud] : [])
    // Finder leaves the Library out of searches too.
    let skip = [home + "/Library"]
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(Bundle.main.bundleIdentifier!)
    let file = caches.appendingPathComponent("names.index").path
    let announce = {
      DispatchQueue.main.async {
        ready = true
        NotificationCenter.default.post(name: changed, object: nil)
      }
    }
    let build = {
      _ = rf_index_build(Engine.json(roots), Engine.json(skip))
      announce()
      _ = rf_index_save(file)
    }
    queue.async {
      try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
      // Last launch's names are searchable at once; the walk then brings them up to date.
      if rf_index_load(file) { announce() }
      build()
    }
    // Changes during the build wait on the same queue and are applied after it.
    watcher = Watcher(roots, latency: 1, queue: queue) { paths, rescan in
      if rescan { return build() }
      for p in Set(paths) where !p.hasPrefix(skip[0]) || p.hasPrefix(cloud) { rf_index_touch(p) }
    }
  }
}
