#if DEVTOOLS
  import AppKit
  import RFEngine
  import ServiceManagement
  import UniformTypeIdentifiers

  /// Drives the app from a text file (RF_SCRIPT) for end-to-end checks. Not in release builds.
  enum DevScript {
    static func start() {
      // Who comes to the front, and when.
      NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
        let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        print("FRONT \(Int(ProcessInfo.processInfo.systemUptime * 1000) - started) \(app?.localizedName ?? "-")")
        fflush(stdout)
      }
      _ = started
      guard let path = ProcessInfo.processInfo.environment["RF_SCRIPT"], let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
      // Leaves the real clipboard alone.
      Cargo.board = NSPasteboard(name: .init("rfinder.dev"))
      later(1) { run(text.split(separator: "\n").map(String.init)[...]) }
    }

    private static let started = Int(ProcessInfo.processInfo.systemUptime * 1000)
    private static var window: BrowserWindow { AppDelegate.shared.windows.last! }
    private static var pane: PaneController { window.activePane! }
    /// Also works while another app is in front.
    private static var front: NSWindow? { NSApp.keyWindow ?? window.window }

    private static func run(_ lines: ArraySlice<String>) {
      guard let line = lines.first else { return }
      let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
      let arg = parts.count > 1 ? parts[1] : ""
      var delay = 0.05
      switch parts[0] {
      case "wait": delay = Double(arg)!
      case "go": pane.go(.folder(URL(fileURLWithPath: arg)))
      case "zip": pane.go(.archive(URL(fileURLWithPath: arg), inner: ""))
      case "view":
        let i = NSMenuItem()
        i.tag = Int(arg)!
        pane.setViewMode(i)
      case "group": pane.arrange { $0.group = GroupKey(rawValue: UInt8(arg)!)! }
      case "sort": pane.arrange { $0.sort = SortKey(rawValue: UInt8(arg)!)!; $0.ascending = $0.sort.startsAscending }
      case "select": pane.fileView.select(Set(arg.split(separator: "|").map { (pane.model.place.path ?? "") + "/" + $0 }), reveal: true)
      case "do":
        let action = Selector(arg)
        for target in [pane, window, AppDelegate.shared] as [NSObject] where target.responds(to: action) {
          target.perform(action, with: nil)
          break
        }
      case "answer":
        // Presses the n-th button of the dialog the next command opens.
        later(0.6) {
          if let text = (NSApp.modalWindow?.contentView).map(texts) { print("DIALOG \(text)") }
          NSApp.stopModal(withCode: .init(rawValue: 1000 + Int(arg)!))
        }
      case "tag": pane.toggleTag(named: arg)
      case "tagged": pane.go(.tag(arg))
      case "recents": pane.go(.recents)
      case "organize":
        // Sends the pictures in RF_DOWNLOADS to the given folder through the real rules code.
        RulesStore.shared.rules = [Rule(name: "Pictures", extensions: ["png", "jpg"], destination: arg)]
        if case .success(let moves) = RulesStore.shared.plan() {
          print("PLAN \(moves.map(\.source))")
          FileOps.shared.organize(moves)
        }
      case "replace": Replacement.turn(arg == "1") { print("REPLACE on=\(Replacement.isOn) problem=\(Replacement.problem ?? "-") login=\(SMAppService.mainApp.status.rawValue)") }
      case "settings": SettingsPanel.show()
      case "infinder": Replacement.showInFinder([URL(fileURLWithPath: arg)])
      case "sizes":
        let l = pane.model.listing!
        print("SIZES \((0..<l.count).compactMap { l[$0] }.filter { $0.kind == 1 }.map { "\($0.name)=\(Format.size($0.knownSize))" })")
      case "editing":
        let t = front?.firstResponder as? NSTextView
        print("EDITING \(t?.string ?? "-") selected=\(t?.selectedRange() ?? NSRange())")
      case "menu":
        func titles(_ m: NSMenu) -> [String] { m.items.map { $0.isSeparatorItem ? "|" : $0.title + ($0.submenu.map { "\(titles($0))" } ?? "") } }
        print("MENU \(titles(pane.contextMenu()))")
      case "board":
        print("BOARD \((Cargo.board.pasteboardItems ?? []).map { i in i.types.map { "\($0.rawValue)=\($0 == .fileURL || $0 == .string ? i.string(forType: $0)! : "\(i.data(forType: $0)!.count) bytes")" } })")
      case "convert":
        let p = arg.split(separator: " ")
        QuickActions.convert(pane.selection.map(\.url), .init(type: UTType(String(p[0]))!, side: Int(p[1]), keepsDetails: p[2] == "1")) { print("CONVERTED \($0.map(\.lastPathComponent))") }
      case "workflow": QuickActions.run(URL(fileURLWithPath: arg), on: pane.selection.map(\.url))
      case "drag":
        // A click on the selected name that turns into a drag, or stays a click with "click". Nothing accepts the drop.
        let t = pane.fileView.keyView as! FileTable
        for local in [true, false] { t.setDraggingSourceOperationMask([], forLocal: local) }
        let cell = t.view(atColumn: max(0, t.column(withIdentifier: .init("name"))), row: t.selectedRow, makeIfNecessary: false) as! NameCell
        let from = cell.name.convert(NSPoint(x: 20, y: 8), to: nil)
        // Spread out, from another thread, because the table waits for them in its own loop.
        let number = t.window!.windowNumber
        let moves: [(NSEvent.EventType, CGFloat)] = arg == "click" ? [] : (1...12).map { (.leftMouseDragged, CGFloat($0 * 5)) }
        Thread.detachNewThread {
          for (type, dx) in [(.leftMouseDown, 0)] + moves + [(.leftMouseUp, moves.last?.1 ?? 0)] {
            NSApp.postEvent(
              NSEvent.mouseEvent(
                with: type, location: NSPoint(x: from.x + dx, y: from.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!, atStart: false)
            usleep(60_000)
          }
        }
      case "remove": try? FileManager.default.removeItem(atPath: arg)
      case "dragpicture":
        let t = pane.fileView.keyView as! FileTable
        if let (frame, picture) = t.dragPicture(t.selectedRow) {
          print("DRAG \(frame) cell=\(t.rect(ofRow: t.selectedRow))")
          try? NSBitmapImageRep(data: picture.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: arg))
        }
      case "dockdrop":
        // What the Dock's Trash answers, without the mouse.
        Cargo.board.clearContents()
        Cargo.board.writeObjects(pane.selection.map(pane.dragItem))
        pane.dragEnded(Cargo.board, NSDragOperation(rawValue: UInt(arg)!))
      case "putback": FileOps.shared.putBack(pane.selection.map(\.url))
      case "click": window.sidebar.click(arg)
      case "sidebar": print("SIDEBAR \(window.sidebar.titles)")
      case "policy": print("POLICY \(NSApp.activationPolicy() == .accessory ? "no Dock icon" : "Dock icon") active=\(NSApp.isActive) menubar=\(NSWorkspace.shared.menuBarOwningApplication?.localizedName ?? "-")")
      case "cmd":
        // A real ⌘-key press as the system delivers it, not a direct menu call.
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil, characters: arg, charactersIgnoringModifiers: arg, isARepeat: false, keyCode: 0)!
        NSApp.sendEvent(e)
      case "windows":
        print("WINDOWS active=\(NSApp.isActive) \(AppDelegate.shared.windows.map { "\($0.activePane!.model.place.title): \($0.activePane!.selection.map(\.name))" })")
      case "access": print("ACCESS full=\(Access.full) goOn=\(Access.request())")
      case "activate": NSApp.activate()
      case "endsearch": pane.endSearch()
      case "pausejobs": FileOps.shared.jobs.forEach { rf_job_pause($0.id, arg == "1") }
      case "ready":
        if !SearchIndex.ready { return later(0.1) { run(lines) } }
        print("READY \(Int(ProcessInfo.processInfo.systemUptime * 1000) - started) ms after launch")
      case "cat": print("CAT \((try? String(contentsOfFile: arg, encoding: .utf8)) ?? "missing")")
      case "rename": if let item = pane.selection.first { pane.commitRename(item, to: arg) }
      case "ls":
        let dir = arg.isEmpty ? pane.model.place.path! : arg
        let names = FileManager.default.enumerator(atPath: dir)!.compactMap { $0 as? String }.filter { !$0.hasPrefix(".") }
        print("LS \(dir.split(separator: "/").last!) \(names.sorted())")
      case "undo": FileOps.shared.undo.undo()
      case "redo": FileOps.shared.undo.redo()
      case "search": pane.search(arg)
      case "size": window.window?.setContentSize(NSSize(width: Double(arg.split(separator: "x")[0])!, height: Double(arg.split(separator: "x")[1])!))
      case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
      case "light": NSApp.appearance = NSAppearance(named: .aqua)
      case "pref": UserDefaults.standard.set(arg.hasSuffix("1"), forKey: String(arg.dropLast(2))); NotificationCenter.default.post(name: Prefs.changed, object: String(arg.dropLast(2)))
      case "key":
        let code = UInt16(arg)!
        let chars: [UInt16: Int] = [123: NSLeftArrowFunctionKey, 124: NSRightArrowFunctionKey, 125: NSDownArrowFunctionKey, 126: NSUpArrowFunctionKey, 36: 13, 48: 9, 49: 32, 53: 27]
        let s = String(UnicodeScalar(UInt32(chars[code]!))!)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
          let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: front?.windowNumber ?? 0, context: nil, characters: s, charactersIgnoringModifiers: s, isARepeat: false, keyCode: code)!
          front?.sendEvent(e)
        }
      case "type": (front?.firstResponder as? NSTextView)?.insertText(arg, replacementRange: NSRange(location: NSNotFound, length: 0))
      case "state":
        print("STATE \(pane.model.place.title) items=\(pane.model.listing?.count ?? -1) selected=\(pane.selection.map(\.name)) back=\(pane.canGoBack) error=\(pane.model.error?.message ?? "-") undo=\(FileOps.shared.undo.undoMenuItemTitle) first=\(pane.model.listing?[0]?.name ?? "-") focus=\((front?.firstResponder).map { String(describing: type(of: $0)) } ?? "-") mode=\(pane.mode) message=\(pane.model.place)")
      case "shot": shot(arg)
      case "time": time(arg)
      case "tree":
        func dump(_ v: NSView, _ d: Int) {
          print(String(repeating: " ", count: d) + "\(type(of: v)) \(v.frame) hidden=\(v.isHidden)")
          v.subviews.forEach { dump($0, d + 1) }
        }
        dump(pane.fileView, 0)
      case "quit": exit(0)
      default: print("unknown: \(line)")
      }
      fflush(stdout)
      later(delay) { run(lines.dropFirst()) }
    }

    /// A timer also fires while a dialog is open.
    private static func later(_ delay: Double, _ f: @escaping () -> Void) {
      RunLoop.main.add(Timer(timeInterval: delay, repeats: false) { _ in f() }, forMode: .common)
    }

    private static func texts(_ v: NSView) -> [String] {
      let own = (v as? NSButton).map { ["[\($0.title)]"] } ?? (v as? NSTextField).map { [$0.stringValue] } ?? []
      return (own + v.subviews.flatMap(texts)).filter { !$0.isEmpty }
    }

    /// Time from asking for a folder to its rows being drawn.
    private static func time(_ path: String) {
      let start = CFAbsoluteTimeGetCurrent()
      pane.go(.folder(URL(fileURLWithPath: path)))
      let before = pane.model.listing
      while pane.model.listing === before || pane.model.listing == nil { RunLoop.main.run(mode: .default, before: .now + 0.001) }
      window.window?.contentView?.layoutSubtreeIfNeeded()
      window.window?.displayIfNeeded()
      CATransaction.flush()
      print("TIME \(Int((CFAbsoluteTimeGetCurrent() - start) * 1000)) ms, \(pane.model.listing!.count) items")
    }

    /// An app may capture its own windows without screen-recording permission.
    private static func shot(_ path: String) {
      typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
      guard let f = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { return print("no capture") }
      let capture = unsafeBitCast(f, to: Capture.self)
      var out = path as NSString
      for (i, w) in NSApp.windows.filter(\.isVisible).enumerated() where w.frame.width > 60 {
        guard let image = capture(.null, 8, UInt32(w.windowNumber), 1)?.takeRetainedValue() else { continue }
        if i > 0 { out = ((path as NSString).deletingPathExtension + "-\(i).png") as NSString }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out as String))
        print("SHOT \(out) \(image.width)x\(image.height) \(w.title)")
      }
    }
  }
#endif
