# Agent notes

Read `CONTEXT.md` for domain language and `docs/decisions.md` for product decisions.

## Commands

- Every user-facing command lives in the menu bar, plus every other place it naturally belongs: toolbar, grid context menu, keyboard shortcut, and the shortcuts sheet in `ContentView.swift`. When you add or change a command, update all of them together, with matching titles and validation in `AppMain.validateMenuItem`.
- Match macOS conventions: copy the titles, shortcuts and ⌥-alternates of the closest Apple app (Preview for viewing and editing photos, Finder for file actions). When a shortcut clashes, the Apple convention keeps it and the app-specific command moves. Record each choice and its source in `docs/decisions.md`.

## Tests

Run `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test`; the Command Line Tools alone lack XCTest.

## Benchmarks

For a change to decoding, scanning, the grid, the photo canvas or anything else on a hot path, run `scripts/benchmark.sh --compare main` before and after, and put its table in the PR. CI fails only on slowdowns over 50%, because shared runners are noisy; the local comparison catches smaller ones. When you add a hot path, add a scenario to `Tests/PhotoViewerBenchmarks` that would go red if it regressed. Benchmark names are compared across commits, so keep them stable.

## SwiftUI state

Write `@ViewState`, not `@State` (see `ViewState.swift`). From the macOS 27 SDK on, `@State` is a macro whose plugin only Xcode ships, so the Command Line Tools cannot build it.
