import Foundation

/// Native controls state persisted by the fixture itself, independent of the driver.
struct NativeWindowState: Codable, Equatable {
  var title: String
  var windowNumber: Int?
  var generation = 0
  var incrementCount = 0
  var duplicatePressCount = 0
  var checkboxChecked = false
  var email = "seed@example.invalid"
  var secureValue = "initial-secret"
  var status = "idle"
  var delayedReady = false
  var delayedPressCount = 0
  var popupValue = "Starter"
  var comboValue = "Local"
  var scrollY = 0.0
}

/// Web content state persisted by the fixture when WebKit reports DOM changes.
struct WebWindowState: Codable, Equatable {
  var title: String
  var windowNumber: Int?
  var loaded = false
  var email = "seed@example.invalid"
  var password = "initial-secret"
  var subscribe = false
  var country = "United Kingdom"
  var status = "idle"
  var delayedReady = false
  var scrollY = 0.0
  var incrementCount = 0
  var duplicatePressCount = 0
}

struct FixtureSnapshot: Codable, Equatable {
  var pid: Int32
  var mode: String
  var native: NativeWindowState?
  var other: NativeWindowState?
  var web: WebWindowState?
}

/// Writes the fixture snapshot atomically whenever native or web state changes.
@MainActor
final class FixtureStateStore {
  let path: String
  var snapshot: FixtureSnapshot
  private var lastWritten: FixtureSnapshot?

  init(path: String, snapshot: FixtureSnapshot) {
    self.path = path
    self.snapshot = snapshot
    write()
  }

  func mutate(_ body: (inout FixtureSnapshot) -> Void) {
    let previous = snapshot
    body(&snapshot)
    if snapshot != previous { write() }
  }

  func write() {
    guard snapshot != lastWritten else { return }
    do {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      let data = try encoder.encode(snapshot)
      let url = URL(fileURLWithPath: path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
      lastWritten = snapshot
    } catch {
      let message = "FixtureState write failed: \(error)\n"
      FileHandle.standardError.write(Data(message.utf8))
    }
  }
}
