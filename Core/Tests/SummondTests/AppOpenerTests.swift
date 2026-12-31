import Foundation
import Testing

@testable import SummondCore

@Suite("Dock menu opener")
struct DockMenuOpenerTests {
  @Test("Matches a title-only New Window item")
  func matchesTitleOnlyNewWindowItem() {
    #expect(
      DockMenuOpener.matchesNewWindowItem(
        title: "New Window", command: nil, modifiers: nil
      ))
  }

  @Test("Treats an indeterminate AX action as possibly completed")
  func acceptsCannotCompleteAction() {
    #expect(DockMenuOpener.actionMayHaveCompleted(.cannotComplete))
  }
}

@Suite("App opener")
struct AppOpenerTests {
  @Test("Open requests are deduped by bundle ID while in flight")
  func openRequestsAreDedupedByBundleID() async throws {
    let runtime = TestAppRuntime()
    runtime.suspendNextOpen()
    let opener = AppOpener(runtime: runtime, verboseLogging: VerboseLoggingState())
    let first = try makeCompiledBinding(bundleID: "com.apple.safari", mode: .launch)
    let second = try makeCompiledBinding(key: "f6", bundleID: "com.apple.safari", mode: .launch)

    let firstOpen = Task { await opener.open(first) }
    #expect(await runtime.waitForPendingOpen())
    await opener.open(second)

    #expect(runtime.openCount() == 1)

    runtime.completeOpen(with: .launched)
    await firstOpen.value

    await opener.open(second)
    #expect(runtime.openCount() == 2)
  }

  @Test("Failed opens clear in-flight bundle IDs")
  func failedOpensClearInFlightBundleIDs() async throws {
    let runtime = TestAppRuntime()
    runtime.suspendNextOpen()
    let opener = AppOpener(runtime: runtime, verboseLogging: VerboseLoggingState())
    let binding = try makeCompiledBinding(bundleID: "com.apple.safari", mode: .launch)

    let firstOpen = Task { await opener.open(binding) }
    #expect(await runtime.waitForPendingOpen())

    runtime.completeOpen(with: .failed(reason: "boom"))
    await firstOpen.value

    await opener.open(binding)
    #expect(runtime.openCount() == 2)
  }
}

@Suite("macOS app runtime")
struct MacOSAppRuntimeTests {
  let system = TestMacOSAppRuntimeSystem()
  let workspace = TestWorkspaceBackend()

  var runtime: MacOSAppRuntime {
    MacOSAppRuntime(system: system, workspaces: workspace)
  }

  @Test("Launch mode launches the app")
  func launchModeLaunchesTheApp() async {
    let result = await runtime.open(identity: makeIdentity(), mode: .launch)

    #expect(result == .launched)
    #expect(system.launchRequests() == ["com.apple.safari"])
    #expect(system.newWindowRequests().isEmpty)
    #expect(system.activatedProcessIDs().isEmpty)
  }

  @Test("New-window mode focuses a window in the current workspace without opening a new one")
  func newWindowActivatesExistingWindow() async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7, 8], for: 42)
    workspace.setInView([8])

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .activatedExistingWindow)
    #expect(system.launchRequests().isEmpty)
    #expect(system.newWindowRequests().isEmpty)
    #expect(workspace.focusRequests() == [8])
    #expect(system.activatedProcessIDs() == [42])
  }

  @Test("New-window mode fails when activating an existing window fails")
  func newWindowFailsWhenExistingWindowActivationFails() async {
    system.setRunningApp(processID: 42)
    workspace.setInView([7])
    system.setActivationSuccess(false)

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .failed(reason: "failed to activate existing window"))
    #expect(system.launchRequests().isEmpty)
    #expect(system.newWindowRequests().isEmpty)
    #expect(system.activatedProcessIDs() == [42])
  }

  @Test("New-window mode still activates when the workspace cannot focus the window")
  func newWindowActivatesWhenFocusFails() async {
    system.setRunningApp(processID: 42)
    workspace.setInView([7])
    workspace.setFocusSuccess(false)

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .activatedExistingWindow)
    #expect(workspace.focusRequests() == [7])
    #expect(system.activatedProcessIDs() == [42])
  }

  @Test("New-window mode opens nothing when the current workspace cannot be read")
  func newWindowFailsWhenWorkspaceIsUnknown() async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7], for: 42)
    workspace.setInView(nil)

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .failed(reason: "could not determine the current workspace"))
    #expect(system.newWindowRequests().isEmpty)
    #expect(system.activatedProcessIDs().isEmpty)
  }

  @Test("New-window mode keeps waiting through an unreadable workspace")
  func newWindowWaitsThroughUnknownWorkspace() async {
    system.setRunningApp(processID: 42)
    workspace.setInView([], nil, [9])

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .openedNewWindow)
    #expect(workspace.focusRequests() == [9])
  }

  @Test("New-window mode opens a window when the app has none in the current workspace")
  func newWindowRequestsNewWindowWhenNeeded() async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7], for: 42)
    workspace.setInView([], [], [9])

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .openedNewWindow)
    #expect(system.launchRequests().isEmpty)
    #expect(system.newWindowRequests() == ["com.apple.safari"])
    #expect(system.sleeps() == 1)
    #expect(workspace.focusRequests() == [9])
    #expect(system.activatedProcessIDs() == [42])
  }

  @Test("New-window mode fails when activation after opening a new window fails")
  func newWindowFailsWhenNewWindowActivationFails() async {
    system.setRunningApp(processID: 42)
    workspace.setInView([], [9])
    system.setActivationSuccess(false)

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .failed(reason: "failed to activate app after opening new window"))
    #expect(system.launchRequests().isEmpty)
    #expect(system.newWindowRequests() == ["com.apple.safari"])
    #expect(system.activatedProcessIDs() == [42])
  }

  @Test("New-window mode launches when the app is not running")
  func newWindowLaunchesWhenAppIsNotRunning() async {
    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .launched)
    #expect(system.launchRequests() == ["com.apple.safari"])
    #expect(system.newWindowRequests().isEmpty)
  }

  @Test("New-window mode fails when the Dock menu cannot open a window")
  func newWindowFailsWhenDockMenuFails() async {
    system.setRunningApp(processID: 42)
    system.setOpenNewWindowSuccess(false)

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .failed(reason: "dock menu failed"))
    #expect(system.activatedProcessIDs().isEmpty)
  }

  @Test("New-window mode fails when a new window never appears")
  func newWindowFailsWhenNewWindowDoesNotAppear() async {
    system.setRunningApp(processID: 42)

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .failed(reason: "new window did not appear on current space"))
    #expect(system.newWindowRequests() == ["com.apple.safari"])
    #expect(system.sleeps() == 30)
    #expect(system.activatedProcessIDs().isEmpty)
  }

  @Test("New-window mode fails when waiting for a new window is cancelled")
  func newWindowFailsWhenWaitIsCancelled() async {
    struct WaitCancelled: Error {}

    system.setRunningApp(processID: 42)
    system.setSleepError(WaitCancelled())

    let result = await runtime.open(identity: makeIdentity(), mode: .newWindow)

    #expect(result == .failed(reason: "cancelled while waiting for new window"))
    #expect(system.newWindowRequests() == ["com.apple.safari"])
    #expect(system.activatedProcessIDs().isEmpty)
  }

  @Test("Move mode launches when the app is not running")
  func moveLaunchesWhenAppIsNotRunning() async {
    let result = await runtime.open(identity: makeIdentity(), mode: .move)

    #expect(result == .launched)
    #expect(system.launchRequests() == ["com.apple.safari"])
    #expect(workspace.moveRequests().isEmpty)
  }

  @Test("Move mode focuses a window in the current workspace without moving anything")
  func moveActivatesExistingWindowInCurrentWorkspace() async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7], for: 42)
    workspace.setInView([7])

    let result = await runtime.open(identity: makeIdentity(), mode: .move)

    #expect(result == .activatedExistingWindow)
    #expect(system.launchRequests().isEmpty)
    #expect(workspace.moveRequests().isEmpty)
    #expect(workspace.focusRequests() == [7])
    #expect(system.activatedProcessIDs() == [42])
  }

  @Test("Move mode moves windows from another workspace, then focuses one and activates the app")
  func moveMovesWindowsFromAnotherWorkspace() async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7, 8], for: 42)
    workspace.setInView([], [], [8, 7])

    let result = await runtime.open(identity: makeIdentity(), mode: .move)

    #expect(result == .movedToCurrentSpace)
    #expect(system.launchRequests().isEmpty)
    #expect(system.newWindowRequests().isEmpty)
    #expect(workspace.moveRequests() == [[7, 8]])
    #expect(workspace.focusRequests() == [8])
    #expect(system.activatedProcessIDs() == [42])
  }

  @Test("Move mode moves nothing when the current workspace cannot be read")
  func moveFailsWhenWorkspaceIsUnknown() async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7], for: 42)
    workspace.setInView(nil)

    let result = await runtime.open(identity: makeIdentity(), mode: .move)

    #expect(result == .failed(reason: "could not determine the current workspace"))
    #expect(workspace.moveRequests().isEmpty)
    #expect(system.activatedProcessIDs().isEmpty)
  }

  @Test(
    "New-window and move modes act on nothing when the window manager does not respond",
    arguments: [AppOpenMode.newWindow, .move])
  func unresponsiveWindowManagerFailsRequest(mode: AppOpenMode) async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7], for: 42)
    workspace.setUnavailable(true)

    let result = await runtime.open(identity: makeIdentity(), mode: mode)

    #expect(result == .failed(reason: "test did not respond"))
    #expect(system.newWindowRequests().isEmpty)
    #expect(workspace.moveRequests().isEmpty)
    #expect(system.activatedProcessIDs().isEmpty)
  }

  @Test("Move mode launches when the app is running without windows")
  func moveLaunchesWhenAppHasNoWindows() async {
    system.setRunningApp(processID: 42)

    let result = await runtime.open(identity: makeIdentity(), mode: .move)

    #expect(result == .launched)
    #expect(system.launchRequests() == ["com.apple.safari"])
    #expect(workspace.moveRequests().isEmpty)
  }

  @Test("Move mode fails when the workspace rejects the move")
  func moveFailsWhenMovingWindowsFails() async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7], for: 42)
    workspace.setMoveSuccess(false)

    let result = await runtime.open(identity: makeIdentity(), mode: .move)

    #expect(result == .failed(reason: "failed to move windows to current space"))
    #expect(workspace.moveRequests() == [[7]])
    #expect(system.activatedProcessIDs().isEmpty)
  }

  @Test("Move mode fails when moved windows never reach the current workspace")
  func moveFailsWhenMovedWindowsDoNotArrive() async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7], for: 42)

    let result = await runtime.open(identity: makeIdentity(), mode: .move)

    #expect(result == .failed(reason: "failed to move windows to current space"))
    #expect(system.sleeps() == 10)
    #expect(system.activatedProcessIDs().isEmpty)
  }

  @Test("Move mode fails when activation after moving windows fails")
  func moveFailsWhenActivationAfterMoveFails() async {
    system.setRunningApp(processID: 42)
    system.setWindowIDs([7], for: 42)
    workspace.setInView([], [7])
    system.setActivationSuccess(false)

    let result = await runtime.open(identity: makeIdentity(), mode: .move)

    #expect(result == .failed(reason: "failed to activate app after moving windows"))
    #expect(workspace.moveRequests() == [[7]])
    #expect(system.activatedProcessIDs() == [42])
  }
}

@Suite("Workspace backend selector")
struct WorkspaceBackendSelectorTests {
  final class TestWindowManager: @unchecked Sendable, WindowManagerWorkspaceBackend {
    let name: String
    let managementState: WindowManagerState

    init(name: String, state: WindowManagerState) {
      self.name = name
      self.managementState = state
    }

    func state() async -> WindowManagerState { managementState }
    func windowsInCurrentWorkspace(of app: AppWindows) async -> [AppWindow]? { [] }
    func moveToCurrentWorkspace(_ app: AppWindows) async -> Bool { false }
    func focus(_ window: AppWindow) async -> Bool { false }
  }

  @Test("Uses the first window manager that is managing windows")
  func usesFirstManagingWindowManager() async throws {
    let selector = WorkspaceBackendSelector(
      fallback: TestWorkspaceBackend(),
      windowManagers: [
        TestWindowManager(name: "idle", state: .inactive),
        TestWindowManager(name: "active", state: .managing),
        TestWindowManager(name: "later", state: .managing),
      ]
    )

    #expect(try await selector.currentBackend().name == "active")
  }

  @Test("Falls back to native Spaces when no window manager is managing windows")
  func fallsBackWhenNoWindowManagerIsActive() async throws {
    let selector = WorkspaceBackendSelector(
      fallback: TestWorkspaceBackend(),
      windowManagers: [TestWindowManager(name: "paused", state: .inactive)]
    )

    #expect(try await selector.currentBackend().name == "test")
  }

  @Test("An unresponsive window manager fails selection instead of falling back")
  func unresponsiveWindowManagerFailsSelection() async {
    let selector = WorkspaceBackendSelector(
      fallback: TestWorkspaceBackend(),
      windowManagers: [TestWindowManager(name: "spaceman", state: .unresponsive)]
    )

    await #expect(throws: WorkspaceBackendUnavailable(windowManager: "spaceman")) {
      try await selector.currentBackend()
    }
  }
}

@Suite("Installed app resolver")
struct InstalledAppResolverTests {
  @Test("Uses the bundle metadata bundle identifier")
  func usesBundleMetadataBundleIdentifier() throws {
    let bundleURL = try makeTestApplicationBundle()
    defer { try? FileManager.default.removeItem(at: bundleURL.deletingLastPathComponent()) }

    let identity = InstalledAppResolver.identity(forApplicationURL: bundleURL)

    #expect(identity?.bundleURL == bundleURL.standardizedFileURL)
    #expect(identity?.bundleIdentifier == "com.apple.Safari")
  }
}

private func makeTestApplicationBundle() throws -> URL {
  let baseDirectory =
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let bundleURL = baseDirectory.appendingPathComponent("Safari.app")
  let contentsURL = bundleURL.appendingPathComponent("Contents")
  let infoPlistURL = contentsURL.appendingPathComponent("Info.plist")

  try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

  let infoPlist = ["CFBundleIdentifier": "com.apple.Safari"]
  let plistData = try PropertyListSerialization.data(
    fromPropertyList: infoPlist,
    format: .xml,
    options: 0
  )
  try plistData.write(to: infoPlistURL)

  return bundleURL
}
