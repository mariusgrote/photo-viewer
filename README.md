# Photo Viewer

A native macOS viewer for browsing photo folders already on disk. Pin folders, scan a thumbnail grid, and switch to a large photo without losing your place. Nothing is imported into a library.

- Folder sidebar with pinned folders and a filter
- Thumbnail grid and photo view with zoom, pan, and full screen
- Native windows and tabs, each with its own browsing position
- Lossless JPEG rotation saved to the original file
- Keyboard-driven: press `?` in the app for all shortcuts

## Requirements

- macOS 14 or later
- Swift 6 and the Xcode Command Line Tools; full Xcode for the tests

## Build, run, test

```sh
./scripts/build.sh                 # packages dist/Photo Viewer.app (ad hoc signed)
open dist/Photo\ Viewer.app
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
./scripts/benchmark.sh --compare main   # times hot paths here and on main
./scripts/make-icon.sh             # rebuilds Assets/AppIcon.icns
```

The app is not sandboxed or notarized, so macOS may ask for access to the folders you open.

See [product decisions](docs/decisions.md), [domain language](CONTEXT.md), and [why native Swift](docs/adr/0001-native-macos-swift.md).

## License

[MIT](LICENSE)
