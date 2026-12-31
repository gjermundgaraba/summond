import CoreGraphics
import Foundation
import OSLog

/// Spaceman (https://github.com/anomalyco/spaceman), a tiling window manager
/// with virtual workspaces: each display keeps one macOS Space, and windows of
/// hidden workspaces are parked just off-screen. "Here" is the workspace shown
/// on the display the user is working on.
///
/// Workspace membership is read from window geometry rather than Spaceman's
/// workspace numbers: with `per_display_workspaces`, Spaceman reports the
/// same number for each display's workspace, while a window's position always
/// says which display shows it, and parked windows sit off every display.
/// A hidden (Cmd-H) app's windows count when their frames say they are here,
/// even though the window server reports them off-screen.
/// Spaceman is asked only to move and focus windows, and which workspace each
/// display shows.
struct SpacemanBackend: WindowManagerWorkspaceBackend {
  let name = "spaceman"

  private static let focusPollAttempts = 20
  private static let focusPollInterval = Duration.milliseconds(50)

  private let control: any SpacemanControlChannel
  private let windowFrame: @Sendable (CGWindowID) -> CGRect?
  private let cursorLocation: @Sendable () -> CGPoint?
  private let sleep: @Sendable (Duration) async throws -> Void
  private let logger: Logger
  private let verboseLogging: VerboseLoggingState

  init(
    control: any SpacemanControlChannel,
    windowFrame: @escaping @Sendable (CGWindowID) -> CGRect?,
    cursorLocation: @escaping @Sendable () -> CGPoint?,
    sleep: @escaping @Sendable (Duration) async throws -> Void,
    logger: Logger,
    verboseLogging: VerboseLoggingState
  ) {
    self.control = control
    self.windowFrame = windowFrame
    self.cursorLocation = cursorLocation
    self.sleep = sleep
    self.logger = logger
    self.verboseLogging = verboseLogging
  }

  static func live(logger: Logger, verboseLogging: VerboseLoggingState) -> SpacemanBackend {
    SpacemanBackend(
      control: SpacemanControlClient(),
      windowFrame: WindowServer.frame(ofWindow:),
      cursorLocation: { CGEvent(source: nil)?.location },
      sleep: { try await Task.sleep(for: $0) },
      logger: logger,
      verboseLogging: verboseLogging
    )
  }

  func state() async -> WindowManagerState {
    let payload: String
    switch await control.send("status") {
    case .success(let reply):
      payload = reply
    case .failure(.unavailable):
      // Nothing accepts connections on the socket: Spaceman is not running.
      return .inactive
    case .failure(let error):
      logger.warning(
        "[spaceman] status request failed: \(String(describing: error), privacy: .public)")
      return .unresponsive
    }

    guard let status = try? JSONDecoder().decode(SpacemanStatus.self, from: Data(payload.utf8))
    else {
      logger.warning("[spaceman] could not decode status reply")
      return .unresponsive
    }

    // Paused Spaceman restores every parked window and leaves layout to macOS.
    return status.mode == SpacemanStatus.managingMode ? .managing : .inactive
  }

  func windowsInCurrentWorkspace(of app: AppWindows) async -> [AppWindow]? {
    guard let state = await debugState(), let display = currentDisplay(in: state) else {
      return nil
    }

    // Parked windows sit off every display; windows on other Spaces are off
    // screen unless the app is merely hidden.
    let inView = app.windows.filter {
      ($0.isOnScreen || app.isHidden) && display.frame.contains($0.frame.center)
    }
    // Prefer the window Spaceman already focuses; otherwise keep the window
    // server's front-to-back order.
    guard let focusedID = state.focused?.windowID,
      let focusedIndex = inView.firstIndex(where: { $0.id == focusedID })
    else {
      return inView
    }

    var ordered = inView
    ordered.insert(ordered.remove(at: focusedIndex), at: 0)
    return ordered
  }

  func moveToCurrentWorkspace(_ app: AppWindows) async -> Bool {
    guard let state = await debugState(), let display = currentDisplay(in: state) else {
      return false
    }

    guard Self.isCommandArgument(app.bundleIdentifier) else {
      logger.warning("[spaceman] bundle identifier cannot be sent as a command argument")
      return false
    }

    return await run("move-app \(app.bundleIdentifier) \(display.workspace.argument)")
  }

  func focus(_ window: AppWindow) async -> Bool {
    guard let state = await debugState() else {
      return false
    }

    if state.focused?.windowID == window.id {
      return true
    }

    // Spaceman can only focus windows it manages. Windows it ignores never
    // belong to a hidden workspace, so plain activation cannot leave this one.
    guard state.managedWindowIDs.contains(window.id) else {
      return true
    }

    guard
      let display = state.displays.first(where: { $0.frame.contains(window.frame.center) })
        ?? currentDisplay(in: state)
    else {
      return false
    }

    // Spaceman focuses the window itself so it can keep focus-follow from
    // switching to whichever workspace holds the app's previous key window.
    guard await run("switch-target \(display.workspace.argument) --window \(window.id)") else {
      return false
    }

    return await waitForFocus(on: window.id)
  }

  /// The display the user is working on: the one showing the focused window,
  /// else the one under the pointer.
  func currentDisplay(in state: SpacemanDebugState) -> SpacemanDebugState.Display? {
    if state.displays.count == 1 {
      return state.displays[0]
    }

    if let focused = state.focused,
      let frame = windowFrame(focused.windowID),
      let display = state.displays.first(where: { $0.frame.contains(frame.center) })
    {
      return display
    }

    // Display frames exclude the menu bar, so the nearest display (rather
    // than the containing one) also covers a pointer resting in the menu bar.
    if let cursor = cursorLocation() {
      return state.displays.min { $0.frame.distance(to: cursor) < $1.frame.distance(to: cursor) }
    }

    return state.displays.first
  }

  private func waitForFocus(on windowID: CGWindowID) async -> Bool {
    for attempt in 0..<Self.focusPollAttempts {
      if await debugState()?.focused?.windowID == windowID {
        return true
      }
      if attempt + 1 < Self.focusPollAttempts {
        do {
          try await sleep(Self.focusPollInterval)
        } catch {
          return false
        }
      }
    }

    logger.warning("[spaceman] window \(windowID) did not take focus")
    return false
  }

  private func debugState() async -> SpacemanDebugState? {
    switch await control.send("debug") {
    case .success(let payload):
      do {
        return try JSONDecoder().decode(SpacemanDebugState.self, from: Data(payload.utf8))
      } catch {
        logger.warning("[spaceman] could not decode debug reply: \(error, privacy: .public)")
        return nil
      }
    case .failure(let error):
      logger.warning(
        "[spaceman] debug request failed: \(String(describing: error), privacy: .public)")
      return nil
    }
  }

  private func run(_ command: String) async -> Bool {
    switch await control.send(command) {
    case .success(let reply):
      if verboseLogging.isEnabled {
        logger.debug(
          "[spaceman] '\(command, privacy: .private)': \(reply, privacy: .public)")
      }
      return true
    case .failure(let error):
      logger.warning(
        "[spaceman] '\(command, privacy: .private)' failed: \(String(describing: error), privacy: .public)"
      )
      return false
    }
  }

  private static func isCommandArgument(_ value: String) -> Bool {
    !value.isEmpty && !value.contains(where: \.isWhitespace)
  }
}

struct SpacemanStatus: Decodable, Equatable {
  static let managingMode = "automatic"

  let mode: String
}

/// The subset of `spaceman ctl debug` Summond relies on. Decoding ignores
/// every other field so unrelated changes to that diagnostic output do not
/// break integration.
struct SpacemanDebugState: Decodable, Equatable {
  struct WindowReference: Decodable, Equatable {
    let windowID: CGWindowID

    private enum CodingKeys: String, CodingKey {
      case windowID = "window_id"
    }
  }

  struct Display: Decodable, Equatable {
    let id: String
    let frame: CGRect
    let workspace: SpacemanWorkspace

    private enum CodingKeys: String, CodingKey {
      case id, frame, workspace
    }

    private struct Rect: Decodable {
      let x: Double
      let y: Double
      let width: Double
      let height: Double
    }

    init(id: String, frame: CGRect, workspace: SpacemanWorkspace) {
      self.id = id
      self.frame = frame
      self.workspace = workspace
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      let rect = try container.decode(Rect.self, forKey: .frame)
      self.init(
        id: try container.decode(String.self, forKey: .id),
        frame: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height),
        workspace: try container.decode(SpacemanWorkspace.self, forKey: .workspace)
      )
    }
  }

  struct Entry: Decodable, Equatable {
    let window: WindowReference
  }

  /// Spaceman's focused window, in any app.
  let focused: WindowReference?
  /// Each attached display, in global top-left coordinates excluding the
  /// menu bar, with the workspace it shows.
  let displays: [Display]
  /// Tiles of the shown workspaces.
  let tiles: [Entry]
  /// Floating windows of every workspace.
  let floating: [Entry]

  /// Windows `switch-target --window` can focus on a shown workspace.
  var managedWindowIDs: Set<CGWindowID> {
    Set((tiles + floating).map(\.window.windowID))
  }
}

/// A Spaceman workspace: numbered `1`–`10` (JSON number) or named `A`–`Z`
/// (JSON string). Commands take the same spelling.
struct SpacemanWorkspace: Decodable, Equatable {
  let argument: String

  init(argument: String) {
    self.argument = argument
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let number = try? container.decode(Int.self) {
      argument = String(number)
    } else {
      let name = try container.decode(String.self)
      guard name.count == 1, name.allSatisfy(\.isLetter) else {
        throw DecodingError.dataCorruptedError(
          in: container, debugDescription: "unexpected workspace name '\(name)'")
      }
      argument = name
    }
  }
}

extension CGRect {
  fileprivate var center: CGPoint {
    CGPoint(x: midX, y: midY)
  }

  fileprivate func distance(to point: CGPoint) -> CGFloat {
    let dx = max(minX - point.x, 0, point.x - maxX)
    let dy = max(minY - point.y, 0, point.y - maxY)
    return (dx * dx + dy * dy).squareRoot()
  }
}
