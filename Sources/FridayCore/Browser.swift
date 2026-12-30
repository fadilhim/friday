import Darwin
import Foundation

/// The extension in extension/. Chrome derives this id from the public key in its manifest.
package let browserExtensionID = "odfbmmpdheldghgcliddkdlbiiadaafb"
package let browserExtensionOrigin = "chrome-extension://\(browserExtensionID)/"
package let browserHostName = "com.padollabs.friday"

/// Chrome rejects native host messages over 1 MB.
package let browserRequestLimit = 1_000_000
/// Large enough for a viewport screenshot.
package let browserResponseLimit = 16 * 1_048_576
private let browserTimeout: TimeInterval = 30

// MARK: - Framing

/// Describes the current `errno`. Call it right after the failed system call.
private func socketError(_ action: String) -> CLIError {
  CLIError("\(action): \(String(cString: strerror(errno)))")
}

/// Reads one message framed as Chrome native messaging does: a native-endian 32-bit length, then
/// that many bytes. Returns nil at a clean end of stream. The host socket uses the same framing.
package func readFrame(_ descriptor: Int32, limit: Int, deadline: Date? = nil) throws -> Data? {
  func read(_ count: Int) throws -> Data? {
    var data = Data(count: count)
    var offset = 0
    while offset < count {
      if let deadline {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let milliseconds = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
        let ready = poll(&poller, 1, milliseconds)
        if ready < 0, errno == EINTR { continue }
        guard ready >= 0 else { throw socketError("cannot wait for a message") }
        guard ready > 0 else { throw CLIError("timed out waiting for a message") }
      }
      let received = data.withUnsafeMutableBytes {
        Darwin.read(descriptor, $0.baseAddress! + offset, count - offset)
      }
      if received < 0, errno == EINTR { continue }
      guard received >= 0 else { throw socketError("cannot read a message") }
      if received == 0, offset == 0 { return nil }
      guard received > 0 else { throw CLIError("the connection closed mid-message") }
      offset += received
    }
    return data
  }
  guard let header = try read(4) else { return nil }
  let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
  guard length > 0, length <= limit else { throw CLIError("message size is out of bounds") }
  guard let payload = try read(length) else { throw CLIError("the connection closed mid-message") }
  return payload
}

package func writeFrame(_ descriptor: Int32, _ payload: Data, limit: Int) throws {
  guard payload.count <= limit else { throw CLIError("message size is out of bounds") }
  var length = UInt32(payload.count)
  var frame = withUnsafeBytes(of: &length) { Data($0) }
  frame.append(payload)
  try frame.withUnsafeBytes { raw in
    var offset = 0
    while offset < raw.count {
      let written = Darwin.write(descriptor, raw.baseAddress! + offset, raw.count - offset)
      if written < 0, errno == EINTR { continue }
      guard written > 0 else { throw socketError("cannot send a message") }
      offset += written
    }
  }
}

// MARK: - Socket

/// Owner-only directory that holds the native host's socket and lock file.
package func browserDirectory() -> String {
  let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
  return "\(home)/.friday"
}

package func browserSocketPath() -> String { "\(browserDirectory())/browser.sock" }

/// Opens a Unix stream socket and hands its address to `use`, which binds or connects it.
package func unixSocket(
  _ path: String, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32
) throws -> Int32 {
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  let bytes = Array(path.utf8)
  guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
    throw CLIError("socket path is too long for a Unix socket: \(path)")
  }
  withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
  let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
  guard descriptor >= 0 else { throw socketError("cannot create a socket") }
  var on: Int32 = 1
  setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
  _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
  let status = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      use(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
  guard status == 0 else {
    let message = String(cString: strerror(errno))
    close(descriptor)
    throw CLIError("cannot open \(path): \(message)")
  }
  return descriptor
}

/// Sends one request to the extension through the native host and returns its result.
/// Never retries: after a timeout the action may or may not have happened. The policy's site rules
/// travel with the request; without a policy the extension allows no site.
package func browserCall(
  _ method: String, params: [String: Any] = [:], policy: ExecutionPolicy? = nil,
  timeout: TimeInterval = browserTimeout
) throws -> [String: Any] {
  let descriptor: Int32
  do {
    descriptor = try unixSocket(browserSocketPath()) { Darwin.connect($0, $1, $2) }
  } catch {
    throw CLIError(
      "Chrome is not connected (\(error)). Run `friday setup browser`, install or enable "
        + "the F.R.I.D.A.Y extension in chrome://extensions, and keep Chrome running.")
  }
  defer { close(descriptor) }

  let deadline = Date().addingTimeInterval(timeout)
  let id = Int.random(in: 1...Int(Int32.max))
  let sites = policy?.allowedSites.sorted() ?? []
  var request: [String: Any] = [
    "id": id, "method": method, "params": params, "sites": sites,
    "deadline": Int(deadline.timeIntervalSince1970 * 1000),
  ]
  // An extension from before `rules` reads only `sites`. Leaving that empty makes it deny
  // everything instead of ignoring a block.
  if let policy, policy.allowsAllSites || !policy.blockedSites.isEmpty {
    request["sites"] = [String]()
    request["rules"] =
      [
        "allSites": policy.allowsAllSites, "sites": sites,
        "blocked": policy.blockedSites.sorted(),
      ] as [String: Any]
  }
  try writeFrame(
    descriptor, try JSONSerialization.data(withJSONObject: request), limit: browserRequestLimit)

  let data: Data
  do {
    guard let reply = try readFrame(descriptor, limit: browserResponseLimit, deadline: deadline)
    else { throw CLIError("the browser host closed the connection") }
    data = reply
  } catch {
    throw CLIError(
      "browser call failed (\(error)); the action may or may not have happened. "
        + "Check the page before trying again.")
  }
  guard
    let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
    response["id"] as? Int == id
  else { throw CLIError("invalid response from the browser host") }
  guard response["ok"] as? Bool == true, let result = response["result"] as? [String: Any] else {
    throw CLIError(response["error"] as? String ?? "the browser request failed")
  }
  return result
}

// MARK: - Execution

/// One browser tool call. `op` is the tool name without `friday_browser_`.
package struct BrowserRequest: Sendable {
  package enum Op: String, Sendable {
    case tabs, navigate, read, click, type, scroll, screenshot, close
  }

  package var op: Op
  package var tabId: Int?
  package var url: String?
  package var ref: String?
  package var text: String?
  package var submit: Bool?
  package var direction: String?
  package var pages: Double?

  package init(op: Op) {
    self.op = op
  }

  fileprivate var params: [String: Any] {
    let fields: [String: Any?] = [
      "tabId": tabId, "url": url, "ref": ref, "text": text, "submit": submit,
      "direction": direction, "pages": pages,
    ]
    return fields.compactMapValues { $0 }
  }
}

/// Executes one browser request under the policy and returns the extension's result as JSON.
///
/// Site permission is checked again by the extension against the tab's real origin. Audit records
/// hold the operation only: never URLs, titles, refs or text.
package func executeBrowser(_ request: BrowserRequest, policy: ExecutionPolicy) throws -> Data {
  let audit = try policy.auditPath.map { try AuditLog(path: $0) }
  let op = "browser_\(request.op.rawValue)"
  try audit?.append(AuditEvent(event: .request, op: op))
  do {
    guard !policy.allowedSites.isEmpty || policy.allowsAllSites else {
      throw CLIError(
        "policy denies browser tools (pass --allow-site <origin> or --allow-all-sites)")
    }
    let acts: Bool
    switch request.op {
    case .click, .type:
      guard policy.allowsWrites else { throw CLIError("policy denies write actions (read-only)") }
      acts = true
    case .navigate, .scroll, .close:
      acts = true
    case .screenshot:
      guard policy.allowsScreenshots else {
        throw CLIError("policy denies screenshots (pass --allow-screenshot)")
      }
      acts = false
    case .tabs, .read:
      acts = false
    }
    if request.op == .navigate {
      let scheme = request.url.flatMap { URL(string: $0)?.scheme?.lowercased() }
      guard scheme == "http" || scheme == "https" else {
        throw CLIError("url must be an http or https URL", code: 2)
      }
    }
    if acts, policy.maxActions < 1 {
      throw CLIError("action budget exceeded: 1 requested, --max-actions is \(policy.maxActions)")
    }

    let dryRun = policy.dryRun && (acts || request.op == .screenshot)
    if dryRun, request.op == .navigate, let url = request.url {
      try requireAllowedDestination(url, policy: policy)
    }
    let result =
      dryRun
      ? ["dryRun": true, "op": op]
      : try browserCall(request.op.rawValue, params: request.params, policy: policy)
    let data = try JSONSerialization.data(
      withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
    try audit?.append(AuditEvent(event: .result, op: op, dryRun: dryRun ? true : nil))
    return data
  } catch {
    try audit?.append(AuditEvent(event: .error, op: op, error: error))
    throw error
  }
}
