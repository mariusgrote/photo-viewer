# Product decisions

- The first release is a macOS app for personal use and colleagues. The project may become open source.
- The app browses existing folders without importing, moving, or deleting photos. The Rotate button and the grid's context menu save a quarter-turn to the original JPEG (left by default, right with Option, as in Finder) using a verified lossless orientation update. Other formats are disabled, and a failed verification leaves the original untouched.
- Pinned folders are roots of the left folder tree. A selected folder shows only images directly inside it.
- Launch shows a folder prompt. Restoring the last position is optional and off by default.
- The grid and photo view share selection. Space switches between them, with G, Return, and Escape retained as shortcuts. Switching views retains the grid position.
- The normal photo view retains the left folder tree. The right details sidebar starts hidden. Showing or hiding a sidebar does not resize the outer window.
- Full screen shows the photo without surrounding controls.
- Arrow keys advance photos in photo view. Navigation wraps within the current folder and announces the wrap. The counter remains visible in the normal photo view.
- Images fit the window by default. Actual size and pan are available.
- Filename sort is the default. Capture-date sort uses file modification date when capture metadata is absent. The choice is remembered.
- The grid has a thumbnail-size slider and readable filenames.
- Photo view preloads nearby images at display resolution. A cached thumbnail serves as an immediate preview if the full image is still decoding.
- Finder changes in the current folder update the photo set.
- Frequent viewing actions use keyboard shortcuts. The `?` panel lists them.
- Windows and native macOS tabs each keep independent browsing state. Pinned folders are shared across them. Opening several folders from Finder creates one tab per folder.
- Every command is in the menu bar, plus wherever else it naturally belongs (toolbar, context menu, keyboard), so it is discoverable and keyboard- and VoiceOver-accessible.
- Commands and shortcuts follow the closest Apple app: Preview for viewing and rotating, Finder for file actions. Rotate Left is `⌘L` and Rotate Right `⌘R` (Preview's Tools menu). The rotate button rotates left and right with Option, as in Preview's toolbar and Finder. Copy as Pathname is `⌥⌘C` (Finder). Refresh Folder moved from `⌘R` to `⇧⌘R` so rotation could match Preview.
- Timed slideshow and editing beyond lossless JPEG rotation are outside the first release.
