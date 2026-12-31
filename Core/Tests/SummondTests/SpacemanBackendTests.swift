import CoreGraphics
import Darwin
import Foundation
import Testing

@testable import SummondCore

/// Replies to Spaceman control commands from a script. `debug` answers are
/// consumed in order and the last one repeats.
final class TestSpacemanControl: @unchecked Sendable, SpacemanControlChannel {
  private let lock = NSLock()
  private var replies: [String: Result<String, SpacemanControlError>] = [:]
  private var debugReplies: [String] = []
  private var debugIndex = 0
  private var commandLog: [String] = []

  func reply(to command: String, with result: Result<String, SpacemanControlError>) {
    lock.withLock { replies[command] = result }
  }

  func setDebug(_ payloads: String...) {
    lock.withLock {
      debugReplies = payloads
      debugIndex = 0
    }
  }

  func send(_ command: String) async -> Result<String, SpacemanControlError> {
    lock.withLock {
      commandLog.append(command)
      if command == "debug", !debugReplies.isEmpty {
        let payload = debugReplies[min(debugIndex, debugReplies.count - 1)]
        debugIndex += 1
        return .success(payload)
      }
      return replies[command] ?? .success("queued")
    }
  }

  func commands(excludingDebug: Bool = true) -> [String] {
    lock.withLock { commandLog.filter { !excludingDebug || $0 != "debug" } }
  }
}

/// Two side-by-side displays shaped like Spaceman's real `ctl debug` output,
/// including fields Summond ignores. Spaceman manages tile 30 and float 31.
func spacemanDebugJSON(focusedWindow: CGWindowID?, rightWorkspace: String = "7") -> String {
  let focused =
    focusedWindow.map {
      #"{"app":{"pid":40364,"launched_at":1796518960734},"window_id":\#($0)}"#
    } ?? "null"
  return #"""
    {"frontmost":{"pid":40364,"launched_at":1796518960734},"focused":\#(focused),
    "active_workspaces":[2,\#(rightWorkspace)],
    "displays":[
    {"id":"D736B4F3","name":"Left","frame":{"x":0,"y":30,"width":2000,"height":1000},"workspace":2,"axis":"horizontal","fullscreen_layout":false,"layout":[]},
    {"id":"37D8832A","name":"Right","frame":{"x":2000,"y":30,"width":1500,"height":1000},"workspace":\#(rightWorkspace),"axis":"horizontal","fullscreen_layout":false,"layout":[]}],
    "tiles":[{"workspace":2,"window":{"app":{"pid":42,"launched_at":1},"window_id":30},
    "frame":{"x":0,"y":30,"width":1000,"height":1000}}],
    "floating":[{"window":{"app":{"pid":42,"launched_at":1},"window_id":31},"workspace":2,
    "parked_original_frame":null}],
    "parking_exempt":[],"targets":{"left":null,"down":null,"up":null,"right":null}}
    """#
}

@Suite("Spaceman backend")
struct SpacemanBackendTests {
  let control = TestSpacemanControl()

  /// Window 1 is the focused window of another app on the right display.
  func makeBackend(cursor: CGPoint? = nil) -> SpacemanBackend {
    SpacemanBackend(
      control: control,
      windowFrame: { $0 == 1 ? CGRect(x: 2100, y: 100, width: 800, height: 600) : nil },
      cursorLocation: { cursor },
      sleep: { _ in },
      logger: SummondLoggers.workspaces,
      verboseLogging: VerboseLoggingState()
    )
  }

  func app(_ windows: AppWindow..., isHidden: Bool = false) -> AppWindows {
    AppWindows(
      bundleIdentifier: "com.mitchellh.ghostty", processID: 42, isHidden: isHidden,
      windows: windows)
  }

  @Test("Manages windows only while Spaceman is tiling automatically")
  func managesWindowsOnlyWhileAutomatic() async {
    let backend = makeBackend()

    control.reply(
      to: "status",
      with: .success(
        #"{"active_workspaces":[2],"busy":false,"last_error":null,"mode":"automatic"}"#))
    #expect(await backend.state() == .managing)

    control.reply(to: "status", with: .success(#"{"mode":"paused","busy":false}"#))
    #expect(await backend.state() == .inactive)

    control.reply(to: "status", with: .failure(.unavailable))
    #expect(await backend.state() == .inactive)
  }

  @Test("A running Spaceman that answers badly is unresponsive, not inactive")
  func badStatusRepliesAreUnresponsive() async {
    let backend = makeBackend()

    control.reply(to: "status", with: .failure(.invalidResponse))
    #expect(await backend.state() == .unresponsive)

    control.reply(to: "status", with: .failure(.rejected("busy")))
    #expect(await backend.state() == .unresponsive)

    control.reply(to: "status", with: .success("not json"))
    #expect(await backend.state() == .unresponsive)
  }

  @Test("Decodes numbered and named workspaces and ignores unrelated fields")
  func decodesDebugState() throws {
    let state = try JSONDecoder().decode(
      SpacemanDebugState.self,
      from: Data(spacemanDebugJSON(focusedWindow: 365_927, rightWorkspace: #""D""#).utf8))

    #expect(state.focused?.windowID == 365_927)
    #expect(state.displays.map(\.workspace.argument) == ["2", "D"])
    #expect(state.displays[1].frame == CGRect(x: 2000, y: 30, width: 1500, height: 1000))
  }

  @Test("Current workspace windows are the on-screen windows on the focused window's display")
  func windowsInCurrentWorkspaceFollowFocusedDisplay() async {
    control.setDebug(spacemanDebugJSON(focusedWindow: 1))
    let backend = makeBackend()
    let left = AppWindow(
      id: 10, frame: CGRect(x: 100, y: 100, width: 800, height: 600), isOnScreen: true)
    let right = AppWindow(
      id: 11, frame: CGRect(x: 2200, y: 100, width: 800, height: 600), isOnScreen: true)
    let parked = AppWindow(
      id: 12, frame: CGRect(x: 3499, y: 1029, width: 800, height: 600), isOnScreen: true)
    let otherSpace = AppWindow(
      id: 13, frame: CGRect(x: 2200, y: 100, width: 800, height: 600), isOnScreen: false)

    let inView = await backend.windowsInCurrentWorkspace(of: app(left, right, parked, otherSpace))

    #expect(inView?.map(\.id) == [11])
  }

  @Test("A hidden app's windows count when their frames are on the current display")
  func hiddenAppWindowsCount() async {
    control.setDebug(spacemanDebugJSON(focusedWindow: 1))
    let backend = makeBackend()
    let here = AppWindow(
      id: 11, frame: CGRect(x: 2200, y: 100, width: 800, height: 600), isOnScreen: false)
    let parked = AppWindow(
      id: 12, frame: CGRect(x: 3499, y: 1029, width: 800, height: 600), isOnScreen: false)

    let inView = await backend.windowsInCurrentWorkspace(of: app(here, parked, isHidden: true))

    #expect(inView?.map(\.id) == [11])
  }

  @Test("An unreadable debug reply means the current workspace is unknown")
  func failedDebugIsUnknown() async {
    control.reply(to: "debug", with: .failure(.invalidResponse))

    #expect(await makeBackend().windowsInCurrentWorkspace(of: app(makeWindow(5))) == nil)
  }

  @Test("Spaceman's focused window is the preferred focus target")
  func focusedWindowComesFirst() async {
    control.setDebug(spacemanDebugJSON(focusedWindow: 21))
    let backend = makeBackend(cursor: CGPoint(x: 500, y: 10))
    let back = AppWindow(
      id: 20, frame: CGRect(x: 100, y: 100, width: 800, height: 600), isOnScreen: true)
    let focused = AppWindow(
      id: 21, frame: CGRect(x: 900, y: 100, width: 800, height: 600), isOnScreen: true)

    let inView = await backend.windowsInCurrentWorkspace(of: app(back, focused))

    #expect(inView?.map(\.id) == [21, 20])
  }

  @Test("Without a focused window, the display nearest the pointer is current")
  func pointerPicksDisplayWithoutFocusedWindow() throws {
    let state = try JSONDecoder().decode(
      SpacemanDebugState.self, from: Data(spacemanDebugJSON(focusedWindow: nil).utf8))

    // In the right display's menu bar, above its tiling frame.
    #expect(
      makeBackend(cursor: CGPoint(x: 2500, y: 10)).currentDisplay(in: state)?.id == "37D8832A")
    #expect(makeBackend(cursor: CGPoint(x: 10, y: 500)).currentDisplay(in: state)?.id == "D736B4F3")
    #expect(makeBackend().currentDisplay(in: state)?.id == "D736B4F3")
  }

  @Test("Moving targets the workspace shown on the current display")
  func moveTargetsCurrentWorkspace() async {
    control.setDebug(spacemanDebugJSON(focusedWindow: 1))

    let accepted = await makeBackend().moveToCurrentWorkspace(app(makeWindow(5)))

    #expect(accepted)
    #expect(control.commands() == ["move-app com.mitchellh.ghostty 7"])
  }

  @Test("A rejected move reports failure")
  func rejectedMoveFails() async {
    control.setDebug(spacemanDebugJSON(focusedWindow: 1))
    control.reply(
      to: "move-app com.mitchellh.ghostty 7",
      with: .failure(.rejected("automatic tiling is paused")))

    #expect(!(await makeBackend().moveToCurrentWorkspace(app(makeWindow(5)))))
  }

  @Test("Focusing asks Spaceman to focus the window and waits until it has")
  func focusSwitchesTargetAndWaits() async {
    control.setDebug(
      spacemanDebugJSON(focusedWindow: 1),
      spacemanDebugJSON(focusedWindow: 1),
      spacemanDebugJSON(focusedWindow: 30))
    let window = AppWindow(
      id: 30, frame: CGRect(x: 100, y: 100, width: 800, height: 600), isOnScreen: true)

    let focused = await makeBackend().focus(window)

    #expect(focused)
    #expect(control.commands() == ["switch-target 2 --window 30"])
  }

  @Test("Focusing the already focused window sends nothing")
  func focusIsNoOpWhenAlreadyFocused() async {
    control.setDebug(spacemanDebugJSON(focusedWindow: 30))

    #expect(await makeBackend().focus(makeWindow(30)))
    #expect(control.commands().isEmpty)
  }

  @Test("Windows Spaceman does not manage are left to plain activation")
  func focusSkipsUnmanagedWindows() async {
    control.setDebug(spacemanDebugJSON(focusedWindow: 1))

    #expect(await makeBackend().focus(makeWindow(40)))
    #expect(control.commands().isEmpty)
  }

  @Test("Focusing fails when the window never takes focus")
  func focusFailsWhenWindowNeverFocuses() async {
    control.setDebug(spacemanDebugJSON(focusedWindow: 1))

    #expect(!(await makeBackend().focus(makeWindow(30))))
  }
}

@Suite("Spaceman control client")
struct SpacemanControlClientTests {
  @Test("Parses ok and error replies")
  func parsesReplies() {
    #expect(
      SpacemanControlClient.parse("ok\n{\"mode\":\"automatic\"}\n")
        == .success(#"{"mode":"automatic"}"#))
    #expect(
      SpacemanControlClient.parse("error\nautomatic tiling is paused\n")
        == .failure(.rejected("automatic tiling is paused")))
    #expect(SpacemanControlClient.parse("garbage") == .failure(.invalidResponse))
  }

  @Test("Reports an unreachable agent as unavailable")
  func missingSocketIsUnavailable() async {
    let client = SpacemanControlClient(
      socketPath: NSTemporaryDirectory() + "summond-missing-\(UUID().uuidString.prefix(8)).sock")

    #expect(await client.send("status") == .failure(.unavailable))
  }

  @Test("Exchanges one command line with a listening agent")
  func exchangesCommandWithServer() async throws {
    let path = "/tmp/summond-spaceman-\(UUID().uuidString.prefix(8)).sock"
    let server = try OneShotUnixServer(path: path, reply: "ok\nmove app to workspace 2 queued\n")
    defer { server.close() }

    let result = await SpacemanControlClient(socketPath: path).send("move-app com.example 2")

    #expect(result == .success("move app to workspace 2 queued"))
    #expect(server.receivedRequest() == "move-app com.example 2\n")
  }
}

/// Accepts one connection, records the request read until EOF, and replies.
final class OneShotUnixServer: @unchecked Sendable {
  struct SetupFailed: Error {}

  private let descriptor: Int32
  private let path: String
  private let done = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var request = ""

  init(path: String, reply: String) throws {
    self.path = path
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    descriptor = listener
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      buffer.copyBytes(from: bytes)
      buffer[bytes.count] = 0
    }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard listener >= 0, bound == 0, listen(listener, 1) == 0 else {
      throw SetupFailed()
    }

    Thread.detachNewThread { [self] in
      let connection = accept(listener, nil, nil)
      guard connection >= 0 else {
        done.signal()
        return
      }
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 1024)
      while true {
        let count = buffer.withUnsafeMutableBytes { read(connection, $0.baseAddress, $0.count) }
        guard count > 0 else { break }
        data.append(contentsOf: buffer[..<count])
      }
      lock.withLock { request = String(decoding: data, as: UTF8.self) }
      let replyBytes = Array(reply.utf8)
      _ = replyBytes.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
      Darwin.close(connection)
      done.signal()
    }
  }

  func receivedRequest() -> String {
    done.wait()
    return lock.withLock { request }
  }

  func close() {
    Darwin.close(descriptor)
    unlink(path)
  }
}
