# Agent notes

Read `CONTEXT.md` for domain language and `docs/decisions.md` for product decisions.

## Commands

- Every user-facing command lives in the menu bar, plus every other place it naturally belongs: toolbar, grid context menu, keyboard shortcut, and the shortcuts sheet in `ContentView.swift`. When you add or change a command, update all of them together, with matching titles and validation in `AppMain.validateMenuItem`.
- Match macOS conventions: copy the titles, shortcuts and ⌥-alternates of the closest Apple app (Preview for viewing and editing photos, Finder for file actions). When a shortcut clashes, the Apple convention keeps it and the app-specific command moves. Record each choice and its source in `docs/decisions.md`.

## Tests

Run `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test`; the Command Line Tools alone lack XCTest.
