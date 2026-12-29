import Darwin
import Foundation

/// Publish screenshots and client configuration atomically, with owner-only permissions from creation.
package func writePrivateFile(_ data: Data, to url: URL) throws {
  let temporary = url.deletingLastPathComponent().appendingPathComponent(
    ".friday-\(UUID().uuidString)")
  let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw CLIError("cannot create private file for \(url.path)") }
  let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  do {
    try file.write(contentsOf: data)
    try file.close()
    guard rename(temporary.path, url.path) == 0 else {
      throw CLIError("cannot replace \(url.path): \(String(cString: strerror(errno)))")
    }
  } catch {
    unlink(temporary.path)
    throw error
  }
}
