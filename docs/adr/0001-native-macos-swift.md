# Use native Swift for the first macOS release

We chose Swift with SwiftUI and macOS image frameworks for the first release because macOS is the only required platform and the viewer must feel native while browsing JPEG, HEIC, PNG, and similar files. A Rust cross-platform UI would add image format and platform integration work before there is a second-platform requirement. The image loader and folder catalog remain separate from the views so the grid can move to AppKit if measurements on large folders require it.
