import AppKit
import Foundation

enum FixtureMode: String {
  case native, web, both
}

enum NativeKey {
  case primary, other
}

struct FixtureOptions {
  let mode: FixtureMode
  let statePath: String
  /// Never activate, and open windows behind everything else.
  let background: Bool

  var launchesNative: Bool { mode == .native || mode == .both }
  var launchesWeb: Bool { mode == .web || mode == .both }

  static func parse(_ arguments: [String]) -> FixtureOptions? {
    var mode = FixtureMode.both
    var statePath =
      ProcessInfo.processInfo.environment["FRIDAY_FIXTURE_STATE"]
      ?? "/tmp/friday-fixture-state-\(getpid()).json"
    var background = false
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      if argument == "--background" {
        background = true
        index += 1
        continue
      }
      guard index + 1 < arguments.count else {
        FileHandle.standardError.write(Data("missing value for \(argument)\n".utf8))
        return nil
      }
      let value = arguments[index + 1]
      switch argument {
      case "--mode":
        guard let parsed = FixtureMode(rawValue: value) else {
          FileHandle.standardError.write(Data("unknown mode: \(value)\n".utf8))
          return nil
        }
        mode = parsed
      case "--state":
        statePath = value
      default:
        FileHandle.standardError.write(Data("unknown argument: \(argument)\n".utf8))
        return nil
      }
      index += 2
    }
    return FixtureOptions(mode: mode, statePath: statePath, background: background)
  }
}

@MainActor
final class FixtureAppDelegate: NSObject, NSApplicationDelegate {
  private let options: FixtureOptions
  private let store: FixtureStateStore
  private var nativeControllers: [NativeKey: NativeWindowController] = [:]
  private var webController: WebWindowController?
  private var pollTimer: Timer?

  private let primaryTitle = "F.R.I.D.A.Y Native Fixture"
  private let otherTitle = "F.R.I.D.A.Y Native Fixture Other"
  private let webTitle = "F.R.I.D.A.Y Web Fixture"

  init(options: FixtureOptions) {
    self.options = options
    var snapshot = FixtureSnapshot(pid: getpid(), mode: options.mode.rawValue)
    if options.launchesNative {
      snapshot.native = NativeWindowState(title: primaryTitle)
      snapshot.other = NativeWindowState(title: otherTitle)
    }
    if options.launchesWeb {
      snapshot.web = WebWindowState(title: webTitle)
    }
    store = FixtureStateStore(path: options.statePath, snapshot: snapshot)
    super.init()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    if options.launchesNative {
      for key in [NativeKey.primary, .other] {
        let controller = NativeWindowController(
          title: title(for: key), stateKey: key, delegate: self)
        nativeControllers[key] = controller
        show(controller.window)
      }
    }
    if options.launchesWeb {
      let controller = WebWindowController(title: webTitle, delegate: self)
      webController = controller
      show(controller.window)
      store.mutate { snapshot in
        snapshot.web?.windowNumber = controller.window.windowNumber
      }
    }
    let timer = Timer(
      timeInterval: 0.05, target: self, selector: #selector(syncAllNative), userInfo: nil,
      repeats: true)
    RunLoop.main.add(timer, forMode: .common)
    pollTimer = timer
    syncAllNative()
    activate()
  }

  private func show(_ window: NSWindow) {
    if options.background {
      window.orderBack(nil)
    } else {
      window.makeKeyAndOrderFront(nil)
    }
  }

  private func activate() {
    if !options.background { NSApp.activate(ignoringOtherApps: true) }
  }

  func applicationWillTerminate(_ notification: Notification) {
    pollTimer?.invalidate()
    store.write()
  }

  private func title(for key: NativeKey) -> String {
    key == .primary ? primaryTitle : otherTitle
  }

  /// Edits the stored state of one native window and publishes any change.
  private func updateNative(_ key: NativeKey, _ body: (inout NativeWindowState) -> Void) {
    let path: WritableKeyPath<FixtureSnapshot, NativeWindowState?> =
      key == .primary ? \.native : \.other
    store.mutate { snapshot in
      guard var state = snapshot[keyPath: path] else { return }
      body(&state)
      snapshot[keyPath: path] = state
    }
  }

  func syncNative(_ key: NativeKey) {
    guard let controller = nativeControllers[key] else { return }
    updateNative(key) { controller.copyControls(to: &$0) }
  }

  @objc private func syncAllNative() {
    syncNative(.primary)
    syncNative(.other)
  }

  func incrementNative(_ key: NativeKey) {
    updateNative(key) { $0.incrementCount += 1 }
    syncNative(key)
  }

  func duplicateNative(_ key: NativeKey) {
    updateNative(key) { $0.duplicatePressCount += 1 }
    syncNative(key)
  }

  func revealDelayed(_ key: NativeKey, controller: NativeWindowController) {
    updateNative(key) { $0.delayedPressCount += 1 }
    syncNative(key)
    Task { @MainActor [weak self, weak controller] in
      try? await Task.sleep(nanoseconds: 700_000_000)
      guard let self, let controller, self.nativeControllers[key] === controller else { return }
      controller.showDelayedResult()
      self.syncNative(key)
    }
  }

  func replaceNative(_ key: NativeKey) {
    guard let oldController = nativeControllers[key] else { return }
    // Unregister first so closing publishes nothing before the reset state.
    nativeControllers[key] = nil
    oldController.window.close()
    // Publish the reset state before the replacement window exists. Press counts carry over.
    updateNative(key) { state in
      var reset = NativeWindowState(title: state.title)
      reset.generation = state.generation + 1
      reset.incrementCount = state.incrementCount
      reset.duplicatePressCount = state.duplicatePressCount
      reset.delayedPressCount = state.delayedPressCount
      state = reset
    }
    let replacement = NativeWindowController(title: title(for: key), stateKey: key, delegate: self)
    nativeControllers[key] = replacement
    show(replacement.window)
    activate()
    syncNative(key)
  }

  /// Records any close, whether from the fixture button or the title bar.
  func nativeWindowClosed(_ key: NativeKey, controller: NativeWindowController) {
    guard nativeControllers[key] === controller else { return }
    nativeControllers[key] = nil
    updateNative(key) { $0.windowNumber = nil }
    // AppKit is still closing the window, so keep its owner alive until this event ends.
    Task { @MainActor in withExtendedLifetime(controller) {} }
  }

  /// The web fixture counts as loaded once its first complete DOM snapshot arrives.
  func webStateUpdated(_ body: [String: Any]) {
    guard webController != nil else { return }
    guard
      let email = body["email"] as? String,
      let password = body["password"] as? String,
      let subscribe = body["subscribe"] as? Bool,
      let country = body["country"] as? String,
      let status = body["status"] as? String,
      let delayedReady = body["delayedReady"] as? Bool,
      let scrollY = body["scrollY"] as? Double,
      let incrementCount = body["incrementCount"] as? Int,
      let duplicatePressCount = body["duplicatePressCount"] as? Int
    else {
      FileHandle.standardError.write(Data("ignored incomplete web fixture snapshot\n".utf8))
      return
    }
    store.mutate { snapshot in
      guard var state = snapshot.web else { return }
      state.loaded = true
      state.email = email
      state.password = password
      state.subscribe = subscribe
      state.country = country
      state.status = status
      state.delayedReady = delayedReady
      state.scrollY = scrollY
      state.incrementCount = incrementCount
      state.duplicatePressCount = duplicatePressCount
      snapshot.web = state
    }
  }

  func webWindowClosed() {
    webController = nil
    store.mutate { $0.web?.windowNumber = nil }
  }
}

@main
struct FixtureMain {
  @MainActor
  static func main() {
    guard let options = FixtureOptions.parse(Array(CommandLine.arguments.dropFirst())) else {
      exit(2)
    }
    let app = NSApplication.shared
    let delegate = FixtureAppDelegate(options: options)
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) {
      app.run()
    }
  }
}
