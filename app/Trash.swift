import Foundation
import RFEngine

/// What looks like one Trash is a folder on every disk, plus iCloud's.
enum Trash {
  static let home = NSHomeDirectory() + "/.Trash"

  /// shortcut: leaves out the Trash of OneDrive, Google Drive and so on, because reading OneDrive's hangs while it
  /// isn't running. Needs a read with a time limit once someone misses them.
  static var others: [String] {
    let disks = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey], options: .skipHiddenVolumes) ?? []
    return [NSHomeDirectory() + "/Library/Mobile Documents/.Trash"]
      + disks.filter { $0.path != "/" && (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true }
      .map { "\($0.path)/.Trashes/\(getuid())" }
  }

  static func items(_ folders: [String]) -> [String] {
    folders.flatMap { dir in
      ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0 != ".DS_Store" }.map { dir + "/" + $0 }
    }
  }

  static func isRoot(_ path: String) -> Bool { path.hasSuffix("/.Trash") || path.hasSuffix("/.Trashes/\(getuid())") }

  /// True for a Trash and for everything in it.
  static func contains(_ path: String) -> Bool { path.split(separator: "/").contains { $0 == ".Trash" || $0 == ".Trashes" } }

  /// Where items were before, for those macOS noted it and whose folder still exists.
  static func origins(_ urls: [URL]) -> [URL: URL] {
    var found: [URL: URL] = [:]
    for (dir, urls) in Dictionary(grouping: urls, by: { $0.deletingLastPathComponent() }) {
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
}
