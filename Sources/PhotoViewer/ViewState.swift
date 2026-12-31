import SwiftUI

/// SwiftUI's `State` property wrapper, used as `@ViewState` instead of `@State`.
///
/// From the macOS 27 SDK on, the attribute `@State` resolves to a macro whose
/// plugin ships only with Xcode, so the Command Line Tools cannot build it.
/// Spelling the property wrapper through a typealias skips the macro and keeps
/// the app buildable with the Command Line Tools alone.
typealias ViewState = SwiftUI.State
