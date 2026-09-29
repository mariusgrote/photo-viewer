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

`build.sh` compiles a release binary and packages an unsigned app in `dist/Photo Viewer.app`.

Run the tests with:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

The build script creates an unsigned local app. macOS may ask for permission to access folders outside the app's own directory. The app currently stores pinned folder paths in UserDefaults and is not sandboxed or notarized.

The app icon is composed in Swift from CoreGraphics shapes, gradients, and glass highlights in [MakeIcon.swift](scripts/MakeIcon.swift). Run `./scripts/make-icon.sh` to rebuild `Assets/AppIcon.icns`. The packaged app uses that icon through `CFBundleIconFile` in its `Info.plist`; launch the `.app` bundle to see it in the Dock.

## Keyboard

`⌘O` opens and pins a folder. `⌘F` focuses folder search in the left sidebar, including folders inside collapsed pinned folders. Space or `G` switches grid and photo view. Arrow keys navigate, Home and End select the first and last photo, Return opens the selected grid photo, and Escape returns to the grid. `⌘B` and `⌘I` toggle sidebars, and `S` switches sort order. `−` and `+` resize thumbnails in the grid. In photo view, `⌘+` and `⌘−` zoom around the pointer, `⌘0` fits the photo, and a trackpad pinch zooms around the gesture position. You can pan with a drag or two-finger scroll. The photo controls offer zoom steps, Fit, and actual size. `Z` or a double-click toggles actual size, and switching photos resets zoom to Fit. `⌃⌘F` or `F` toggles full screen, `⌘R` refreshes the folder, `⌘⇧F` shows the selected photo in Finder, and `?` opens the shortcut reference.

You can also open a folder with Photo Viewer from Finder. If you select several folders, the app pins all of them and displays the first.

## Design

See [product decisions](docs/decisions.md), [domain language](CONTEXT.md), and [native Swift decision](docs/adr/0001-native-macos-swift.md).

## Verification status

The automated tests cover folder-only scanning, natural filename order, capture-date fallback, and navigation wrap. The app compiles and launches in this environment. A display screenshot and manual interaction check were unavailable here, so the rendered layout and keyboard flow still need a desktop pass before a public release.
