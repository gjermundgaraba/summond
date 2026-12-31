import Darwin
import Foundation

enum SpacemanControlError: Error, Equatable, Sendable {
  /// No agent is listening (Spaceman is not running) or the socket is unusable.
  case unavailable
  /// The agent answered `error` with this message.
  case rejected(String)
  /// The agent closed the connection without a well-formed reply, or timed out.
  case invalidResponse
}

/// Sends one command line to a running Spaceman agent.
protocol SpacemanControlChannel: Sendable {
  func send(_ command: String) async -> Result<String, SpacemanControlError>
}

/// Spaceman's control socket: a mode-0600 Unix socket in the user's Application
/// Support directory. A request is one command line followed by a write
/// shutdown; the reply is `ok\n<payload>` or `error\n<message>`, then EOF.
/// This is the same protocol the `spaceman ctl` CLI speaks.
struct SpacemanControlClient: SpacemanControlChannel {
  static let defaultSocketPath = URL.applicationSupportDirectory
    .appendingPathComponent("Spaceman", isDirectory: true)
    .appendingPathComponent("control.sock")
    .path

  private static let maxResponseBytes = 1 << 20
  private static let queue = DispatchQueue(
    label: "net.garaba.summond.spaceman-control", qos: .userInitiated, attributes: .concurrent)

  private let socketPath: String
  private let timeout: timeval

  init(socketPath: String = Self.defaultSocketPath, timeoutMilliseconds: Int = 2_000) {
    self.socketPath = socketPath
    self.timeout = timeval(
      tv_sec: timeoutMilliseconds / 1_000,
      tv_usec: Int32((timeoutMilliseconds % 1_000) * 1_000)
    )
  }

  func send(_ command: String) async -> Result<String, SpacemanControlError> {
    let socketPath = socketPath
    let timeout = timeout
    // Blocking socket I/O runs off the cooperative pool so a slow agent
    // cannot starve other Swift concurrency work.
    return await withCheckedContinuation { continuation in
      Self.queue.async {
        continuation.resume(
          returning: Self.exchange(command, socketPath: socketPath, timeout: timeout))
      }
    }
  }

  private static func exchange(
    _ command: String,
    socketPath: String,
    timeout: timeval
  ) -> Result<String, SpacemanControlError> {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
      return .failure(.unavailable)
    }
    defer { close(descriptor) }

    var enabled: Int32 = 1
    var timeout = timeout
    let configured =
      setsockopt(
        descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
      && setsockopt(
        descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
      && setsockopt(
        descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
    guard configured, connect(descriptor, socketPath: socketPath) else {
      return .failure(.unavailable)
    }

    guard writeAll(Array((command + "\n").utf8), to: descriptor) else {
      return .failure(.invalidResponse)
    }
    shutdown(descriptor, SHUT_WR)

    guard let response = readToEnd(descriptor) else {
      return .failure(.invalidResponse)
    }
    return parse(response)
  }

  static func parse(_ response: String) -> Result<String, SpacemanControlError> {
    if response.hasPrefix("ok\n") {
      return .success(trimmingTrailingWhitespace(response.dropFirst(3)))
    }
    if response.hasPrefix("error\n") {
      return .failure(.rejected(trimmingTrailingWhitespace(response.dropFirst(6))))
    }
    return .failure(.invalidResponse)
  }

  private static func trimmingTrailingWhitespace(_ text: Substring) -> String {
    var text = text
    while let last = text.last, last.isWhitespace {
      text.removeLast()
    }
    return String(text)
  }

  private static func connect(_ descriptor: Int32, socketPath: String) -> Bool {
    var address = sockaddr_un()
    let pathBytes = Array(socketPath.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
      return false
    }

    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      buffer.copyBytes(from: pathBytes)
      buffer[pathBytes.count] = 0
    }

    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    return result == 0
  }

  private static func writeAll(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
    var offset = 0
    while offset < bytes.count {
      let written = bytes[offset...].withUnsafeBytes { buffer in
        write(descriptor, buffer.baseAddress, buffer.count)
      }
      if written < 0, errno == EINTR {
        continue
      }
      guard written > 0 else {
        return false
      }
      offset += written
    }
    return true
  }

  private static func readToEnd(_ descriptor: Int32) -> String? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
      let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
      if count < 0, errno == EINTR {
        continue
      }
      guard count >= 0 else {
        return nil
      }
      if count == 0 {
        return String(data: data, encoding: .utf8)
      }
      data.append(contentsOf: buffer[..<count])
      guard data.count <= maxResponseBytes else {
        return nil
      }
    }
  }
}
