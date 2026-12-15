import FileProvider
import Foundation
import RFEngine

/// What looks like one Trash is a folder on every disk and in every cloud service.
enum Trash {
  static let home = NSHomeDirectory() + "/.Trash"

  static let services = NSHomeDirectory() + "/Library/CloudStorage"
  private static let iCloud = NSHomeDirectory() + "/Library/Mobile Documents"

  private static var disks: [String] {
    let disks = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey], options: .skipHiddenVolumes) ?? []
    return disks.filter { $0.path != "/" && (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true }
      .map { "\($0.path)/.Trashes/\(getuid())" }
  }

  /// What to watch for changes. Looking at a service's own Trash can hang, watching the folder above it can't.
  static var watched: [String] { [iCloud + "/.Trash", services] + disks }

  static func items(_ folder: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0 != ".DS_Store" }.map { folder + "/" + $0 }
  }

  /// Everything outside ~/.Trash.
  static func elsewhere() -> [String] { ([iCloud + "/.Trash"] + disks).flatMap(items) + inServices() }

  private static let lock = NSLock()
  private static var unanswered: Set<String> = []
  private static var answers: [String: [String]] = [:]

  /// A service that isn't running, like OneDrive after signing out, may never answer. Each gets a moment, and one that
  /// still owes an answer isn't asked again: its last one counts, and this waits at most once.
  private static func inServices() -> [String] {
    let group = DispatchGroup()
    for name in (try? FileManager.default.contentsOfDirectory(atPath: services)) ?? [] where !name.hasPrefix(".") {
      let folder = "\(services)/\(name)/.Trash"
      guard lock.withLock({ unanswered.insert(folder).inserted }) else { continue }
      group.enter()
      Thread.detachNewThread {
        let items = items(folder)
        lock.withLock {
          unanswered.remove(folder)
          answers[folder] = items
        }
        group.leave()
      }
    }
    _ = group.wait(timeout: .now() + 0.5)
    return lock.withLock { answers.values.flatMap { $0 } }
  }

  static func isRoot(_ path: String) -> Bool { path.hasSuffix("/.Trash") || path.hasSuffix("/.Trashes/\(getuid())") }

  /// True for a Trash and for everything in it.
  static func contains(_ path: String) -> Bool { path.split(separator: "/").contains { $0 == ".Trash" || $0 == ".Trashes" } }

  /// Where items were before, for those macOS noted it and whose folder still exists. Blocks for up to 5 seconds.
  static func origins(_ urls: [URL]) -> [URL: URL] {
    var found: [URL: URL] = [:]
    for (dir, urls) in Dictionary(grouping: urls, by: { $0.deletingLastPathComponent() }) {
      if dir.path == iCloud + "/.Trash" || dir.path.hasPrefix(services + "/") {
        found.merge(cloudOrigins(urls, in: dir.deletingLastPathComponent())) { a, _ in a }
        continue
      }
      guard case .success(let places?) = Engine.answer([String: String].self, rf_trash_origins(dir.path + "/.DS_Store")) else { continue }
      // ~/.Trash counts from the startup disk, /Volumes/Disk/.Trashes/501 from its own disk.
      let root = dir.lastPathComponent == ".Trash" ? "/" : dir.deletingLastPathComponent().deletingLastPathComponent().path + "/"
      for url in urls {
        guard let place = places[url.lastPathComponent] else { continue }
        let to = URL(fileURLWithPath: root + place)
        let folder = to.deletingLastPathComponent()
        // A link on someone else's disk must not lead the item out of that disk.
        guard (folder.resolvingSymlinksInPath().path + "/").hasPrefix(root), FileManager.default.fileExists(atPath: folder.path) else { continue }
        found[url] = to
      }
    }
    return found
  }

  // MARK: Cloud services

  /// Cloud services note the ID of the folder an item was in. macOS tells any app the ID of a folder but not the folder
  /// of an ID, so this goes through the folders until it finds them.
  /// shortcut: gives up after 5 s, about 3000 folders, and then the user is asked. Keep an index if that happens to people.
  private static func cloudOrigins(_ urls: [URL], in service: URL) -> [URL: URL] {
    let deadline = Date() + 5
    var wanted: [String: [URL]] = [:]
    for url in urls { note(url).map { wanted[$0, default: []].append(url) } }
    var found: [URL: URL] = [:]
    func check(_ folder: URL) {
      guard let id = identifier(folder), let items = wanted.removeValue(forKey: id) else { return }
      for url in items { found[url] = folder.appendingPathComponent(url.lastPathComponent) }
    }
    var roots = [service]
    if service.path == iCloud {
      // Desktop and Documents may or may not be in iCloud; only then they have an ID.
      let home = URL(fileURLWithPath: NSHomeDirectory())
      roots = ["Desktop", "Documents"].map { home.appendingPathComponent($0) }.filter { identifier($0) != nil }
      let drive = "com~apple~CloudDocs"
      let apps = ((try? FileManager.default.contentsOfDirectory(atPath: iCloud)) ?? []).filter { !$0.hasPrefix(".") && $0 != drive }
      roots += ([drive] + apps).map { service.appendingPathComponent($0) }
    }
    for root in roots where !wanted.isEmpty {
      check(root)
      let below = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
      while !wanted.isEmpty, Date() < deadline, let url = below?.nextObject() as? URL {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
        check(url)
        // Looking into a folder that is only in the cloud would download it.
        if info.st_flags & UInt32(SF_DATALESS) != 0 { below?.skipDescendants() }
      }
    }
    return found
  }

  private static func note(_ url: URL) -> String? {
    var bytes = [UInt8](repeating: 0, count: 512)
    let n = getxattr(url.path, "com.apple.fileprovider.trash-put-back#PN", &bytes, bytes.count, 0, XATTR_NOFOLLOW)
    return n > 0 ? String(decoding: bytes[..<n], as: UTF8.self) : nil
  }

  private static func identifier(_ folder: URL) -> String? {
    let answered = DispatchSemaphore(value: 0)
    var id: String?
    NSFileProviderManager.getIdentifierForUserVisibleFile(at: folder) { found, _, _ in
      id = found?.rawValue
      answered.signal()
    }
    return answered.wait(timeout: .now() + 1) == .success ? id : nil
  }
}
