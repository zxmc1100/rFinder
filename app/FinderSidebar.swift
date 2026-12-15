import AppKit

/// What Finder shows in its own sidebar, in its order. Reading it needs no permission.
/// shortcut: Apple deprecated this interface without a replacement; if it ever answers nothing, rFinder's own defaults are used.
enum FinderSidebar {
  struct Entry {
    let name: String
    let url: URL
    /// The extension of the cloud service this folder belongs to.
    let provider: String?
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
      let provider = LSSharedFileListItemCopyProperty(item, "com.apple.finder.kLSSharedFileListItemBundleID" as CFString)?.takeRetainedValue() as? String
      return Entry(name: LSSharedFileListItemCopyDisplayName(item).takeRetainedValue() as String, url: url, provider: provider.map { String($0.prefix { $0 != "/" }) })
    }
  }

  /// The logo a cloud service gives Finder for the sidebar. An extension's identifier starts with that of the app it sits in.
  static func logo(_ provider: String) -> NSImage? {
    let owner = provider.split(separator: ".").dropLast().joined(separator: ".")
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: owner),
      let parts = try? FileManager.default.contentsOfDirectory(at: app.appendingPathComponent("Contents/PlugIns"), includingPropertiesForKeys: nil),
      let part = parts.lazy.compactMap(Bundle.init(url:)).first(where: { $0.bundleIdentifier == provider }),
      let icons = part.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any],
      let name = (icons["CFBundlePrimaryIcon"] as? [String: Any])?["CFBundleSymbolName"] as? String
    else { return nil }
    let image = part.image(forResource: name)
    image?.isTemplate = true
    return image
  }

  /// Finder marks Desktop and Documents with a cloud while iCloud Drive keeps them.
  static func isInCloud(_ path: String) -> Bool {
    ["Desktop", "Documents"].contains { name in
      path == NSHomeDirectory() + "/" + name && CFPreferencesGetAppBooleanValue("FXICloudDrive\(name)" as CFString, "com.apple.finder" as CFString, nil)
    }
  }
}
