import AppKit
import RFEngine
import UniformTypeIdentifiers

struct EngineError: Error, Decodable {
  var code: Int32 = 0
  var message: String
  var needsAccess: Bool { (code == EPERM || code == EACCES) && !Access.full }
}

/// Calls into the Rust engine (engine/src/ffi.rs).
enum Engine {
  static func take(_ p: UnsafeMutablePointer<CChar>?) -> Data? {
    guard let p else { return nil }
    defer { rf_string_free(p) }
    return Data(bytes: p, count: strlen(p))
  }

  static func decode<T: Decodable>(_ type: T.Type, _ p: UnsafeMutablePointer<CChar>?) -> T? {
    take(p).flatMap { try? JSONDecoder().decode(type, from: $0) }
  }

  static func json(_ v: some Encodable) -> String {
    (try? JSONEncoder().encode(v)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
  }

  private struct Answer<T: Decodable>: Decodable {
    var ok: T?
    var error: String?
  }

  static func answer<T: Decodable>(_ type: T.Type, _ p: UnsafeMutablePointer<CChar>?) -> Result<T?, EngineError> {
    guard let a = decode(Answer<T>.self, p) else { return .failure(EngineError(message: "The engine gave no answer.")) }
    if let e = a.error { return .failure(EngineError(message: e)) }
    return .success(a.ok)
  }

  /// `url` itself, or "name 2", "name 3", … when something is already there.
  static func unique(_ url: URL) -> URL {
    take(rf_unique(url.path)).map { URL(fileURLWithPath: String(decoding: $0, as: UTF8.self)) } ?? url
  }
}

enum Place: Hashable {
  case folder(URL)
  case archive(URL, inner: String)
  case search(String, scope: URL)
  case tag(String)
  case recents

  /// The folder new files go into, if this place has one.
  var folder: URL? {
    if case .folder(let u) = self { u } else { nil }
  }

  var title: String {
    switch self {
    case .folder(let u): FileManager.default.displayName(atPath: u.path)
    case .archive(let u, let inner): inner.isEmpty ? u.lastPathComponent : (inner as NSString).lastPathComponent
    case .search(let q, _): "Searching “\(q)”"
    case .tag(let t): t
    case .recents: "Recents"
    }
  }

  /// On-disk path, with an archive treated as a folder.
  var path: String? {
    switch self {
    case .folder(let u): u.path
    case .archive(let u, let inner): inner.isEmpty ? u.path : u.path + "/" + inner
    default: nil
    }
  }

  var parent: Place? {
    switch self {
    case .folder(let u): u.path == "/" ? nil : .folder(u.deletingLastPathComponent())
    case .archive(let u, ""): .folder(u.deletingLastPathComponent())
    case .archive(let u, let inner): .archive(u, inner: (inner as NSString).deletingLastPathComponent)
    default: nil
    }
  }
}

struct Item: Equatable {
  let id: UInt32
  let kindSlot: Int
  let name: String
  let folder: String
  let kind: UInt8
  let flags: UInt8
  let size: UInt64
  let modified, created, added: Int64
  let label: UInt8
  /// Set for things inside an archive; they have no file of their own until extracted.
  let archive: URL?

  var path: String { folder == "/" ? "/" + name : folder + "/" + name }
  var url: URL { URL(fileURLWithPath: path, isDirectory: kind == 1) }
  var ext: String { (name as NSString).pathExtension.lowercased() }
  var inner: String { archive.map { String(path.dropFirst($0.path.count + 1)) } ?? "" }

  var isDirectory: Bool { kind == 1 }
  var isAlias: Bool { kind == 2 || flags & 2 != 0 }
  var isHidden: Bool { flags & 1 != 0 }
  var hasCustomIcon: Bool { flags & 4 != 0 }
  var isCloudOnly: Bool { flags & 8 != 0 }
  var isPackage: Bool { isDirectory && archive == nil && (flags & 16 != 0 || Kinds.isPackage(ext)) }
  var isFolder: Bool { isDirectory && !isPackage }
  var isArchive: Bool { kind == 0 && archive == nil && Kinds.archives.contains(ext) }
  var knownSize: UInt64? { size == .max ? nil : size }

  /// What Finder would show: ":" on disk is "/" on screen, and hidden extensions stay hidden.
  var displayName: String {
    let shown = name.replacingOccurrences(of: ":", with: "/")
    let hide = ext == "app" || (flags & 32 != 0 && !Prefs.showExtensions)
    return hide && !ext.isEmpty ? (shown as NSString).deletingPathExtension : shown
  }

  /// Where opening this item leads inside the window; nil means another app opens it.
  var destination: Place? {
    if let archive { return isDirectory ? .archive(archive, inner: inner) : nil }
    if isFolder { return .folder(url) }
    if isArchive { return .archive(url, inner: "") }
    guard isAlias, let target = resolved, let v = try? target.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
      v.isDirectory == true, v.isPackage != true
    else { return nil }
    return .folder(target)
  }

  var resolved: URL? {
    kind == 2 ? url.resolvingSymlinksInPath() : try? URL(resolvingAliasFileAt: url, options: .withoutUI)
  }
}

enum Kinds {
  static let archives: Set<String> = [
    "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "tbz", "xz", "txz", "zst", "cbz", "cbr", "iso", "cpio", "xar",
  ]
  private static var packages: [String: Bool] = [:]
  private static var names: [String: String] = [:]
  private static let lock = NSLock()

  static func isPackage(_ ext: String) -> Bool {
    if ext.isEmpty { return false }
    return lock.withLock {
      if let known = packages[ext] { return known }
      let type = UTType(filenameExtension: ext, conformingTo: .directory)
      let answer = type.map { $0.conforms(to: .package) || $0.conforms(to: .bundle) } ?? false
      packages[ext] = answer
      return answer
    }
  }

  /// Finder's Kind column. The text is the same for every file with that extension.
  static func name(_ item: Item) -> String {
    if item.isAlias { return "Alias" }
    if item.isFolder { return "Folder" }
    let key = (item.isDirectory ? "/" : "") + item.ext
    if let known = lock.withLock({ names[key] }) { return known }
    var text = item.archive == nil ? try? item.url.resourceValues(forKeys: [.localizedTypeDescriptionKey]).localizedTypeDescription : nil
    if text == nil { text = UTType(filenameExtension: item.ext)?.localizedDescription }
    let name = text ?? (item.ext.isEmpty ? "Document" : item.ext.uppercased() + " file")
    lock.withLock { names[key] = name }
    return name
  }
}

enum SortKey: UInt8, Codable, CaseIterable {
  case name, modified, size, kind, created, added
  var title: String { ["Name", "Date Modified", "Size", "Kind", "Date Created", "Date Added"][Int(rawValue)] }
  /// Finder starts dates and sizes with the newest and biggest.
  var startsAscending: Bool { self == .name || self == .kind }
}

enum GroupKey: UInt8, Codable, CaseIterable {
  case none, kind, modified, size
  var title: String { ["None", "Kind", "Date Modified", "Size"][Int(rawValue)] }
}

struct Arrangement: Codable, Equatable {
  var sort = SortKey.name
  var ascending = true
  var group = GroupKey.none
}

/// A folder's contents, owned by Rust. Entries become Swift values only when a row is drawn.
final class Listing: @unchecked Sendable {
  struct Section {
    let title: String
    let start: Int
  }

  let handle: OpaquePointer
  let archive: URL?
  private(set) var count = 0
  private(set) var sections: [Section] = []

  private init(_ handle: OpaquePointer, archive: URL? = nil) {
    self.handle = handle
    self.archive = archive
  }

  deinit { rf_listing_free(handle) }

  /// Blocking; call it off the main thread.
  static func read(_ place: Place) -> Result<Listing, EngineError> {
    var error: UnsafeMutablePointer<CChar>?
    let handle: OpaquePointer?
    var archive: URL?
    switch place {
    case .folder(let u):
      let own = rf_list(u.path, &error)
      let elsewhere = own != nil && u.path == Trash.home ? Trash.items(Trash.others) : []
      if elsewhere.isEmpty {
        handle = own
      } else {
        rf_listing_free(own)
        handle = rf_list_paths(Engine.json(Trash.items([u.path]) + elsewhere))
      }
    case .archive(let u, let inner):
      archive = u
      handle = rf_list_archive(u.path, inner, &error)
    case .search(let q, let scope): handle = rf_list_search(q, scope.path, 5000)
    case .tag(let tag):
      let name = tag.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
      handle = rf_list_paths(Engine.json(spotlight("kMDItemUserTags == \"\(name)\"")))
    case .recents:
      let query = "kMDItemLastUsedDate > $time.now(-2592000) && kMDItemContentTypeTree != public.folder && kMDItemContentTypeTree != com.apple.application"
      handle = rf_list_paths(Engine.json(spotlight(query)))
    }
    if let handle { return .success(Listing(handle, archive: archive)) }
    return .failure(Engine.decode(EngineError.self, error) ?? EngineError(message: "The folder can’t be opened."))
  }

  static func spotlight(_ query: String) -> [String] {
    let p = Process()
    let out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
    p.arguments = ["-0", "-onlyin", NSHomeDirectory(), query]
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return [] }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
  }

  private func raw(_ i: Int) -> RfEntry? {
    var e = RfEntry()
    return rf_listing_get(handle, UInt32(i), &e) ? e : nil
  }

  subscript(i: Int) -> Item? {
    guard i >= 0, let e = raw(i) else { return nil }
    func text(_ p: UnsafePointer<UInt8>?, _ n: UInt32) -> String {
      String(decoding: UnsafeBufferPointer(start: p, count: Int(n)), as: UTF8.self)
    }
    return Item(
      id: e.id, kindSlot: Int(e.kind_slot), name: text(e.name, e.name_len), folder: text(e.parent, e.parent_len),
      kind: e.kind, flags: e.flags, size: e.size, modified: e.modified, created: e.created, added: e.added,
      label: e.label, archive: archive)
  }

  /// The folders among the visible entries. Skips building the rest, which matters with 100,000 files.
  var folders: [Item] { (0..<count).compactMap { raw($0)?.kind == 1 ? self[$0] : nil } }

  /// Everything, hidden files included, in name order.
  func arrangeAll() { count = Int(rf_listing_arrange(handle, [RfView(show_hidden: true)])) }

  func setSize(_ size: UInt64, id: UInt32) { rf_listing_set_size(handle, id, size) }

  func arrange(_ a: Arrangement) {
    var view = RfView()
    view.sort = a.sort.rawValue
    view.ascending = a.ascending
    view.folders_first = Prefs.foldersFirst
    view.show_hidden = Prefs.showHidden
    view.group = a.group.rawValue
    let ranks = a.sort == .kind || a.group == .kind ? kindRanks() : []
    let dates = Self.dateGroups()
    let bounds = a.group == .modified ? dates.map(\.0) : Self.sizeGroups.map(\.0)
    ranks.withUnsafeBufferPointer { r in
      bounds.withUnsafeBufferPointer { b in
        (view.kind_ranks, view.kind_ranks_len) = (r.baseAddress, UInt32(r.count))
        (view.bounds, view.bounds_len) = (b.baseAddress, UInt32(b.count))
        count = Int(rf_listing_arrange(handle, &view))
      }
    }
    sections = (Engine.decode([[Int]].self, rf_listing_sections(handle)) ?? []).map { s in
      let title =
        switch a.group {
        case .none: ""
        case .kind: self[s[1]].map(Kinds.name) ?? ""
        case .modified: s[0] < dates.count ? dates[s[0]].1 : "Earlier"
        case .size: s[0] < Self.sizeGroups.count ? Self.sizeGroups[s[0]].1 : "Folders"
        }
      return Section(title: title, start: s[1])
    }
  }

  private static let sizeGroups: [(Int64, String)] = [
    (10_000_000_000, "10 GB or More"), (1_000_000_000, "1 GB to 10 GB"), (100_000_000, "100 MB to 1 GB"),
    (1_000_000, "1 MB to 100 MB"), (1_000, "1 KB to 1 MB"), (0, "Under 1 KB"),
  ]

  private static func dateGroups() -> [(Int64, String)] {
    let cal = Calendar.current
    let today = cal.startOfDay(for: .now)
    var out = [(0, "Today"), (-1, "Yesterday"), (-7, "Previous 7 Days"), (-30, "Previous 30 Days")].map {
      (cal.date(byAdding: .day, value: $0.0, to: today)!, $0.1)
    }
    let year = cal.component(.year, from: today)
    for y in stride(from: year, through: year - 30, by: -1) {
      let start = cal.date(from: DateComponents(year: y))!
      if start < out.last!.0 { out.append((start, String(y))) }
    }
    return out.map { (Int64($0.0.timeIntervalSince1970), $0.1) }
  }

  private func kindRanks() -> [UInt32] {
    var first: [Int: Int] = [:]
    var total = Int(rf_listing_arrange(handle, [RfView(show_hidden: true)]))
    while total > 0 {
      total -= 1
      if let e = raw(total) { first[Int(e.kind_slot)] = total }
    }
    let names = first.compactMapValues { self[$0].map(Kinds.name) }
    let sorted = Set(names.values).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    let rank = Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($1, UInt32($0)) })
    var ranks = [UInt32](repeating: 0, count: (first.keys.max() ?? -1) + 1)
    for (slot, name) in names { ranks[slot] = rank[name]! }
    return ranks
  }
}

extension RfView {
  fileprivate init(show_hidden: Bool) {
    self.init()
    self.show_hidden = show_hidden
  }
}

/// Settings shared by every window.
enum Prefs {
  static let changed = Notification.Name("rfinder.prefs")
  private static let d = UserDefaults.standard

  private static func set(_ value: Any, _ key: String) {
    d.set(value, forKey: key)
    NotificationCenter.default.post(name: changed, object: key)
  }

  static var showHidden: Bool { get { d.bool(forKey: "showHidden") } set { set(newValue, "showHidden") } }
  static var foldersFirst: Bool { get { d.bool(forKey: "foldersFirst") } set { set(newValue, "foldersFirst") } }
  static var showExtensions: Bool { get { d.bool(forKey: "showExtensions") } set { set(newValue, "showExtensions") } }
  static var folderSizes: Bool { get { d.bool(forKey: "folderSizes") } set { set(newValue, "folderSizes") } }
  static var verifyCopies: Bool { get { d.bool(forKey: "verifyCopies") } set { set(newValue, "verifyCopies") } }
  static var pathBar: Bool { get { d.bool(forKey: "pathBar") } set { set(newValue, "pathBar") } }
  static var statusBar: Bool { get { d.bool(forKey: "statusBar") } set { set(newValue, "statusBar") } }
  static var iconSize: Double {
    get { d.object(forKey: "iconSize") as? Double ?? 64 }
    set { set(newValue, "iconSize") }
  }
  static var viewMode: Int { get { d.integer(forKey: "viewMode") } set { d.set(newValue, forKey: "viewMode") } }
  static var arrangement: Arrangement {
    get { d.data(forKey: "arrangement").flatMap { try? JSONDecoder().decode(Arrangement.self, from: $0) } ?? Arrangement() }
    set { d.set(try? JSONEncoder().encode(newValue), forKey: "arrangement") }
  }
  static var favorites: [String] {
    get {
      d.stringArray(forKey: "favorites")
        ?? ["/Applications"] + ["Desktop", "Documents", "Downloads"].map { NSHomeDirectory() + "/" + $0 } + [NSHomeDirectory()]
    }
    set { set(newValue, "favorites") }
  }
}

enum Format {
  static let date: DateFormatter = {
    let f = DateFormatter()
    (f.dateStyle, f.timeStyle, f.doesRelativeDateFormatting) = (.medium, .short, true)
    return f
  }()

  static func date(_ seconds: Int64) -> String {
    seconds <= 0 ? "--" : date.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
  }

  static func size(_ bytes: UInt64?) -> String {
    bytes.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? "--"
  }

  static func count(_ n: Int, _ noun: String = "item") -> String {
    "\(n.formatted()) \(noun)\(n == 1 ? "" : "s")"
  }
}
