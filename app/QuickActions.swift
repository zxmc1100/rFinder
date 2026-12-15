import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// The right-click menu's Quick Actions: rotate, convert, make a PDF, and the Automator actions on this Mac.
enum QuickActions {
  private static func type(_ item: Item) -> UTType? {
    item.kind == 0 && !item.isAlias && item.archive == nil ? UTType(filenameExtension: item.ext) : nil
  }
  static func isImage(_ item: Item) -> Bool { type(item).map { $0.conforms(to: .image) && $0 != .svg } ?? false }
  static func isPDF(_ item: Item) -> Bool { type(item) == .pdf }

  private static func problem(_ text: String) -> Error { CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: text]) }

  /// Works on every file off the main thread, then reports and hands over what worked.
  private static func each(_ urls: [URL], _ what: String, _ work: @escaping (URL) throws -> URL, _ done: @escaping ([URL]) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      var (made, failed) = ([URL](), [String]())
      for url in urls {
        autoreleasepool {
          do { made.append(try work(url)) } catch { failed.append("“\(url.lastPathComponent)”: \(error.localizedDescription)") }
        }
      }
      DispatchQueue.main.async {
        if !made.isEmpty { done(made) }
        if !failed.isEmpty { RunLoop.main.perform { FileOps.report(what, failed) } }
      }
    }
  }

  // MARK: Rotate

  static func rotate(_ urls: [URL], right: Bool) {
    each(urls, "Some items can’t be rotated.", { try rotate($0, right: right); return $0 }) { turned in
      let undo = FileOps.shared.undo
      undo.registerUndo(withTarget: FileOps.shared) { _ in rotate(turned, right: !right) }
      undo.setActionName(right ? "Rotate Right" : "Rotate Left")
    }
  }

  static func rotate(_ url: URL, right: Bool) throws {
    let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let new = folder.appendingPathComponent(url.lastPathComponent)
    if url.pathExtension.lowercased() == "pdf" {
      guard let pdf = PDFDocument(url: url), !pdf.isLocked, pdf.pageCount > 0 else { throw problem("The PDF can’t be opened.") }
      for i in 0..<pdf.pageCount { pdf.page(at: i).map { $0.rotation = ($0.rotation + (right ? 90 : 270)) % 360 } }
      guard pdf.write(to: new) else { throw problem("The PDF can’t be written.") }
    } else {
      try turn(url, to: new, right: right)
    }
    // Keeps the tags, the dates and everything else macOS noted about the file.
    _ = try FileManager.default.replaceItemAt(url, withItemAt: new)
  }

  private static func turn(_ url: URL, to new: URL, right: Bool) throws {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let type = CGImageSourceGetType(source), CGImageSourceGetCount(source) > 0,
      let out = CGImageDestinationCreateWithURL(new as CFURL, type, 1, nil)
    else { throw problem("This kind of picture can’t be changed.") }
    var details = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    let old = details[kCGImagePropertyOrientation] as? Int ?? 1
    // EXIF numbers for 0°, 90°, 180° and 270° to the right, plain and mirrored.
    let ring = [[1, 6, 3, 8], [2, 7, 4, 5]].first { $0.contains(old) } ?? [1, 6, 3, 8]
    let turned = ring[((ring.firstIndex(of: old) ?? 0) + (right ? 1 : 3)) % 4]
    if [UTType.jpeg, .heic, .heif].contains(where: { $0.identifier == type as String }) {
      // Only the note about which side is up changes, so the picture loses nothing.
      guard CGImageDestinationCopyImageSource(out, source, [kCGImageDestinationOrientation: turned] as CFDictionary, nil) else { throw problem("The picture can’t be written.") }
      return
    }
    // These formats lose nothing when written again, and many apps ignore the note in them.
    guard CGImageSourceGetCount(source) == 1 else { throw problem("Pictures with several frames or pages can’t be rotated.") }
    guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil), let orientation = CGImagePropertyOrientation(rawValue: UInt32(turned)) else { throw problem("The picture can’t be read.") }
    let upright = CIImage(cgImage: image, options: [.colorSpace: NSNull()]).oriented(orientation)
    let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
    guard let result = CIContext(options: [.workingColorSpace: NSNull()]).createCGImage(upright, from: upright.extent, format: image.bitsPerComponent > 8 ? .RGBA16 : .RGBA8, colorSpace: space)
    else { throw problem("The picture can’t be turned.") }
    details[kCGImagePropertyOrientation] = 1
    if var tiff = details[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
      tiff[kCGImagePropertyTIFFOrientation] = 1
      details[kCGImagePropertyTIFFDictionary] = tiff
    }
    CGImageDestinationAddImage(out, result, details as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw problem("The picture can’t be written.") }
  }

  // MARK: Convert

  struct Conversion {
    var type = UTType.jpeg
    var side: Int?
    var keepsDetails = true
  }

  static func askConversion(_ count: Int) -> Conversion? {
    let types = [UTType.jpeg, .png, .heic]
    let sides: [Int?] = [nil, 1280, 640, 320]
    let format = NSPopUpButton()
    format.addItems(withTitles: ["JPEG", "PNG", "HEIF"])
    let size = NSPopUpButton()
    size.addItems(withTitles: ["Actual Size", "Large (1280 px)", "Medium (640 px)", "Small (320 px)"])
    let details = NSButton(checkboxWithTitle: "Keep details such as date and place", target: nil, action: nil)
    details.state = .on
    let grid = NSGridView(views: [[NSTextField(labelWithString: "Format:"), format], [NSTextField(labelWithString: "Size:"), size], [NSGridCell.emptyContentView, details]])
    grid.column(at: 0).xPlacement = .trailing
    grid.rowAlignment = .firstBaseline
    grid.frame.size = grid.fittingSize
    let alert = NSAlert()
    alert.messageText = count == 1 ? "Convert Image" : "Convert \(count) Images"
    alert.informativeText = "Makes a new file and leaves the original alone."
    alert.accessoryView = grid
    alert.addButton(withTitle: "Convert")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    return Conversion(type: types[format.indexOfSelectedItem], side: sides[size.indexOfSelectedItem], keepsDetails: details.state == .on)
  }

  static func convert(_ urls: [URL], _ how: Conversion, then select: @escaping ([URL]) -> Void) {
    each(urls, "Some pictures can’t be converted.", { try convert($0, how) }) { made in
      FileOps.shared.registerCreated(made, "Convert Image")
      select(made)
    }
  }

  static func convert(_ url: URL, _ how: Conversion) throws -> URL {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { throw problem("The picture can’t be read.") }
    let to = Engine.unique(url.deletingPathExtension().appendingPathExtension(how.type.preferredFilenameExtension!))
    guard let out = CGImageDestinationCreateWithURL(to as CFURL, how.type.identifier as CFString, 1, nil) else { throw problem("The folder can’t be written to.") }
    // JPEG has no transparency; without this it turns black.
    var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85, kCGImageDestinationBackgroundColor: CGColor.white]
    if how.keepsDetails {
      if let side = how.side { options[kCGImageDestinationImageMaxPixelSize] = side }
      CGImageDestinationAddImageFromSource(out, source, 0, options as CFDictionary)
    } else {
      guard let image = upright(source, side: how.side) else { throw problem("The picture can’t be read.") }
      CGImageDestinationAddImage(out, image, options as CFDictionary)
    }
    guard CGImageDestinationFinalize(out) else {
      try? FileManager.default.removeItem(at: to)
      throw problem("The picture can’t be written.")
    }
    return to
  }

  /// The first picture, the right way up.
  private static func upright(_ source: CGImageSource, side: Int?) -> CGImage? {
    let details = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    let full = max(details[kCGImagePropertyPixelWidth] as? Int ?? 0, details[kCGImagePropertyPixelHeight] as? Int ?? 0)
    return CGImageSourceCreateThumbnailAtIndex(
      source, 0,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: min(side ?? full, full),
      ] as CFDictionary)
  }

  // MARK: PDF

  static func makePDF(_ urls: [URL], then select: @escaping ([URL]) -> Void) {
    guard let first = urls.first else { return }
    each([first], "The PDF can’t be made.", { _ in try pdf(urls) }) { made in
      FileOps.shared.registerCreated(made, "Create PDF")
      select(made)
    }
  }

  /// One page per picture, and all pages of each PDF, in the order shown.
  static func pdf(_ urls: [URL]) throws -> URL {
    let out = PDFDocument()
    for url in urls {
      if let pdf = PDFDocument(url: url) {
        guard !pdf.isLocked else { throw problem("“\(url.lastPathComponent)” has a password.") }
        for i in 0..<pdf.pageCount { (pdf.page(at: i)?.copy() as? PDFPage).map { out.insert($0, at: out.pageCount) } }
        continue
      }
      guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = upright(source, side: nil) else { throw problem("“\(url.lastPathComponent)” can’t be read.") }
      let dots = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyDPIWidth] as? Double ?? 72
      let size = NSSize(width: Double(image.width) * 72 / max(dots, 72), height: Double(image.height) * 72 / max(dots, 72))
      // Photos stay compressed; screenshots and drawings stay exact.
      let isPhoto = [UTType.jpeg.identifier, UTType.heic.identifier].contains(CGImageSourceGetType(source) as String? ?? "")
      guard let page = PDFPage(image: NSImage(cgImage: image, size: size), options: isPhoto ? [.compressionQuality: 0.85] : [:]) else { throw problem("“\(url.lastPathComponent)” can’t be read.") }
      out.insert(page, at: out.pageCount)
    }
    let to = Engine.unique(urls[0].deletingPathExtension().appendingPathExtension("pdf"))
    guard out.pageCount > 0, out.write(to: to) else { throw problem("The folder can’t be written to.") }
    return to
  }

  // MARK: Automator

  struct Workflow {
    let title: String
    let file: URL
  }

  /// shortcut: finds only Automator's, not the services that apps bring along. Reading those means asking every app's
  /// Info.plist, worth it once someone misses one.
  static func workflows(for items: [Item]) -> [Workflow] {
    let types = items.map { (try? $0.url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? .data }
    return [NSHomeDirectory() + "/Library/Services", "/Library/Services", "/System/Library/Services"].flatMap { dir in
      ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".workflow") }.sorted().compactMap { name in
        let file = URL(fileURLWithPath: dir + "/" + name)
        guard let info = NSDictionary(contentsOf: file.appendingPathComponent("Contents/Info.plist")),
          let service = (info["NSServices"] as? [[String: Any]])?.first, let accepted = service["NSSendFileTypes"] as? [String],
          types.allSatisfy({ type in accepted.contains { UTType($0).map(type.conforms) ?? false } })
        else { return nil }
        return Workflow(title: (service["NSMenuItem"] as? [String: String])?["default"] ?? file.deletingPathExtension().lastPathComponent, file: file)
      }
    }
  }

  static func run(_ workflow: URL, on urls: [URL]) {
    let p = Process()
    let errors = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/automator")
    p.arguments = ["-i", urls.map(\.path).joined(separator: "\n"), workflow.path]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = errors
    DispatchQueue.global().async {
      let failed: String?
      do {
        try p.run()
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        failed = p.terminationStatus == 0 ? nil : text
      } catch { failed = error.localizedDescription }
      if let failed { DispatchQueue.main.async { RunLoop.main.perform { FileOps.report("“\(workflow.deletingPathExtension().lastPathComponent)” didn’t finish.", [String(failed.suffix(300))]) } } }
    }
  }
}
