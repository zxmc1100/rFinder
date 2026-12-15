import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

extension NSColor {
  /// The one visual difference from Finder. Controls get it through the asset catalog's accent colour.
  static let rust = NSColor(srgbRed: 0xE8 / 255, green: 0x6A / 255, blue: 0x2C / 255, alpha: 1)
  static let selectedRust = NSColor(srgbRed: 0xBF / 255, green: 0x4A / 255, blue: 0x12 / 255, alpha: 1)
}

/// System icons, with every blue folder turned rust.
enum Icons {
  private static let cache = NSCache<NSString, NSImage>()

  static let folder = tinted(NSWorkspace.shared.icon(for: .folder))

  static func icon(_ item: Item) -> NSImage {
    if item.archive != nil {
      return item.isDirectory ? folder : byType(item.ext)
    }
    if item.isFolder && !item.hasCustomIcon {
      return standardFolder(item.path)
    }
    // Apps, aliases and custom icons differ per file; everything else depends on the extension alone.
    if item.isPackage || item.isAlias || item.hasCustomIcon || item.ext.isEmpty {
      return cached("\(item.path)|\(item.modified)") {
        let icon = NSWorkspace.shared.icon(forFile: item.path)
        return item.isAlias && item.destination != nil ? tinted(icon) : icon
      }
    }
    return byType(item.ext)
  }

  static func icon(path: String) -> NSImage {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue,
      !Kinds.isPackage((path as NSString).pathExtension.lowercased())
    else { return cached(path) { NSWorkspace.shared.icon(forFile: path) } }
    return path == "/" || (path as NSString).deletingLastPathComponent == "/Volumes"
      ? cached(path) { NSWorkspace.shared.icon(forFile: path) } : standardFolder(path)
  }

  /// The icon as a file of its own, for the clipboard.
  static func icns(_ item: Item) -> Data? {
    var box = NSRect(x: 0, y: 0, width: 256, height: 256)
    let data = NSMutableData()
    guard let image = icon(item).cgImage(forProposedRect: &box, context: nil, hints: nil),
      let out = CGImageDestinationCreateWithData(data, "com.apple.icns" as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(out, image, nil)
    return CGImageDestinationFinalize(out) ? data as Data : nil
  }

  private static func byType(_ ext: String) -> NSImage {
    cached("." + ext) { NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data) }
  }

  /// Home, Downloads, Applications… carry an emblem; it exists only for a few known paths.
  private static func standardFolder(_ path: String) -> NSImage {
    if path == Trash.home, let trash = NSImage(named: NSImage.trashEmptyName) { return trash }
    let parent = (path as NSString).deletingLastPathComponent
    guard parent == "/" || parent == "/Users" || parent == NSHomeDirectory() || path == "/Applications/Utilities" else { return folder }
    return cached(path) { tinted(NSWorkspace.shared.icon(forFile: path)) }
  }

  private static func cached(_ key: String, _ make: () -> NSImage) -> NSImage {
    if let hit = cache.object(forKey: key as NSString) { return hit }
    let image = make()
    cache.setObject(image, forKey: key as NSString)
    return image
  }

  /// Maps the folder's blue shading onto the same shading in rust. Greys and whites stay put.
  static func tinted(_ source: NSImage) -> NSImage {
    let out = NSImage(size: NSSize(width: 32, height: 32))
    for side in [16, 32, 64, 128, 256, 512, 1024] {
      guard
        let rep = NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
          isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32),
        let context = NSGraphicsContext(bitmapImageRep: rep), let px = rep.bitmapData
      else { continue }
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = context
      source.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
      NSGraphicsContext.restoreGraphicsState()
      for p in stride(from: 0, to: side * side * 4, by: 4) where px[p + 3] > 0 {
        let a = Double(px[p + 3])
        let (r, g, b) = (Double(px[p]) / a, Double(px[p + 1]) / a, Double(px[p + 2]) / a)
        let top = max(r, g, b)
        let blueness = top > 0 && b >= r ? min(1, (top - min(r, g, b)) / top * 3) : 0
        // 0.62 is the luminance of the folder's main blue, which should land on the accent itself.
        let light = 0.2126 * r + 0.7152 * g + 0.0722 * b - 0.62
        let rust = [0.91 + 0.45 * light, 0.43 + 1.2 * light, 0.19 + 1.35 * light]
        for (c, old) in [r, g, b].enumerated() {
          let v = old + (min(1, max(0, rust[c])) - old) * blueness
          px[p + c] = UInt8(min(1, max(0, v)) * a)
        }
      }
      rep.size = NSSize(width: side, height: side)
      out.addRepresentation(rep)
    }
    return out
  }
}

/// Previews for images, PDFs, video… drawn over the generic icon once ready.
enum Thumbnails {
  private static let cache: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.totalCostLimit = 256 << 20
    return c
  }()

  static func wants(_ item: Item) -> Bool {
    guard item.kind == 0, item.archive == nil, !item.isCloudOnly, !item.isAlias, let t = UTType(filenameExtension: item.ext) else { return false }
    return [UTType.image, .movie, .pdf, .presentation, .spreadsheet, .font].contains { t.conforms(to: $0) }
  }

  /// Returns a ready preview, or nil and calls `done` later on the main thread.
  static func load(_ item: Item, side: CGFloat, scale: CGFloat, done: @escaping (NSImage) -> Void) -> NSImage? {
    guard wants(item) else { return nil }
    // Two sizes are enough: rows, and everything larger.
    let points: CGFloat = side <= 32 ? 32 : side <= 128 ? 128 : 512
    let key = "\(item.path)|\(item.modified)|\(points)" as NSString
    if let hit = cache.object(forKey: key) { return hit }
    let request = QLThumbnailGenerator.Request(
      fileAt: item.url, size: NSSize(width: points, height: points), scale: scale, representationTypes: .thumbnail)
    request.iconMode = points > 32
    QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
      guard let image = rep?.nsImage else { return }
      cache.setObject(image, forKey: key, cost: Int(points * points * scale * scale * 4))
      DispatchQueue.main.async { done(image) }
    }
    return nil
  }
}

struct Tag: Hashable {
  let name: String
  let color: Int

  static let standard = [Tag("Red", 6), Tag("Orange", 7), Tag("Yellow", 5), Tag("Green", 2), Tag("Blue", 4), Tag("Purple", 3), Tag("Gray", 1)]
  private static let colors: [NSColor] = [
    .clear, .systemGray, .systemGreen, .systemPurple, .systemBlue, .systemYellow, .systemRed, .systemOrange,
  ]

  init(_ name: String, _ color: Int) { (self.name, self.color) = (name, color) }

  var nsColor: NSColor { Self.colors[color] }

  func dot(_ side: CGFloat = 12, ring: Bool = false) -> NSImage {
    NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
      let circle = NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1))
      if color == 0 {
        NSColor.secondaryLabelColor.setStroke()
        circle.stroke()
      } else {
        nsColor.setFill()
        circle.fill()
      }
      if ring {
        NSColor.labelColor.setStroke()
        circle.stroke()
      }
      return true
    }
  }

  private static let attribute = "com.apple.metadata:_kMDItemUserTags"

  /// Reads the attribute directly, which is much faster than asking for resource values.
  static func read(_ path: String) -> [Tag] {
    var buffer = [UInt8](repeating: 0, count: 4096)
    let n = getxattr(path, attribute, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
    guard n > 0, let list = try? PropertyListSerialization.propertyList(from: Data(buffer[..<n]), format: nil) as? [String] else { return [] }
    return list.map { entry in
      let parts = entry.split(separator: "\n")
      return Tag(String(parts.first ?? ""), parts.count > 1 ? min(7, max(0, Int(parts[1]) ?? 0)) : 0)
    }
  }

  /// The standard tags and then every other one in use. Blocks: it asks Spotlight and reads each file it names.
  static func all() -> [Tag] {
    let used = Dictionary(Listing.spotlight("kMDItemUserTags == \"*\"").flatMap(read).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    let others = used.values.filter { tag in !tag.name.isEmpty && !standard.contains { $0.name == tag.name } }
    return standard + others.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  private static let queue = DispatchQueue(label: "rfinder.tags", qos: .userInitiated, attributes: .concurrent)
  private static var known: [String: [Tag]] = [:]

  /// For views: calls back at once with the last known tags, and again if the file says otherwise.
  /// Reading blocks while macOS asks for permission to a folder, so it must stay off the main thread.
  static func show(_ item: Item, _ apply: @escaping ([Tag]) -> Void) {
    let path = item.path
    let old = known[path] ?? []
    apply(old)
    if item.archive != nil || (!Access.full && Access.protected.contains(path)) { return }
    queue.async {
      let tags = read(path)
      if tags == old { return }
      DispatchQueue.main.async {
        known[path] = tags.isEmpty ? nil : tags
        apply(tags)
      }
    }
  }

  static func write(_ names: [String], to url: URL) throws {
    try (url as NSURL).setResourceValue(names, forKey: .tagNamesKey)
  }
}
