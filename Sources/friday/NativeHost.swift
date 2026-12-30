import Darwin
import Foundation
import FridayCore

/// Runs the native messaging host that Chrome launches for the F.R.I.D.A.Y extension.
///
/// stdin/stdout speak to Chrome; MCP servers connect to the owner-only socket, one request per
/// connection. Exits when Chrome closes stdin. A lock file held for the life of the process
/// decides who owns the socket, so a stale socket is replaced and a live one never is.
func runNativeHost() -> Never {
  signal(SIGPIPE, SIG_IGN)
  let host = NativeHost()
  do {
    try host.listen()
    while let message = try readFrame(STDIN_FILENO, limit: browserResponseLimit) {
      host.deliver(message)
    }
    unlink(browserSocketPath())
    exit(0)
  } catch {
    // Tell the extension why; Chrome logs stderr.
    let message = String(describing: error)
    if let data = try? JSONSerialization.data(withJSONObject: ["error": message]) {
      try? writeFrame(STDOUT_FILENO, data, limit: browserRequestLimit)
    }
    logToStandardError("host: \(message)")
    exit(1)
  }
}

private final class NativeHost: @unchecked Sendable {
  private final class Waiter: @unchecked Sendable {
    let done = DispatchSemaphore(value: 0)
    var response: [String: Any]?
  }

  private let lock = NSLock()
  private let output = NSLock()
  private var waiters: [Int: Waiter] = [:]
  private var lastID = 0

  /// Claims the socket and starts accepting clients.
  func listen() throws {
    let directory = browserDirectory()
    if mkdir(directory, 0o700) != 0, errno != EEXIST {
      throw CLIError("cannot create \(directory): \(String(cString: strerror(errno)))")
    }
    var info = stat()
    guard lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
      info.st_uid == geteuid(), chmod(directory, 0o700) == 0
    else { throw CLIError("\(directory) is not a directory owned by the current user") }

    // Never closed: the lock is released when the process ends, however it ends.
    let lockFile = open("\(directory)/browser.lock", O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
    guard lockFile >= 0 else { throw CLIError("cannot open the host lock in \(directory)") }
    guard flock(lockFile, LOCK_EX | LOCK_NB) == 0 else {
      throw CLIError(
        "another Chrome profile is already connected to F.R.I.D.A.Y; "
          + "enable the extension in one profile only")
    }
    let path = browserSocketPath()
    unlink(path)
    let previousMask = umask(0o177)
    defer { umask(previousMask) }
    let server = try unixSocket(path) { Darwin.bind($0, $1, $2) }
    guard chmod(path, 0o600) == 0, Darwin.listen(server, 8) == 0 else {
      throw CLIError("cannot listen on \(path): \(String(cString: strerror(errno)))")
    }
    Thread.detachNewThread { [self] in
      var lastFailure: Int32 = 0
      while true {
        let client = accept(server, nil, nil)
        if client < 0 {
          let failure = errno
          if failure == EINTR { continue }
          // Logged once per streak; the retry below runs ten times a second.
          if failure != lastFailure {
            logToStandardError(
              "host: cannot accept connections: \(String(cString: strerror(failure)))")
          }
          lastFailure = failure
          usleep(100_000)
          continue
        }
        lastFailure = 0
        Thread.detachNewThread { [self] in serve(client) }
      }
    }
  }

  /// Hands a message from Chrome to the request that is waiting for it.
  func deliver(_ data: Data) {
    guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let id = response["id"] as? Int
    else { return }
    lock.lock()
    let waiter = waiters.removeValue(forKey: id)
    lock.unlock()
    waiter?.response = response
    waiter?.done.signal()
  }

  private func serve(_ client: Int32) {
    defer { close(client) }
    var user: uid_t = 0
    var group: gid_t = 0
    guard getpeereid(client, &user, &group) == 0, user == geteuid() else { return }
    let data: Data
    do {
      guard
        let frame = try readFrame(
          client, limit: browserRequestLimit, deadline: Date().addingTimeInterval(5))
      else { return }
      data = frame
    } catch {
      logToStandardError("host: cannot read a client request: \(error)")
      return
    }
    guard var request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let clientID = request["id"] as? Int
    else {
      logToStandardError("host: ignored a malformed client request")
      return
    }

    func reply(_ response: [String: Any]) {
      var response = response
      response["id"] = clientID
      do {
        try writeFrame(
          client, try JSONSerialization.data(withJSONObject: response),
          limit: browserResponseLimit)
      } catch {
        logToStandardError("host: cannot reply to a client: \(error)")
      }
    }

    // Ids from different clients can collide, so Chrome sees the host's own.
    let waiter = Waiter()
    lock.lock()
    lastID += 1
    let id = lastID
    waiters[id] = waiter
    lock.unlock()
    defer {
      lock.lock()
      waiters[id] = nil
      lock.unlock()
    }

    request["id"] = id
    do {
      let forwarded = try JSONSerialization.data(withJSONObject: request)
      output.lock()
      defer { output.unlock() }
      try writeFrame(STDOUT_FILENO, forwarded, limit: browserRequestLimit)
    } catch {
      reply(["ok": false, "error": "cannot forward the request to Chrome: \(error)"])
      return
    }
    guard waiter.done.wait(timeout: .now() + 35) == .success, let response = waiter.response else {
      reply([
        "ok": false,
        "error": "Chrome did not answer in time; the action may or may not have happened. "
          + "Check the page before trying again.",
      ])
      return
    }
    reply(response)
  }
}
