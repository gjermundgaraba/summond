import CoreGraphics
import Foundation

/// One normal-level (layer 0) window of a running app, as the window server
/// reports it across every Space.
struct AppWindow: Sendable, Equatable {
  let id: CGWindowID
  /// Window-server bounds in global display coordinates (top-left origin).
  let frame: CGRect
  /// Whether the window server draws the window on a Space currently shown on
  /// some display. False for windows on other Spaces, minimized windows, and
  /// hidden apps (whose windows keep their frames); true for windows a window
  /// manager parked off-screen.
  let isOnScreen: Bool
}

/// A running app and every window it currently owns.
struct AppWindows: Sendable, Equatable {
  let bundleIdentifier: String
  let processID: pid_t
  /// Hidden with Cmd-H. Activating the app unhides it.
  let isHidden: Bool
  let windows: [AppWindow]
}

/// Where the user's windows live, and what "here" means for the window behaviors.
///
/// Without a window manager this is macOS Mission Control Spaces. Window
/// managers that keep their own virtual workspaces (hiding other workspaces'
/// windows off-screen on a single Space) supply their own backend so New
/// Window and Move Here act on the workspace the user is looking at.
protocol WorkspaceBackend: Sendable {
  /// Short identifier used in logs.
  var name: String { get }

  /// The app's windows in the workspace the user is looking at, most
  /// suitable focus target first. Empty when it has none there; `nil` when
  /// the backend cannot tell right now.
  func windowsInCurrentWorkspace(of app: AppWindows) async -> [AppWindow]?

  /// Requests that the app's windows move to the current workspace. Returns
  /// whether the request was accepted; the caller waits for the windows.
  func moveToCurrentWorkspace(_ app: AppWindows) async -> Bool

  /// Makes `window` the window that activating its app brings forward, so
  /// activation does not take the user to another workspace. Best effort:
  /// returns whether that is known to have happened.
  func focus(_ window: AppWindow) async -> Bool
}

/// A window manager that is running but did not answer well enough to tell
/// whether it is managing windows. Falling back to native Spaces then would
/// count its hidden-workspace windows as here, so the request fails instead.
struct WorkspaceBackendUnavailable: Error, Equatable, Sendable {
  let windowManager: String
}

/// Supplies the backend to use for one app-open request.
protocol WorkspaceBackendSource: Sendable {
  func currentBackend() async throws(WorkspaceBackendUnavailable) -> any WorkspaceBackend
}

/// Whether a window manager currently replaces Spaces with its own workspaces.
enum WindowManagerState: Sendable, Equatable {
  /// Running and managing windows: its backend decides what "here" means.
  case managing
  /// Not running, or running without managing windows (for example paused).
  case inactive
  /// Running, but it did not answer the state query usefully.
  case unresponsive
}

/// A third-party window manager that replaces Spaces with its own workspaces
/// while it runs.
protocol WindowManagerWorkspaceBackend: WorkspaceBackend {
  /// Cheap enough to ask on every shortcut press.
  func state() async -> WindowManagerState
}

/// Chooses per request so starting, pausing, or quitting a window manager
/// takes effect on the next shortcut without restarting the agent.
struct WorkspaceBackendSelector: WorkspaceBackendSource {
  private let fallback: any WorkspaceBackend
  private let windowManagers: [any WindowManagerWorkspaceBackend]

  init(
    fallback: any WorkspaceBackend,
    windowManagers: [any WindowManagerWorkspaceBackend]
  ) {
    self.fallback = fallback
    self.windowManagers = windowManagers
  }

  func currentBackend() async throws(WorkspaceBackendUnavailable) -> any WorkspaceBackend {
    for windowManager in windowManagers {
      switch await windowManager.state() {
      case .managing:
        return windowManager
      case .unresponsive:
        throw WorkspaceBackendUnavailable(windowManager: windowManager.name)
      case .inactive:
        continue
      }
    }
    return fallback
  }
}
