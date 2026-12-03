import SwiftUI

/// The macOS 27 SDK declares `@State` as a macro whose plugin ships only with Xcode.
/// This alias resolves to the classic `State` property wrapper so the app builds with
/// the Command Line Tools alone.
typealias ViewState = SwiftUI.State
