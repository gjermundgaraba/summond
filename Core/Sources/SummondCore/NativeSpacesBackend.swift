import CoreGraphics
import Foundation
import OSLog

/// macOS Mission Control Spaces: "here" is the active Space of the display
/// that owns the menu bar. Used whenever no window manager is managing
/// windows, including window managers built on native Spaces (yabai,
/// Amethyst), whose layouts live inside Spaces rather than replacing them.
struct NativeSpacesBackend: WorkspaceBackend {
  let name = "spaces"

  private let spaceMover: SpaceMover?
  private let logger: Logger

  init(spaceMover: SpaceMover?, logger: Logger) {
    self.spaceMover = spaceMover
    self.logger = logger
  }

  func windowsInCurrentWorkspace(of app: AppWindows) async -> [AppWindow]? {
    guard let spaceMover else {
      return []
    }

    let onActiveSpace = Set(spaceMover.windowsOnActiveSpace(app.windows.map(\.id)))
    return app.windows.filter { onActiveSpace.contains($0.id) }
  }

  func moveToCurrentWorkspace(_ app: AppWindows) async -> Bool {
    guard let spaceMover else {
      logger.warning("[spaces] SkyLight unavailable, cannot move windows between spaces")
      return false
    }

    return spaceMover.moveWindowsToActiveSpace(app.windows.map(\.id))
  }

  /// Activation already brings forward the app's windows on the active Space.
  func focus(_ window: AppWindow) async -> Bool {
    true
  }
}
