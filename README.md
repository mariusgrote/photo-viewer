# Photo Viewer

A native, read-only macOS viewer for browsing photo folders quickly. Open and pin a folder, scan its thumbnail grid, and switch to a large photo without losing the grid position.

## Requirements

- macOS 14 or later
- Swift 6 and Xcode Command Line Tools for building. Full Xcode is needed for XCTest.

## Build and run

```sh
./scripts/build.sh
open dist/Photo\ Viewer.app
```

`build.sh` compiles a release binary and packages an ad hoc signed app in `dist/Photo Viewer.app`.

Run the tests with:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

The build script creates a local app. macOS may ask for permission to access folders outside the app's own directory. The app currently stores pinned folder paths in UserDefaults and is not sandboxed or notarized.

The app icon is composed in Swift from CoreGraphics shapes, gradients, and glass highlights in [MakeIcon.swift](scripts/MakeIcon.swift). Run `./scripts/make-icon.sh` to rebuild `Assets/AppIcon.icns`. The packaged app uses that icon through `CFBundleIconFile` in its `Info.plist`; launch the `.app` bundle to see it in the Dock.

## Keyboard

`⌘N` opens a new window, `⌘T` adds a native macOS tab to the current window, and `⌘W` closes the current tab or window. `⌃Tab` and `⌃⇧Tab` cycle through tabs, and `⌘1` through `⌘9` select the corresponding tab. macOS uses `⌘Tab` to switch apps. The Window menu has the system tab controls, including Show Tab Bar and Move Tab to New Window. Each tab keeps its own current folder, selected photo, view, and zoom; pinned folders are shared. `⌘O` opens and pins a folder in the current tab. `⌘F` focuses folder search in the left sidebar, including folders inside collapsed pinned folders. Space or `G` switches grid and photo view. Arrow keys navigate, Home and End select the first and last photo, Return opens the selected grid photo, and Escape returns to the grid. `⌘B` and `⌘I` toggle sidebars, and `S` switches sort order. `−` and `+` resize thumbnails in the grid. In photo view, `⌘+` and `⌘−` zoom around the pointer, `⌘0` fits the photo, and a trackpad pinch zooms around the gesture position. You can pan with a drag or two-finger scroll. The photo controls offer zoom steps, Fit, and actual size. `Z` or a double-click toggles actual size, and switching photos resets zoom to Fit. `⌃⌘F` or `F` toggles full screen, `⌘R` refreshes the folder, `⌘⇧F` shows the selected photo in Finder, and `?` opens the shortcut reference.

You can also open a folder with Photo Viewer from Finder. If you select several folders, the app pins all of them and opens each in its own tab.

## Design

See [product decisions](docs/decisions.md), [domain language](CONTEXT.md), and [native Swift decision](docs/adr/0001-native-macos-swift.md).

## Verification status

The automated tests cover folder-only scanning, natural filename order, capture-date fallback, navigation wrap, and independent browser state with shared pinned folders. The release app builds in this environment. Native tab switching, window controls, and Finder opening still need a desktop interaction check.
