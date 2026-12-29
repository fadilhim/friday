import Darwin
import Foundation

/// The only operation names an audit record can carry; anything else is omitted.
enum AuditOp: String, Encodable {
  case apps, inspect, act, batch, scroll, screenshot, press, focus, set, select, expect
  case browserTabs = "browser_tabs"
  case browserNavigate = "browser_navigate"
  case browserRead = "browser_read"
  case browserClick = "browser_click"
  case browserType = "browser_type"
  case browserScroll = "browser_scroll"
  case browserScreenshot = "browser_screenshot"
  case browserClose = "browser_close"
}

/// Fixed failure categories. Error messages echo window titles, labels, values and paths,
/// so they are never written to the log.
enum AuditError: String, Encodable {
  case invalidRequest = "invalid-request"
  case policyDenied = "policy-denied"
  case targetNotFound = "target-not-found"
  case ambiguousTarget = "ambiguous-target"
  case failed

  init(_ error: any Error) {
    let failure = error as? CLIError
    let message = failure?.description ?? ""
    if failure?.exitCode == 2 {
      self = .invalidRequest
    } else if message.hasPrefix("policy denies") || message.hasPrefix("action budget") {
      self = .policyDenied
    } else if message.hasPrefix("target not found") {
      self = .targetNotFound
    } else if message.hasPrefix("ambiguous target") {
      self = .ambiguousTarget
    } else {
      self = .failed
    }
  }
}

/// One audit record. It holds no request or screen content: no window title, role, label,
/// value, path or error text.
struct AuditEvent: Encodable {
  enum Kind: String, Encodable {
    case request, step, result, error
  }

  let timestamp: String
  let event: Kind
  let op: AuditOp?
  let pid: Int32?
  let changed: Bool?
  let dryRun: Bool?
  let error: AuditError?

  init(
    event: Kind,
    op: String? = nil,
    pid: Int32? = nil,
    changed: Bool? = nil,
    dryRun: Bool? = nil,
    error: (any Error)? = nil
  ) {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    self.timestamp = formatter.string(from: Date())
    self.event = event
    self.op = op.flatMap(AuditOp.init(rawValue:))
    self.pid = pid
    self.changed = changed
    self.dryRun = dryRun
    self.error = error.map(AuditError.init)
  }
}

/// Owner-only append-only JSONL audit log. Every failure is fatal to the action.
final class AuditLog {
  let path: String
  private let descriptor: Int32

  init(path: String) throws {
    let expanded = (path as NSString).expandingTildeInPath
    guard !expanded.isEmpty else { throw CLIError("audit path must not be empty") }
    let flags = O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
    let fd = expanded.withCString { open($0, flags, mode_t(0o600)) }
    guard fd >= 0 else {
      throw CLIError("cannot open audit log at \(expanded): \(String(cString: strerror(errno)))")
    }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      let message = String(cString: strerror(errno))
      close(fd)
      throw CLIError("cannot inspect audit log at \(expanded): \(message)")
    }
    guard (info.st_mode & S_IFMT) == S_IFREG else {
      close(fd)
      throw CLIError("audit log must be a regular file: \(expanded)")
    }
    guard info.st_nlink == 1 else {
      close(fd)
      throw CLIError("audit log must have a single link: \(expanded)")
    }
    guard info.st_uid == geteuid() else {
      close(fd)
      throw CLIError("audit log is not owned by the current user: \(expanded)")
    }
    guard fchmod(fd, mode_t(0o600)) == 0 else {
      let message = String(cString: strerror(errno))
      close(fd)
      throw CLIError("cannot restrict audit log permissions at \(expanded): \(message)")
    }
    guard fstat(fd, &info) == 0, (info.st_mode & 0o077) == 0 else {
      close(fd)
      throw CLIError("audit log is not owner-only: \(expanded)")
    }
    self.path = expanded
    self.descriptor = fd
  }

  deinit {
    close(descriptor)
  }

  func append(_ event: AuditEvent) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    var data: Data
    do {
      data = try encoder.encode(event)
    } catch {
      throw CLIError("cannot encode audit log record: \(error)")
    }
    data.append(0x0A)
    try data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var offset = 0
      while offset < raw.count {
        let written = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
        if written < 0 {
          if errno == EINTR { continue }
          throw CLIError(
            "cannot write audit log at \(path): \(String(cString: strerror(errno)))")
        }
        offset += written
      }
    }
  }
}
