import AppKit

// For uninstalling: undoes "Use rFinder instead of Finder" without opening a window.
if CommandLine.arguments.contains("--restore-finder") {
  Replacement.turn(false) { exit(0) }
  RunLoop.main.run()
}

let app = NSApplication.shared
app.delegate = AppDelegate.shared
app.setActivationPolicy(.regular)
#if DEVTOOLS
  DevScript.start()
#endif
app.run()
