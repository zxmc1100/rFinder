import AppKit

/// What Finder shows in its own sidebar, in its order. Reading it needs no permission.
/// shortcut: Apple deprecated this interface without a replacement; if it ever answers nothing, rFinder's own defaults are used.
enum FinderSidebar {
  struct Entry {
    let name: String
    let url: URL
  }

  static func favorites() -> [String] {
    read(kLSSharedFileListFavoriteItems).filter { $0.url.isFileURL && $0.url.hasDirectoryPath }.map(\.url.path)
  }

  static func locations() -> [Entry] { read(kLSSharedFileListFavoriteVolumes) }

  private static func read(_ list: Unmanaged<CFString>) -> [Entry] {
    guard let list = LSSharedFileListCreate(nil, list.takeUnretainedValue(), nil)?.takeRetainedValue(),
      let items = LSSharedFileListCopySnapshot(list, nil)?.takeRetainedValue() as? [LSSharedFileListItem]
    else { return [] }
    let quietly = UInt32(kLSSharedFileListNoUserInteraction | kLSSharedFileListDoNotMountVolumes)
    return items.compactMap { item in
      guard let url = LSSharedFileListItemCopyResolvedURL(item, quietly, nil)?.takeRetainedValue() as URL? else { return nil }
      return Entry(name: LSSharedFileListItemCopyDisplayName(item).takeRetainedValue() as String, url: url)
    }
  }
}
