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
  private var primaryController: NativeWindowController?
  private var otherController: NativeWindowController?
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
      primaryController = NativeWindowController(
        title: primaryTitle, stateKey: .primary, delegate: self)
      otherController = NativeWindowController(title: otherTitle, stateKey: .other, delegate: self)
      primaryController.map { show($0.window) }
      otherController.map { show($0.window) }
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
      timeInterval: 0.05, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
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

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

  func applicationWillTerminate(_ notification: Notification) {
    pollTimer?.invalidate()
    store.write()
  }

  private func controller(for key: NativeKey) -> NativeWindowController? {
    key == .primary ? primaryController : otherController
  }

  private func title(for key: NativeKey) -> String {
    key == .primary ? primaryTitle : otherTitle
  }

  private func apply(_ values: NativeControlValues, to state: inout NativeWindowState) {
    state.windowNumber = values.windowNumber
    state.checkboxChecked = values.checkboxChecked
    state.email = values.email
    state.secureValue = values.secureValue
    state.status = values.status
    state.delayedReady = values.delayedReady
    state.popupValue = values.popupValue
    state.comboValue = values.comboValue
    state.scrollY = values.scrollY
  }

  func syncNative(_ key: NativeKey) {
    guard let controller = controller(for: key) else { return }
    let values = controller.values()
    store.mutate { snapshot in
      switch key {
      case .primary:
        guard var state = snapshot.native else { return }
        apply(values, to: &state)
        snapshot.native = state
      case .other:
        guard var state = snapshot.other else { return }
        apply(values, to: &state)
        snapshot.other = state
      }
    }
  }

  private func syncAllNative() {
    syncNative(.primary)
    syncNative(.other)
  }

  func incrementNative(_ key: NativeKey) {
    store.mutate { snapshot in
      switch key {
      case .primary: snapshot.native?.incrementCount += 1
      case .other: snapshot.other?.incrementCount += 1
      }
    }
    syncNative(key)
  }

  func duplicateNative(_ key: NativeKey) {
    store.mutate { snapshot in
      switch key {
      case .primary: snapshot.native?.duplicatePressCount += 1
      case .other: snapshot.other?.duplicatePressCount += 1
      }
    }
    syncNative(key)
  }

  func revealDelayed(_ key: NativeKey, controller: NativeWindowController) {
    store.mutate { snapshot in
      switch key {
      case .primary: snapshot.native?.delayedPressCount += 1
      case .other: snapshot.other?.delayedPressCount += 1
      }
    }
    syncNative(key)
    Task { @MainActor [weak self, weak controller] in
      try? await Task.sleep(nanoseconds: 700_000_000)
      guard let self, let controller, self.controller(for: key) === controller else { return }
      controller.showDelayedResult()
      self.syncNative(key)
    }
  }

  func replaceNative(_ key: NativeKey) {
    guard let oldController = controller(for: key) else { return }
    oldController.window.close()
    switch key {
    case .primary: primaryController = nil
    case .other: otherController = nil
    }
    store.mutate { snapshot in
      switch key {
      case .primary:
        guard var state = snapshot.native else { return }
        state.generation += 1
        state.windowNumber = nil
        state.email = "seed@example.invalid"
        state.secureValue = "initial-secret"
        state.checkboxChecked = false
        state.status = "idle"
        state.delayedReady = false
        state.popupValue = "Starter"
        state.comboValue = "Local"
        state.scrollY = 0
        snapshot.native = state
      case .other:
        guard var state = snapshot.other else { return }
        state.generation += 1
        state.windowNumber = nil
        state.email = "seed@example.invalid"
        state.secureValue = "initial-secret"
        state.checkboxChecked = false
        state.status = "idle"
        state.delayedReady = false
        state.popupValue = "Starter"
        state.comboValue = "Local"
        state.scrollY = 0
        snapshot.other = state
      }
    }
    let replacement = NativeWindowController(title: title(for: key), stateKey: key, delegate: self)
    switch key {
    case .primary: primaryController = replacement
    case .other: otherController = replacement
    }
    show(replacement.window)
    activate()
    syncNative(key)
  }

  func closeNative(_ key: NativeKey) {
    guard let controller = controller(for: key) else { return }
    controller.window.close()
    switch key {
    case .primary: primaryController = nil
    case .other: otherController = nil
    }
    store.mutate { snapshot in
      switch key {
      case .primary: snapshot.native?.windowNumber = nil
      case .other: snapshot.other?.windowNumber = nil
      }
    }
  }

  func webLoaded() {
    store.mutate { snapshot in
      snapshot.web?.loaded = true
      if let number = self.webController?.window.windowNumber {
        snapshot.web?.windowNumber = number
      }
    }
  }

  func webStateUpdated(_ body: [String: Any]) {
    let email = body["email"] as? String ?? ""
    let password = body["password"] as? String ?? ""
    let subscribe = body["subscribe"] as? Bool ?? false
    let country = body["country"] as? String ?? ""
    let status = body["status"] as? String ?? ""
    let delayedReady = body["delayedReady"] as? Bool ?? false
    let scrollY = (body["scrollY"] as? NSNumber)?.doubleValue ?? 0
    let incrementCount = (body["incrementCount"] as? NSNumber)?.intValue ?? 0
    let duplicatePressCount = (body["duplicatePressCount"] as? NSNumber)?.intValue ?? 0
    store.mutate { snapshot in
      guard var state = snapshot.web else { return }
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

  @objc private func poll() {
    syncAllNative()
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
