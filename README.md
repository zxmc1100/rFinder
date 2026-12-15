# rFinder

Finder, on Rust, improved. A Mac file manager with Finder's window, sidebar, toolbar, views and shortcuts, on a fast Rust engine. Finder's blue is rust orange.

![rFinder in list view](docs/list.png)

## Install

    brew install --cask zxmc1100/tap/rfinder

Or download the zip from [Releases](https://github.com/zxmc1100/rFinder/releases) and move rFinder to Applications.

Needs an Apple silicon Mac with macOS 26 or later. So far it has only been tested on macOS 27.3.

**The first time you open it, macOS blocks it**, because the app is not notarized by Apple. Go to System Settings › Privacy & Security, scroll down and click **Open Anyway**.

rFinder then asks for **Full Disk Access**. Without it macOS asks folder by folder, the Trash can't be listed, and protected folders show no size. Quit and reopen rFinder after allowing it. All releases since 0.1.3 are signed with the same key, so macOS should keep the permission after an update. If the switch is on and rFinder still asks, remove rFinder from the list with **–** and add it again with **+**.

The sidebar starts as a copy of Finder's favorites, and its locations follow Finder's.

## Use it instead of Finder

rFinder › Settings (⌘,) › **Use rFinder instead of Finder**. It is off by default, and turning it off puts everything back.

While it is on:

- folders opened from other apps, and "Show in Finder", open in rFinder
- clicking Finder in the Dock opens rFinder
- rFinder starts at login and sits next to Finder in the Dock

What macOS does not allow:

- Finder's own icon stays first in the Dock. No app can remove or replace it. (Hiding rFinder's instead would cost its menu bar and its place in ⌘Tab.)
- Finder keeps running, because it draws the desktop icons. A Finder window may flash before rFinder takes it over.
- AirDrop windows stay in Finder.

Turn the option off before you delete rFinder. From Terminal:

    /Applications/rFinder.app/Contents/MacOS/rFinder --restore-finder

## What is better than Finder

| | Where |
|---|---|
| Folder sizes, calculated in the background and kept current | list view; View › Calculate All Sizes |
| Path bar and status bar from the start | View menu |
| Huge folders open without freezing the window | everywhere |
| Copies run in a queue with pause, stop and undo; replaced items go to the Trash | progress window |
| Checksum-verified copies | Settings |
| ZIP, RAR, 7z and tar open like folders: browse, preview, copy or drag things out | double-click |
| Instant file name search; accents don't matter (`perche` finds `Perché`) | ⌘F |
| Two folders side by side; Tab switches, F5 copies and F6 moves to the other one | ⌥⌘2 |
| Downloads rules with preview before and undo after | ⌥⌘, |
| Bulk rename with a live preview and conflict check | select several, Return |

![rFinder in icon view, dark](docs/dark.png)

Measured with `./bench.sh` on a MacBook Pro M4 that was also compiling and testing other software, median of 3, with folder sizes off:

| | rFinder | Finder |
|---|---|---|
| Copy 10,000 files of 4 KB | 0.5 s (0.8–0.9 s with checksums) | 4.8 s |
| Open a folder of 100,000 files, until the app is idle | 0.5–1.2 s | 32 s |

Finder shows its first rows well before it is idle. rFinder's own time from click to drawn list was 0.33–0.67 s in repeat runs and 1.2–1.5 s for the first opening after a pause.

## Not like Finder (yet)

- View and sort settings are global, not remembered per folder.
- No Shared or Network entry in the sidebar. AirDrop opens Finder's AirDrop window.
- Recents and tags come from Spotlight, so folders excluded there don't show up.
- The Trash shows what OneDrive, Google Drive and similar services deleted only while that service is running.
- Quick Actions has rotate, convert, create PDF and your Automator actions, but not Markup, Remove Background or actions that come with other apps.
- Password-protected archives can't be opened, and archives are read-only.
- Folder sizes are skipped on network disks and for folders that are only in iCloud.
- The accent is rust only while System Settings › Appearance uses the Multicolour accent (the default); folders and selections are always rust.

## Build it

Needs Xcode and Rust (`brew install rust`).

    ./build.sh             # build/rFinder.app
    ./build.sh install     # also copies it to /Applications

A build of your own has its own identifier, so its settings and permissions are separate from the Homebrew one's.

- `engine/` is the Rust part: listing (`getattrlistbulk`), sorting, copy/move queue, archives (macOS's own libarchive), name index, rules, rename. `src/ffi.rs` is its C interface.
- `app/` is a thin AppKit shell: windows, views, Quick Look, tags, drag and drop.
- `cargo test --manifest-path engine/Cargo.toml` tests the engine. `./bench.sh` compares with Finder.
- `./build.sh dev` adds `app/DevScript.swift`, which drives the app from a text file (`RF_SCRIPT=file`) and takes screenshots.

## License

[MIT](LICENSE). The bundled Rust crates are listed in [THIRD-PARTY-LICENSES.txt](THIRD-PARTY-LICENSES.txt). Not affiliated with Apple; Finder and macOS are Apple trademarks.
