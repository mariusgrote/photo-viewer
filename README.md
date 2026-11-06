# Photo Viewer

A native macOS viewer for browsing photo folders quickly. Open and pin a folder, scan its thumbnail grid, and switch to a large photo without losing the grid position.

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

`⌘N` opens a new window, `⌘T` adds a native macOS tab to the current window, and `⌘W` closes the current tab or window. `⌃Tab` and `⌃⇧Tab` cycle through tabs, and `⌘1` through `⌘9` select the corresponding tab. macOS uses `⌘Tab` to switch apps. The Window menu has the system tab controls, including Show Tab Bar and Move Tab to New Window. Each tab keeps its own current folder, selected photo, view, and zoom; pinned folders are shared. `⌘O` opens and pins a folder in the current tab. `⌘F` focuses the folder filter in the left sidebar. Space or `G` switches grid and photo view. Arrow keys navigate, Home and End select the first and last photo, Return opens the selected grid photo, and Escape returns to the grid. `⌘B` and `⌘I` toggle sidebars, and `S` switches sort order. `−` and `+` resize thumbnails in the grid. In photo view, `⌘+` and `⌘−` zoom around the pointer, `⌘0` fits the photo, and a trackpad pinch zooms around the gesture position. You can pan with a drag or two-finger scroll. The photo controls offer zoom steps, Fit, and actual size. `Z` or a double-click toggles actual size, and switching photos resets zoom to Fit. `⌃⌘F` or `F` toggles full screen, `⇧⌘R` refreshes the folder, `⌘⇧F` shows the selected photo in Finder, and `?` opens the shortcut reference.

The thumbnail-size slider sets a target size. The grid fits as many columns as that target allows, then grows the square thumbnail areas to fill each row. Resizing the window recalculates their size and column count. Photos retain their aspect ratio inside each thumbnail.

## Folder sidebar

The folder filter narrows the rows currently shown in the tree as you type. A match keeps its parent rows visible for context. The filter does not read the disk or look inside collapsed folders, so expand a folder to include its subfolders. Return opens the first match and Escape clears the filter.

Clearing the filter scrolls the selected folder into view. Selecting a folder with no photos expands its immediate subfolders after the photo scan finishes.

The sidebar checks visible folders in the background for subfolders. It reads only each folder's immediate contents, stops at the first subfolder, and runs at most a few checks at a time. A spinner marks a pending check. A folder keeps its disclosure arrow until a check confirms it has no subfolders. When a check fails or a cloud folder does not respond, an orange retry button appears next to it. To pick up subfolders added in Finder, right-click any folder and choose Refresh Folders. This reloads that folder's immediate subfolders. Existing subfolders keep their expansion.

Drag the divider to resize the sidebar, or double-click it to fit the names currently shown, within the space the window allows. Hiding the sidebar or entering full screen keeps its width, scroll position, and filter.

You can also open a folder with Photo Viewer from Finder. If you select several folders, the app pins all of them and opens each in its own tab.

## Design

The Rotate button in photo view saves a 90° rotation to the original JPEG through macOS Image I/O. Like Finder and Preview, it rotates left by default and right while Option (⌥) is held. The Image menu has Rotate Left (`⌘L`) and Rotate Right (`⌘R`), as in Preview, for the selected photo in either view. Right-clicking a photo in the grid offers Open, Open With the default app, Show in Finder, Get Info, Rotate Left (Rotate Right with ⌥ on macOS 15 and later, both items on macOS 14), Copy, and Copy as Pathname (also in the Edit menu as ⌘C / ⌥⌘C). It updates orientation metadata without recompressing the image and verifies the output before replacing the file. Unsupported formats have Rotate disabled. Some JPEGs can also be refused if their metadata cannot be preserved. Rotation changes the file modification date, which can affect date sorting when capture metadata is absent.

See [product decisions](docs/decisions.md), [domain language](CONTEXT.md), and [native Swift decision](docs/adr/0001-native-macos-swift.md).

## Verification status

The automated tests cover folder-only scanning, folder filtering, bounded subfolder checks with timeouts and retries, Refresh Folders, natural filename order, capture-date fallback and caching, image cache invalidation limited to changed files, navigation wrap, and independent browser state with shared pinned folders. The release app builds in this environment. Native tab switching, window controls, Finder opening, and the folder sidebar's scrolling, resizing, and cloud-folder behavior still need a desktop interaction check.
