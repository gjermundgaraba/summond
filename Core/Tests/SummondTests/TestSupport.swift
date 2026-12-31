import CoreGraphics
import Foundation

@testable import SummondCore

final class TestAppRuntime: @unchecked Sendable, AppRuntime {
  private let lock = NSLock()
  private var shouldSuspendNextOpen = false
  private var shouldCancelPendingOpen = false
  private var pendingOpenContinuation: CheckedContinuation<OpenAppResult, Never>?
  private var openRequests: [(bundleID: String, mode: AppOpenMode)] = []

  func suspendNextOpen() {
    lock.withLock {
      shouldSuspendNextOpen = true
    }
  }

  func open(identity: AppIdentity, mode: AppOpenMode) async -> OpenAppResult {
    let suspended = lock.withLock { () -> Bool in
      openRequests.append((identity.bundleIdentifier, mode))
      let value = shouldSuspendNextOpen
      shouldSuspendNextOpen = false
      return value
    }

    if suspended {
      return await withCheckedContinuation { continuation in
        let shouldSuspend = lock.withLock { () -> Bool in
          if shouldCancelPendingOpen {
            shouldCancelPendingOpen = false
            return false
          }
          pendingOpenContinuation = continuation
          return true
        }
        if !shouldSuspend {
          continuation.resume(returning: .failed(reason: "test wait timed out"))
        }
      }
    }

    return .launched
  }

  func completeOpen(with result: OpenAppResult) {
    let continuation = lock.withLock { () -> CheckedContinuation<OpenAppResult, Never>? in
      let continuation = pendingOpenContinuation
      pendingOpenContinuation = nil
      return continuation
    }
    continuation?.resume(returning: result)
  }

  func waitForPendingOpen() async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
      if lock.withLock({ pendingOpenContinuation != nil }) {
        return true
      }
      try? await Task.sleep(for: .milliseconds(2))
    }

    let continuation = lock.withLock { () -> CheckedContinuation<OpenAppResult, Never>? in
      shouldCancelPendingOpen = true
      let continuation = pendingOpenContinuation
      pendingOpenContinuation = nil
      return continuation
    }
    continuation?.resume(returning: .failed(reason: "test wait timed out"))
    return false
  }

  func openCount() -> Int {
    lock.withLock { openRequests.count }
  }
}

final class TestMacOSAppRuntimeSystem: @unchecked Sendable, MacOSAppRuntimeSystem {
  private let lock = NSLock()
  private var runningApps: [String: RunningApplicationState] = [:]
  private var windowsByPID: [pid_t: [AppWindow]] = [:]
  private var launchResults: [String: String?] = [:]
  private var activationSuccess = true
  private var newWindowSuccess = true
  private var sleepError: Error?
  private var launchLog: [String] = []
  private var activatedProcessIDLog: [pid_t] = []
  private var newWindowRequestLog: [String] = []
  private var sleepCount = 0

  func setRunningApp(
    bundleID: String = "com.apple.safari",
    processID: pid_t,
    isTerminated: Bool = false
  ) {
    lock.withLock {
      runningApps[bundleID] = RunningApplicationState(
        processID: processID, isTerminated: isTerminated)
    }
  }

  func setWindowIDs(_ windowIDs: [CGWindowID], for processID: pid_t) {
    lock.withLock {
      windowsByPID[processID] = windowIDs.map(makeWindow)
    }
  }

  func setLaunchResult(for bundleID: String, error: String?) {
    lock.withLock {
      launchResults[bundleID] = error
    }
  }

  func setActivationSuccess(_ value: Bool) {
    lock.withLock {
      activationSuccess = value
    }
  }

  func setOpenNewWindowSuccess(_ value: Bool) {
    lock.withLock {
      newWindowSuccess = value
    }
  }

  func setSleepError(_ error: Error) {
    lock.withLock {
      sleepError = error
    }
  }

  func runningApplication(bundleIdentifier: String) -> RunningApplicationState? {
    lock.withLock { runningApps[bundleIdentifier] }
  }

  func windows(processID: pid_t) -> [AppWindow] {
    lock.withLock { windowsByPID[processID] ?? [] }
  }

  func activateApplication(processID: pid_t) async -> Bool {
    lock.withLock {
      activatedProcessIDLog.append(processID)
      return activationSuccess
    }
  }

  func launchApplication(identity: AppIdentity) async -> String? {
    lock.withLock {
      launchLog.append(identity.bundleIdentifier)
      return launchResults[identity.bundleIdentifier] ?? nil
    }
  }

  func openNewWindow(for identity: AppIdentity) async -> Bool {
    lock.withLock {
      newWindowRequestLog.append(identity.bundleIdentifier)
      return newWindowSuccess
    }
  }

  func sleep(for duration: Duration) async throws {
    let error = lock.withLock { () -> Error? in
      sleepCount += 1
      return sleepError
    }
    if let error {
      throw error
    }
  }

  func launchRequests() -> [String] {
    lock.withLock { launchLog }
  }

  func activatedProcessIDs() -> [pid_t] {
    lock.withLock { activatedProcessIDLog }
  }

  func newWindowRequests() -> [String] {
    lock.withLock { newWindowRequestLog }
  }

  func sleeps() -> Int {
    lock.withLock { sleepCount }
  }
}

/// Answers "which windows are in the current workspace" from a script: each
/// query takes the next answer, and the last answer repeats. A `nil` answer
/// means the backend cannot tell.
final class TestWorkspaceBackend: @unchecked Sendable, WorkspaceBackend, WorkspaceBackendSource {
  let name = "test"

  private let lock = NSLock()
  private var inViewAnswers: [[CGWindowID]?] = [[]]
  private var inViewQueries = 0
  private var moveSuccess = true
  private var focusSuccess = true
  private var moveRequestLog: [[CGWindowID]] = []
  private var focusRequestLog: [CGWindowID] = []
  private var unavailable = false

  func setInView(_ answers: [CGWindowID]?...) {
    lock.withLock {
      inViewAnswers = answers.isEmpty ? [[]] : answers
      inViewQueries = 0
    }
  }

  func setMoveSuccess(_ value: Bool) {
    lock.withLock {
      moveSuccess = value
    }
  }

  /// Makes backend selection fail as if a window manager did not respond.
  func setUnavailable(_ value: Bool) {
    lock.withLock {
      unavailable = value
    }
  }

  func setFocusSuccess(_ value: Bool) {
    lock.withLock {
      focusSuccess = value
    }
  }

  func currentBackend() async throws(WorkspaceBackendUnavailable) -> any WorkspaceBackend {
    if lock.withLock({ unavailable }) {
      throw WorkspaceBackendUnavailable(windowManager: "test")
    }
    return self
  }

  func windowsInCurrentWorkspace(of app: AppWindows) async -> [AppWindow]? {
    lock.withLock {
      let answer = inViewAnswers[min(inViewQueries, inViewAnswers.count - 1)]
      inViewQueries += 1
      return answer?.map(makeWindow)
    }
  }

  func moveToCurrentWorkspace(_ app: AppWindows) async -> Bool {
    lock.withLock {
      moveRequestLog.append(app.windows.map(\.id))
      return moveSuccess
    }
  }

  func focus(_ window: AppWindow) async -> Bool {
    lock.withLock {
      focusRequestLog.append(window.id)
      return focusSuccess
    }
  }

  func moveRequests() -> [[CGWindowID]] {
    lock.withLock { moveRequestLog }
  }

  func focusRequests() -> [CGWindowID] {
    lock.withLock { focusRequestLog }
  }
}

func makeWindow(_ id: CGWindowID) -> AppWindow {
  AppWindow(id: id, frame: CGRect(x: 100, y: 100, width: 800, height: 600), isOnScreen: true)
}

struct TestAppResolver: AppResolver {
  let appsByBundleID: [String: AppIdentity]

  func resolve(bundleID: String) -> AppIdentity? {
    appsByBundleID[bundleID]
  }
}

func makeBinding(
  key: String = "f5",
  mods: [String] = [],
  bundleID: String = "com.apple.safari",
  mode: AppOpenMode = .launch
) throws -> StoredBinding {
  StoredBinding(
    shortcut: Shortcut(key: key, mods: mods),
    target: try AppTarget(bundleID: bundleID, mode: mode)
  )
}

func makeIdentity(bundleID: String = "com.apple.safari") -> AppIdentity {
  AppIdentity(
    bundleURL: URL(fileURLWithPath: "/Applications/\(bundleID).app"),
    bundleIdentifier: bundleID
  )
}

func makeCompiledBinding(
  key: String = "f5",
  mods: [String] = [],
  bundleID: String = "com.apple.safari",
  mode: AppOpenMode = .launch
) throws -> CompiledAppBinding {
  let binding = try makeBinding(key: key, mods: mods, bundleID: bundleID, mode: mode)
  return CompiledAppBinding(
    binding: binding,
    identity: makeIdentity(bundleID: bundleID)
  )
}
