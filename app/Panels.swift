import AppKit
import ImageIO
import RFEngine
import SwiftUI

private func label(_ name: String, _ value: String) -> some View {
  HStack(alignment: .top) {
    Text(name).foregroundStyle(.secondary)
    Spacer(minLength: 12)
    Text(value).multilineTextAlignment(.trailing).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
  }
}

/// Details of one item: column view's last column, gallery's side, the preview pane.
struct InfoPane: View {
  var item: Item?
  var count = 0
  var showsPicture = true
  @State private var picture: NSImage?
  @State private var details: [(String, String)] = []

  var body: some View {
    ScrollView {
      if let item {
        VStack(alignment: .leading, spacing: 10) {
          if showsPicture {
            Image(nsImage: picture ?? Icons.icon(item)).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 220).padding(.vertical, 8)
          }
          VStack(alignment: .leading, spacing: 2) {
            Text(item.displayName).font(.headline).textSelection(.enabled)
            Text([Kinds.name(item), item.knownSize.map { Format.size($0) }].compactMap { $0 }.joined(separator: " – ")).foregroundStyle(.secondary)
          }
          Divider()
          Text("Information").font(.subheadline.bold())
          ForEach(details, id: \.0) { label($0.0, $0.1) }
          let tags = item.archive == nil ? Tag.read(item.path) : []
          if !tags.isEmpty {
            Divider()
            Text("Tags").font(.subheadline.bold())
            ForEach(tags, id: \.name) { t in Label { Text(t.name) } icon: { Image(nsImage: t.dot(10)) } }
          }
        }
        .padding(16)
      } else if count > 1 {
        Text(Format.count(count) + " selected").foregroundStyle(.secondary).padding(40)
      }
    }
    .font(.system(size: 11))
    .task(id: item.map { "\($0.path)|\($0.modified)" }) { await load() }
  }

  private func load() async {
    (picture, details) = (nil, [])
    guard let item else { return }
    if showsPicture { picture = Thumbnails.load(item, side: 256, scale: 2) { picture = $0 } }
    details = await Task.detached { Self.details(item) }.value
  }

  nonisolated static func details(_ item: Item) -> [(String, String)] {
    var out = [("Created", Format.date(item.created)), ("Modified", Format.date(item.modified))]
    guard item.archive == nil else { return out }
    if let used = try? item.url.resourceValues(forKeys: [.contentAccessDateKey]).contentAccessDate {
      out.append(("Last opened", Format.date.string(from: used)))
    }
    if item.kind == 0, !item.isCloudOnly, let source = CGImageSourceCreateWithURL(item.url as CFURL, nil),
      let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int
    {
      out.append(("Dimensions", "\(w)×\(h)"))
    }
    return out
  }
}

/// Finder's Get Info window.
struct InfoPanel: View {
  let item: Item
  @State private var size: UInt64?
  @State private var details: [(String, String)] = []
  @State private var locked = false

  static func show(_ url: URL) {
    guard let item = Listing.item(at: url) else { return }
    let panel = NSPanel(contentViewController: NSHostingController(rootView: InfoPanel(item: item)))
    panel.styleMask = [.titled, .closable, .utilityWindow]
    panel.title = "\(item.displayName) Info"
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    panel.center()
    panel.makeKeyAndOrderFront(nil)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Image(nsImage: Icons.icon(item)).resizable().frame(width: 32, height: 32)
        VStack(alignment: .leading) {
          Text(item.displayName).font(.headline)
          Text("Modified: " + Format.date(item.modified)).foregroundStyle(.secondary)
        }
        Spacer()
        Text(Format.size(size)).font(.headline)
      }
      Divider()
      Text("General").bold()
      label("Kind", Kinds.name(item))
      label("Size", size.map { "\($0.formatted()) bytes (\(Format.size($0)))" } ?? "Calculating…")
      label("Where", item.folder)
      ForEach(details, id: \.0) { label($0.0, $0.1) }
      Toggle("Locked", isOn: Binding(get: { locked }, set: setLocked))
      Divider()
      Text("Sharing & Permissions").bold()
      label("Access", permissions)
    }
    .font(.system(size: 11))
    .padding(16)
    .frame(width: 300)
    .task { await load() }
  }

  private var permissions: String {
    guard let a = try? FileManager.default.attributesOfItem(atPath: item.path), let mode = a[.posixPermissions] as? Int else { return "--" }
    let text = { (bits: Int) in ["No access", "Execute only", "Write only", "Write only", "Read only", "Read only", "Read & Write", "Read & Write"][bits & 7] }
    return "\(a[.ownerAccountName] as? String ?? "owner"): \(text(mode >> 6))\n\(a[.groupOwnerAccountName] as? String ?? "group"): \(text(mode >> 3))\neveryone: \(text(mode))"
  }

  private func setLocked(_ on: Bool) {
    do {
      try FileManager.default.setAttributes([.immutable: on], ofItemAtPath: item.path)
      locked = on
    } catch { FileOps.report("“\(item.displayName)” can’t be changed.", [error.localizedDescription]) }
  }

  private func load() async {
    locked = (try? FileManager.default.attributesOfItem(atPath: item.path))?[.immutable] as? Bool ?? false
    let item = item
    details = await Task.detached { InfoPane.details(item) }.value
    size = item.knownSize
    if item.isDirectory { size = await Task.detached { var stop = false; return rf_tree_size(item.path, &stop) }.value }
  }
}

/// Progress window, like Finder's Copy window plus pause.
struct JobsPanel: View {
  @ObservedObject var ops = FileOps.shared
  static let shared = Controller()

  final class Controller {
    private lazy var panel: NSPanel = {
      let p = NSPanel(contentViewController: NSHostingController(rootView: JobsPanel()))
      p.styleMask = [.titled, .utilityWindow, .nonactivatingPanel]
      p.title = "Copy"
      p.hidesOnDeactivate = false
      p.isReleasedWhenClosed = false
      p.center()
      return p
    }()

    /// Quick jobs never show a window.
    func update() {
      let slow = FileOps.shared.jobs.contains { $0.started.timeIntervalSinceNow < -0.6 }
      if slow && !panel.isVisible { panel.orderFront(nil) }
      if FileOps.shared.jobs.isEmpty && panel.isVisible { panel.orderOut(nil) }
    }
  }

  var body: some View {
    VStack(spacing: 12) {
      ForEach(ops.jobs) { job in
        VStack(alignment: .leading, spacing: 4) {
          Text(job.title).lineLimit(1).truncationMode(.middle)
          HStack(spacing: 8) {
            ProgressView(value: job.status?.fraction).progressViewStyle(.linear)
            let paused = job.status?.state == .paused
            Button { rf_job_pause(job.id, !paused) } label: { Image(systemName: paused ? "play.circle.fill" : "pause.circle.fill") }
              .accessibilityLabel(paused ? "Resume" : "Pause")
            Button { rf_job_cancel(job.id) } label: { Image(systemName: "xmark.circle.fill") }.accessibilityLabel("Stop")
          }
          .buttonStyle(.plain)
          Text(progress(job)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
      }
    }
    .padding(16)
    .frame(width: 420)
    .fixedSize(horizontal: false, vertical: true)
  }

  private func progress(_ job: FileOps.Job) -> String {
    guard let s = job.status else { return "Waiting" }
    switch s.state {
    case .waiting: return "Waiting"
    case .paused: return "Paused"
    default: break
    }
    if s.files == 0 { return "Preparing…" }
    var text = s.bytes > 0 ? "\(Format.size(s.bytes_done)) of \(Format.size(s.bytes))" : "\(s.files_done.formatted()) of \(s.files.formatted()) items"
    if let f = s.fraction, f > 0.02 {
      let left = -job.started.timeIntervalSinceNow / f * (1 - f)
      let f = DateComponentsFormatter()
      (f.unitsStyle, f.maximumUnitCount) = (.full, 1)
      if left >= 1, let t = f.string(from: left) { text += " – About \(t)" }
    }
    return text
  }
}

/// Finder's "Rename Items" sheet, with every new name shown before anything changes.
struct RenamePanel: View {
  let urls: [URL]
  let close: () -> Void
  @State private var mode = "replace"
  @State private var find = ""
  @State private var with = ""
  @State private var text = ""
  @State private var before = false
  @State private var start = 1
  @State private var digits = 1

  static func show(_ urls: [URL], over window: NSWindow?) {
    guard let window else { return }
    let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    sheet.contentViewController = NSHostingController(rootView: RenamePanel(urls: urls) { window.endSheet(sheet) })
    window.beginSheet(sheet)
  }

  private struct Mode: Encodable {
    var mode: String
    var find, with, text, name: String
    var before: Bool
    var start, digits: Int
  }

  private var names: [String] {
    let m = Mode(mode: mode, find: find, with: with, text: text, name: text, before: before, start: max(0, start), digits: digits)
    let old = urls.map { $0.lastPathComponent.replacingOccurrences(of: ":", with: "/") }
    guard case .success(let new?) = Engine.answer([String].self, rf_rename_plan(Engine.json(old), Engine.json(m))) else { return old }
    return new
  }

  var body: some View {
    let new = names
    let pairs = zip(urls, new).map { ($0, $0.deletingLastPathComponent().appendingPathComponent($1.replacingOccurrences(of: "/", with: ":"))) }
    let problem: String? = if case .failure(let e) = Engine.answer(Bool.self, rf_rename_apply(Engine.json(pairs.map { [$0.path, $1.path] }), true)) { e.message } else { nil }
    let changed = pairs.contains { $0.0.path != $0.1.path }
    VStack(alignment: .leading, spacing: 12) {
      Text("Rename \(urls.count) Items").font(.headline)
      Picker("", selection: $mode) {
        Text("Replace Text").tag("replace")
        Text("Add Text").tag("add")
        Text("Format").tag("format")
      }
      .labelsHidden().frame(width: 160).padding(.leading, -8)
      HStack {
        if mode == "replace" {
          TextField("Find", text: $find)
          TextField("Replace with", text: $with)
        } else {
          TextField(mode == "add" ? "Text" : "Name", text: $text)
          Picker("", selection: $before) {
            Text(mode == "add" ? "before name" : "number before").tag(true)
            Text(mode == "add" ? "after name" : "number after").tag(false)
          }
          .labelsHidden().frame(width: 140)
        }
      }
      if mode == "format" {
        HStack {
          TextField("Start numbers at", value: $start, format: .number).frame(width: 160)
          Stepper("\(digits) digit\(digits == 1 ? "" : "s")", value: $digits, in: 1...8)
        }
      }
      List(Array(zip(urls, new).enumerated()), id: \.offset) { _, p in
        HStack {
          Text(p.0.lastPathComponent).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
          Image(systemName: "arrow.right").foregroundStyle(.tertiary)
          Text(p.1).frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(1).truncationMode(.middle)
      }
      .frame(height: 180)
      HStack {
        Text(problem ?? "").foregroundStyle(.red).lineLimit(2)
        Spacer()
        Button("Cancel", action: close).keyboardShortcut(.cancelAction)
        Button("Rename") { if FileOps.shared.rename(pairs, "Rename \(pairs.count) Items") { close() } }
          .keyboardShortcut(.defaultAction).disabled(problem != nil || !changed)
      }
    }
    .padding(20)
    .frame(width: 560)
  }
}

struct Rule: Codable, Identifiable, Equatable {
  var id = UUID()
  var name = "New rule"
  var enabled = true
  var extensions: [String] = []
  var contains = ""
  var older_than_days = 0
  var destination = NSHomeDirectory() + "/Documents"
}

struct PlannedMove: Decodable, Identifiable {
  var source, destination, rule: String
  var id: String { source }
}

/// The Downloads rules, saved as JSON, and the optional automatic run.
final class RulesStore: ObservableObject {
  static let shared = RulesStore()
  #if DEVTOOLS
    static let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RF_DOWNLOADS"] ?? NSHomeDirectory() + "/Downloads")
  #else
    static let folder = URL(fileURLWithPath: NSHomeDirectory() + "/Downloads")
  #endif
  private static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("rFinder/rules.json")

  @Published var rules: [Rule] { didSet { if rules != oldValue { save() } } }
  @Published var automatic = UserDefaults.standard.bool(forKey: "rulesAutomatic") {
    didSet {
      UserDefaults.standard.set(automatic, forKey: "rulesAutomatic")
      watch()
    }
  }
  private var watcher: Watcher?
  private var timer: Timer?

  private init() {
    let home = NSHomeDirectory()
    rules = (try? JSONDecoder().decode([Rule].self, from: Data(contentsOf: Self.file))) ?? [
      Rule(name: "Pictures", extensions: ["jpg", "jpeg", "png", "heic", "gif", "webp"], destination: home + "/Pictures"),
      Rule(name: "Documents", extensions: ["pdf", "docx", "xlsx", "pptx", "pages", "numbers"], destination: home + "/Documents"),
      Rule(name: "Music", extensions: ["mp3", "m4a", "flac", "wav"], destination: home + "/Music"),
      Rule(name: "Old installers", enabled: false, extensions: ["dmg", "pkg"], older_than_days: 30, destination: home + "/.Trash"),
    ]
    watch()
  }

  private func save() {
    do {
      try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(rules).write(to: Self.file, options: .atomic)
    } catch { FileOps.report("The rules can’t be saved.", [error.localizedDescription]) }
  }

  /// The dry run: what would move where. Nothing is touched.
  func plan(settle: Int64 = 0) -> Result<[PlannedMove], EngineError> {
    Engine.answer([PlannedMove].self, rf_rules_plan(Self.folder.path, Engine.json(rules), settle)).map { $0 ?? [] }
  }

  private static let settle: Int64 = 60

  private func watch() {
    timer?.invalidate()
    watcher = nil
    guard automatic else { return }
    // A download is left alone until it has not changed for a minute.
    let later = { [weak self] in
      self?.timer?.invalidate()
      self?.timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(Self.settle + 2), repeats: false) { _ in self?.runAutomatically() }
    }
    watcher = Watcher([Self.folder.path], latency: 2) { paths, _ in if paths.contains(Self.folder.path) { later() } }
    later()
  }

  private func runAutomatically() {
    if case .success(let moves) = plan(settle: Self.settle), !moves.isEmpty { FileOps.shared.organize(moves) }
  }
}

struct RulesPanel: View {
  @ObservedObject var store = RulesStore.shared
  @State private var planned: [PlannedMove]?
  @State private var problem: String?
  private static var window: NSWindow?

  static func show() {
    if window == nil {
      let w = NSWindow(contentViewController: NSHostingController(rootView: RulesPanel()))
      w.title = "Rules for Downloads"
      w.styleMask = [.titled, .closable, .resizable]
      w.isReleasedWhenClosed = false
      w.center()
      window = w
    }
    window?.makeKeyAndOrderFront(nil)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      ForEach($store.rules) { $rule in row($rule) }
      HStack {
        Button { store.rules.append(Rule()) } label: { Label("Add Rule", systemImage: "plus") }
        Spacer()
        Toggle("Run automatically", isOn: $store.automatic).toggleStyle(.switch).help("Files are moved once they have been in Downloads, unchanged, for a minute.")
      }
      Divider()
      if let problem { Text(problem).foregroundStyle(.red) }
      if let planned {
        Text(planned.isEmpty ? "Nothing in Downloads matches." : "\(Format.count(planned.count, "file")) would move. Nothing has been changed yet.").foregroundStyle(.secondary)
        if !planned.isEmpty {
          List(planned) { p in
            HStack {
              Text((p.source as NSString).lastPathComponent).frame(maxWidth: .infinity, alignment: .leading)
              Image(systemName: "arrow.right").foregroundStyle(.tertiary)
              Text((p.destination as NSString).abbreviatingWithTildeInPath).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            .lineLimit(1).truncationMode(.middle)
          }
          .frame(minHeight: 140)
        }
      }
      HStack {
        Text("Undo with ⌘Z at any time.").foregroundStyle(.secondary).font(.caption)
        Spacer()
        Button("Preview", action: preview)
        Button("Organize Now") {
          planned.map(FileOps.shared.organize)
          planned = nil
        }
        .keyboardShortcut(.defaultAction).disabled(planned?.isEmpty ?? true)
      }
    }
    .padding(20)
    .frame(width: 780)
    .onChange(of: store.rules) { planned = nil }
  }

  private func preview() {
    switch store.plan() {
    case .success(let moves): (planned, problem) = (moves, nil)
    case .failure(let e): (planned, problem) = (nil, e.message)
    }
  }

  private func row(_ rule: Binding<Rule>) -> some View {
    HStack {
      Toggle("", isOn: rule.enabled).labelsHidden().accessibilityLabel("Enable \(rule.wrappedValue.name)")
      TextField("Name", text: rule.name).frame(width: 100)
      TextField("jpg, png", text: Binding(
        get: { rule.wrappedValue.extensions.joined(separator: ", ") },
        set: { rule.wrappedValue.extensions = $0.components(separatedBy: CharacterSet(charactersIn: ", ")).filter { !$0.isEmpty } })).help("File extensions")
      TextField("name contains", text: rule.contains).frame(width: 100)
      Text("older than").foregroundStyle(.secondary)
      TextField("", value: rule.older_than_days, format: .number).frame(width: 36).accessibilityLabel("Older than, in days")
      Text("days").foregroundStyle(.secondary)
      Image(systemName: "arrow.right").foregroundStyle(.tint)
      let name = FileManager.default.displayName(atPath: rule.wrappedValue.destination)
      Button { choose(rule) } label: { Label(name == ".Trash" ? "Trash" : name, systemImage: "folder").lineLimit(1).frame(width: 100, alignment: .leading) }
        .help(rule.wrappedValue.destination)
      Button { store.rules.removeAll { $0.id == rule.wrappedValue.id } } label: { Image(systemName: "minus.circle") }
        .buttonStyle(.plain).accessibilityLabel("Remove rule")
    }
    .textFieldStyle(.roundedBorder)
  }

  private func choose(_ rule: Binding<Rule>) {
    let open = NSOpenPanel()
    (open.canChooseDirectories, open.canChooseFiles, open.canCreateDirectories) = (true, false, true)
    open.directoryURL = URL(fileURLWithPath: rule.wrappedValue.destination)
    if open.runModal() == .OK, let url = open.url { rule.wrappedValue.destination = url.path }
  }
}

struct SettingsPanel: View {
  @AppStorage("foldersFirst") private var foldersFirst = false
  @AppStorage("showExtensions") private var showExtensions = false
  @AppStorage("verifyCopies") private var verifyCopies = false
  @State private var replaces = Replacement.isOn
  @State private var problem = Replacement.problem
  @State private var busy = false
  private static var window: NSWindow?

  static func show() {
    if window == nil {
      let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsPanel()))
      w.title = "rFinder Settings"
      w.styleMask = [.titled, .closable]
      w.isReleasedWhenClosed = false
      w.center()
      window = w
    }
    window?.makeKeyAndOrderFront(nil)
  }

  var body: some View {
    Form {
      Section {
        Toggle(isOn: Binding(get: { replaces }, set: turn)) {
          Text("Use rFinder instead of Finder")
          Text("Folders and “Show in Finder” open in rFinder, which starts at login and takes the place next to Finder in the Dock. macOS keeps Finder’s own icon first; clicking it opens rFinder.")
        }
        .disabled(busy)
        if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
        if !Access.full {
          LabeledContent("The Trash, and sizes of protected folders, need Full Disk Access. If you just allowed it, quit and reopen rFinder.") { Button("Allow…", action: Access.openSettings) }
        }
      } footer: {
        Text("Finder keeps running for the desktop icons. Turn this off to put everything back, also before deleting rFinder. The Dock restarts each time.")
          .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
      }
      Section {
        Toggle("Keep folders on top when sorting by name", isOn: $foldersFirst)
        Toggle("Show all filename extensions", isOn: $showExtensions)
        Toggle("Verify copies with checksums", isOn: $verifyCopies)
      }
    }
    .formStyle(.grouped)
    .frame(width: 520)
    .fixedSize(horizontal: false, vertical: true)
    .onChange(of: foldersFirst) { Prefs.foldersFirst = foldersFirst }
    .onChange(of: showExtensions) { Prefs.showExtensions = showExtensions }
  }

  private func turn(_ on: Bool) {
    (busy, replaces) = (true, on)
    Replacement.turn(on) { (busy, replaces, problem) = (false, Replacement.isOn, Replacement.problem) }
  }
}
