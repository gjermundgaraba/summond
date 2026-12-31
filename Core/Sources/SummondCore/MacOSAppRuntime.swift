import AppKit
import CoreGraphics
import Foundation
import OSLog

public struct InstalledAppResolver: AppResolver {
  public init() {}

  public func resolve(bundleID: String) -> AppIdentity? {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      return nil
    }

    return Self.identity(forApplicationURL: url)
  }

  public static func identity(forApplicationURL url: URL) -> AppIdentity? {
    let standardizedURL = url.standardizedFileURL
    guard let bundleIdentifier = Bundle(url: standardizedURL)?.bundleIdentifier else {
      return nil
    }

    return AppIdentity(
      bundleURL: standardizedURL,
      bundleIdentifier: bundleIdentifier
    )
  }
}

protocol MacOSAppRuntimeSystem: Sendable {
  func runningApplication(bundleIdentifier: String) -> RunningApplicationState?
  /// The process's normal-level windows on every Space, front to back.
  func windows(processID: pid_t) -> [AppWindow]
  func activateApplication(processID: pid_t) async -> Bool
  func launchApplication(identity: AppIdentity) async -> String?
  func openNewWindow(for identity: AppIdentity) async -> Bool
  func sleep(for duration: Duration) async throws
}

/// Opens apps for the configured window behaviors. The decision of what to do
/// (launch, activate, open a new window, move windows) lives here; what "the
/// current workspace" means comes from a `WorkspaceBackend`, chosen per
/// request so native Spaces and window managers share one flow.
public struct MacOSAppRuntime: AppRuntime {
  private static let windowPollInterval = Duration.milliseconds(100)
  // ponytail: 100 ms polling keeps a 3 s ceiling; restore AX events only if measured latency needs it.
  private static let newWindowPollAttempts = 31
  private static let movedWindowPollAttempts = 11
  private static let unknownWorkspaceReason = "could not determine the current workspace"

  private let system: any MacOSAppRuntimeSystem
  private let workspaces: any WorkspaceBackendSource
  private let logger: Logger
  private let verboseLogging: VerboseLoggingState

  public init(
    logger: Logger = SummondLoggers.opener,
    verboseLogging: VerboseLoggingState
  ) {
    let nativeSpaces = NativeSpacesBackend(
      spaceMover: SpaceMover(logger: SummondLoggers.spaces, verboseLogging: verboseLogging),
      logger: SummondLoggers.spaces
    )
    self.init(
      system: LiveMacOSAppRuntimeSystem(logger: logger),
      workspaces: WorkspaceBackendSelector(
        fallback: nativeSpaces,
        windowManagers: [
          SpacemanBackend.live(logger: SummondLoggers.workspaces, verboseLogging: verboseLogging)
        ]
      ),
      logger: logger,
      verboseLogging: verboseLogging
    )
  }

  init(
    system: any MacOSAppRuntimeSystem,
    workspaces: any WorkspaceBackendSource,
    logger: Logger = SummondLoggers.opener,
    verboseLogging: VerboseLoggingState = VerboseLoggingState()
  ) {
    self.system = system
    self.workspaces = workspaces
    self.logger = logger
    self.verboseLogging = verboseLogging
  }

  public func open(identity: AppIdentity, mode: AppOpenMode) async -> OpenAppResult {
    switch mode {
    case .launch:
      return await launch(identity)
    case .newWindow, .move:
      let backend: any WorkspaceBackend
      do {
        backend = try await workspaces.currentBackend()
      } catch {
        return .failed(reason: "\(error.windowManager) did not respond")
      }
      if verboseLogging.isEnabled {
        logger.debug("[runtime] using '\(backend.name, privacy: .public)' workspaces")
      }
      return mode == .newWindow
        ? await openInCurrentWorkspace(identity, backend: backend)
        : await moveToCurrentWorkspace(identity, backend: backend)
    }
  }

  private func openInCurrentWorkspace(
    _ identity: AppIdentity,
    backend: any WorkspaceBackend
  ) async -> OpenAppResult {
    guard let app = runningApp(identity) else {
      return await launch(identity)
    }

    guard let inView = await backend.windowsInCurrentWorkspace(of: windows(identity, app)) else {
      return .failed(reason: Self.unknownWorkspaceReason)
    }

    if let window = inView.first {
      return await activate(
        window, app: app, backend: backend, result: .activatedExistingWindow,
        failure: "failed to activate existing window")
    }

    guard await system.openNewWindow(for: identity) else {
      return .failed(reason: "dock menu failed")
    }

    let newWindow: AppWindow?
    do {
      newWindow = try await waitForWindowInCurrentWorkspace(
        identity, app: app, backend: backend, attempts: Self.newWindowPollAttempts)
    } catch {
      return .failed(reason: "cancelled while waiting for new window")
    }

    guard let newWindow else {
      return .failed(reason: "new window did not appear on current space")
    }

    return await activate(
      newWindow, app: app, backend: backend, result: .openedNewWindow,
      failure: "failed to activate app after opening new window")
  }

  private func moveToCurrentWorkspace(
    _ identity: AppIdentity,
    backend: any WorkspaceBackend
  ) async -> OpenAppResult {
    guard let app = runningApp(identity) else {
      return await launch(identity)
    }

    let appWindows = windows(identity, app)
    guard let inView = await backend.windowsInCurrentWorkspace(of: appWindows) else {
      return .failed(reason: Self.unknownWorkspaceReason)
    }

    if let window = inView.first {
      return await activate(
        window, app: app, backend: backend, result: .activatedExistingWindow,
        failure: "failed to activate existing window")
    }

    guard !appWindows.windows.isEmpty else {
      return await launch(identity)
    }

    guard await backend.moveToCurrentWorkspace(appWindows),
      let movedWindow = try? await waitForWindowInCurrentWorkspace(
        identity, app: app, backend: backend, attempts: Self.movedWindowPollAttempts)
    else {
      return .failed(reason: "failed to move windows to current space")
    }

    return await activate(
      movedWindow, app: app, backend: backend, result: .movedToCurrentSpace,
      failure: "failed to activate app after moving windows")
  }

  private func runningApp(_ identity: AppIdentity) -> RunningApplicationState? {
    guard
      let app = system.runningApplication(bundleIdentifier: identity.bundleIdentifier),
      !app.isTerminated
    else {
      return nil
    }

    return app
  }

  private func windows(_ identity: AppIdentity, _ app: RunningApplicationState) -> AppWindows {
    AppWindows(
      bundleIdentifier: identity.bundleIdentifier,
      processID: app.processID,
      isHidden: app.isHidden,
      windows: system.windows(processID: app.processID)
    )
  }

  /// Focuses `window` within its workspace, then activates the app, so
  /// activation lands on the current workspace's window rather than one
  /// elsewhere. Focus is best effort: the window is already in view, so a
  /// failed focus still activates rather than leaving the shortcut dead.
  private func activate(
    _ window: AppWindow,
    app: RunningApplicationState,
    backend: any WorkspaceBackend,
    result: OpenAppResult,
    failure: String
  ) async -> OpenAppResult {
    if !(await backend.focus(window)) {
      logger.warning(
        "[runtime] '\(backend.name, privacy: .public)' could not focus window \(window.id); activating anyway"
      )
    }

    guard await system.activateApplication(processID: app.processID) else {
      return .failed(reason: failure)
    }

    return result
  }

  private func waitForWindowInCurrentWorkspace(
    _ identity: AppIdentity,
    app: RunningApplicationState,
    backend: any WorkspaceBackend,
    attempts: Int
  ) async throws -> AppWindow? {
    for attempt in 0..<attempts {
      // An unreadable workspace is transient here: keep polling.
      if let window = await backend.windowsInCurrentWorkspace(of: windows(identity, app))?.first {
        return window
      }

      if attempt + 1 < attempts {
        try await system.sleep(for: Self.windowPollInterval)
      }
    }

    return nil
  }

  private func launch(_ identity: AppIdentity) async -> OpenAppResult {
    if let reason = await system.launchApplication(identity: identity) {
      return .failed(reason: reason)
    }

    return .launched
  }
}

struct LiveMacOSAppRuntimeSystem: MacOSAppRuntimeSystem {
  private let dockMenuOpener: DockMenuOpener
  private let logger: Logger

  init(logger: Logger = SummondLoggers.opener) {
    self.dockMenuOpener = DockMenuOpener(logger: logger)
    self.logger = logger
  }

  func runningApplication(bundleIdentifier: String) -> RunningApplicationState? {
    guard
      let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        .first
    else {
      return nil
    }

    return RunningApplicationState(
      processID: app.processIdentifier,
      isTerminated: app.isTerminated,
      isHidden: app.isHidden
    )
  }

  func windows(processID: pid_t) -> [AppWindow] {
    WindowServer.windows(ofProcess: processID)
  }

  func activateApplication(processID: pid_t) async -> Bool {
    guard let app = NSRunningApplication(processIdentifier: processID) else {
      logger.warning("[runtime] activateApplication: process \(processID) is no longer running")
      return false
    }

    let activated = await MainActor.run {
      app.activate(options: .activateAllWindows)
    }
    if !activated {
      logger.warning("[runtime] activateApplication: activation failed for process \(processID)")
    }
    return activated
  }

  func launchApplication(identity: AppIdentity) async -> String? {
    do {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        let configuration = NSWorkspace.OpenConfiguration()
        DispatchQueue.main.async {
          NSWorkspace.shared.openApplication(
            at: identity.bundleURL,
            configuration: configuration
          ) { _, error in
            if let error {
              continuation.resume(throwing: error)
            } else {
              continuation.resume()
            }
          }
        }
      }
      return nil
    } catch {
      return "failed to open '\(identity.bundleIdentifier)': \(error.localizedDescription)"
    }
  }

  func openNewWindow(for identity: AppIdentity) async -> Bool {
    await dockMenuOpener.openNewWindow(for: identity)
  }

  func sleep(for duration: Duration) async throws {
    try await Task.sleep(for: duration)
  }
}
