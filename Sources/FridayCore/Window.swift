import AppKit
import ApplicationServices
import Foundation
import ImageIO
import UniformTypeIdentifiers

package struct WindowInfo: Encodable, Sendable {
  package let title: String
  package let number: Int?
}

package struct ResolvedWindow {
  package let pid: pid_t
  package let title: String
  package let number: Int?
  package let frame: CGRect?
  package let element: AXUIElement
}

package func requireAccessibility() throws {
  guard AXIsProcessTrusted() else {
    throw CLIError("Accessibility permission is not granted for this process", code: 3)
  }
}

package func applicationElement(_ pid: pid_t) -> AXUIElement {
  AXUIElementCreateApplication(pid)
}

func windowTitle(_ window: AXUIElement) -> String {
  stringAttribute(window, axTitleAttribute) ?? ""
}

/// AXWindowNumber is not exposed everywhere; fall back to the CoreGraphics window list,
/// which still reports bounds and window ids without Screen Recording permission.
func windowNumber(_ window: AXUIElement, pid: pid_t) -> Int? {
  if let number = numberAttribute(window, axWindowNumberAttribute) { return Int(number) }
  let title = windowTitle(window)
  let frame = windowFrame(window)
  // On-screen windows first: a closed window can linger off screen with the same frame.
  let lists = [CGWindowListOption.optionOnScreenOnly, .optionAll].map { options in
    (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []).filter {
      ($0[kCGWindowOwnerPID as String] as? Int) == Int(pid)
        && ($0[kCGWindowLayer as String] as? Int) == 0
    }
  }
  return matchingWindowNumber(title: title, frame: frame, in: lists)
}

/// Picks the one CoreGraphics window that fits, trying the strongest evidence first across all
/// `lists`. A window with a different title never matches, whatever its frame. A missing title
/// is not a conflict: CoreGraphics omits titles without Screen Recording permission.
func matchingWindowNumber(title: String, frame: CGRect?, in lists: [[[String: Any]]]) -> Int? {
  func name(_ entry: [String: Any]) -> String {
    (entry[kCGWindowName as String] as? String ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
  func hasFrame(_ entry: [String: Any]) -> Bool {
    guard let frame, let bounds = entry[kCGWindowBounds as String] as? [String: Any],
      let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
    else { return false }
    return abs(rect.origin.x - frame.origin.x) < 1 && abs(rect.origin.y - frame.origin.y) < 1
      && abs(rect.width - frame.width) < 1 && abs(rect.height - frame.height) < 1
  }
  let evidence: [([String: Any]) -> Bool] = [
    { !title.isEmpty && name($0) == title && hasFrame($0) },
    { !title.isEmpty && name($0) == title },
    { name($0).isEmpty && hasFrame($0) },
  ]
  for fits in evidence {
    for list in lists {
      let matches = list.filter(fits)
      if matches.isEmpty { continue }
      return matches.count == 1 ? matches[0][kCGWindowNumber as String] as? Int : nil
    }
  }
  return nil
}

func windowFrame(_ window: AXUIElement) -> CGRect? {
  guard let position = axValue(attribute(window, kAXPositionAttribute as CFString)),
    let size = axValue(attribute(window, kAXSizeAttribute as CFString))
  else { return nil }
  var point = CGPoint.zero
  var extent = CGSize.zero
  guard AXValueGetValue(position, .cgPoint, &point), AXValueGetValue(size, .cgSize, &extent)
  else { return nil }
  return CGRect(origin: point, size: extent)
}

/// Resolves exactly one window owned by `pid` whose title matches exactly.
/// Apps can briefly report no windows while launching, so the lookup is retried.
package func resolveWindow(pid: pid_t, title wanted: String) throws -> ResolvedWindow {
  guard pid > 0 else { throw CLIError("--pid must be a positive process id", code: 2) }
  let wantedTitle = wanted.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !wantedTitle.isEmpty else {
    throw CLIError("--window must be an exact window title", code: 2)
  }
  let app = applicationElement(pid)
  var lastTitles: [String] = []
  for attempt in 0...10 {
    let windows =
      (attribute(app, kAXWindowsAttribute as CFString) as? [AXUIElement]) ?? []
    let titles = windows.map { windowTitle($0) }
    lastTitles = titles
    let matches = windows.enumerated().filter { titles[$0.offset] == wantedTitle }
    if matches.count > 1 {
      throw CLIError("ambiguous window: \(matches.count) windows titled \"\(wantedTitle)\"")
    }
    if matches.count == 1, let window = matches.first?.element {
      return ResolvedWindow(
        pid: pid, title: wantedTitle, number: windowNumber(window, pid: pid),
        frame: windowFrame(window), element: window)
    }
    if attempt < 10 { Thread.sleep(forTimeInterval: 0.1) }
  }
  throw CLIError(
    windowNotFoundMessage(
      title: wantedTitle, pid: pid, available: lastTitles.filter { !$0.isEmpty },
      screenLocked: isScreenLocked(),
      appHidden: boolAttribute(app, kAXHiddenAttribute as CFString) == true,
      offScreen: hasOffScreenWindow(pid: pid, title: wantedTitle)))
}

/// Says why a window lookup probably failed.
func windowNotFoundMessage(
  title: String, pid: pid_t, available: [String], screenLocked: Bool, appHidden: Bool,
  offScreen: Bool
) -> String {
  if screenLocked { return "screen is locked: cannot reach window \"\(title)\" for pid \(pid)" }
  var message = "window not found: \"\(title)\" for pid \(pid)"
  if !available.isEmpty { message += " (available: \(available.joined(separator: " | ")))" }
  if appHidden {
    message += "; the app is hidden"
  } else if offScreen {
    message += "; a window with this title is not on screen, it may be on another Space"
  }
  return message
}

/// Whether CoreGraphics knows an off-screen window with this title. It reports titles only
/// with Screen Recording permission, so false can also mean unknown.
private func hasOffScreenWindow(pid: pid_t, title: String) -> Bool {
  let list = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
  return list.contains {
    ($0[kCGWindowOwnerPID as String] as? Int) == Int(pid)
      && ($0[kCGWindowLayer as String] as? Int) == 0
      && ($0[kCGWindowName as String] as? String) == title
      && ($0[kCGWindowIsOnscreen as String] as? Bool) != true
  }
}

/// Confirms the exact title still resolves to the same live window element. A closed,
/// renamed, duplicated or replaced window fails.
package func verifyWindow(_ resolved: ResolvedWindow) throws {
  let current = try resolveWindow(pid: resolved.pid, title: resolved.title)
  guard CFEqual(current.element, resolved.element) else {
    throw CLIError("window changed during batch: \"\(resolved.title)\" was replaced")
  }
}

package struct AppInfo: Encodable, Sendable {
  package let pid: Int32
  package let name: String
  package let bundleId: String?
  package let windows: [String]
}

package func runningApps() -> [AppInfo] {
  // NSWorkspace only refreshes its app list when the run loop turns; the MCP server
  // otherwise blocks on stdin and would keep reporting its launch-time snapshot.
  RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
  let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }
  return apps.compactMap { app in
    let windows =
      (attribute(applicationElement(app.processIdentifier), kAXWindowsAttribute as CFString)
        as? [AXUIElement]) ?? []
    let titles = windows.map { windowTitle($0) }
    guard !titles.isEmpty else { return nil }
    return AppInfo(
      pid: app.processIdentifier, name: app.localizedName ?? "?",
      bundleId: app.bundleIdentifier, windows: titles)
  }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

package struct ScrollOutcome: Encodable, Sendable {
  package let direction: String
  package let pages: Double
  package let area: String
  package let before: Double?
  package let after: Double?
  package let changed: Bool
  package var dryRun: Bool? = nil
  package var error: String? = nil
}

private func scrollAreaCandidates(in window: AXUIElement) throws -> [AXUIElement] {
  let collected = collectNodes(window)
  guard !collected.truncated else {
    throw CLIError(
      "accessibility tree truncated while searching for a scroll area in window; refusing to act on incomplete results"
    )
  }
  return collected.nodes.filter { normalizedRole(role(of: $0)) == "AXScrollArea" }
}

private func scrollAreaLabel(_ area: AXUIElement) -> String {
  if let text = label(of: area) { return text }
  if isSecure(area) { return "(unnamed)" }
  for child in (attribute(area, axChildrenAttribute) as? [AXUIElement]) ?? [] {
    if normalizedRole(role(of: child)) == "AXScrollArea", let text = label(of: child) {
      return text
    }
  }
  return "(unnamed)"
}

/// Scrolls one window's scroll area and reports the observed position.
/// Prefers the vertical scrollbar value because it is readable and verifiable.
///
/// Unless `foreground`, page actions stop once an app that started behind comes to the front,
/// and the outcome carries the partial position and an `error`. A page action that fails after
/// the area moved is reported the same way. `willAct` runs after the lookup, before anything
/// is written.
package func scrollWindow(
  _ resolved: ResolvedWindow, direction: String, pages: Double, label wantedLabel: String?,
  foreground: Bool, willAct: () -> Void = {}
) throws -> ScrollOutcome {
  guard direction == "up" || direction == "down" else {
    throw CLIError("--direction must be up or down", code: 2)
  }
  guard pages > 0, pages <= 20 else { throw CLIError("--pages must be between 0 and 20", code: 2) }
  let wasFrontmost = foreground || isFrontmost(resolved.pid)
  var areas: [AXUIElement] = []
  for attempt in 0...10 {
    areas = try scrollAreaCandidates(in: resolved.element)
    if !areas.isEmpty { break }
    if attempt < 10 { Thread.sleep(forTimeInterval: 0.1) }
  }
  // Lookup may have retried while the window closed or was replaced; revalidate before acting.
  try verifyWindow(resolved)
  if let wantedLabel {
    areas = areas.filter { scrollAreaLabel($0) == wantedLabel }
    guard !areas.isEmpty else {
      throw CLIError("no scroll area labelled \"\(wantedLabel)\" in window \"\(resolved.title)\"")
    }
  }
  guard !areas.isEmpty else {
    throw CLIError("no scroll area in window \"\(resolved.title)\"")
  }
  guard areas.count == 1, let area = areas.first else {
    let names = areas.map { scrollAreaLabel($0) }
    throw CLIError(
      "ambiguous scroll area: \(areas.count) found (\(names.prefix(8).joined(separator: " | "))); pass --label"
    )
  }
  let areaName = scrollAreaLabel(area)
  let bar = axElement(attribute(area, kAXVerticalScrollBarAttribute as CFString))
  let before = bar.flatMap { numberAttribute($0, axValueAttribute) }
  let delta = pages * 0.2 * (direction == "down" ? 1 : -1)
  willAct()

  if let bar, let before {
    let target = min(max(before + delta, 0), 1)
    // Already at the limit. The page actions below wrap around there, so do not fall back.
    if abs(target - before) <= 0.0001 {
      return ScrollOutcome(
        direction: direction, pages: pages, area: areaName, before: before, after: before,
        changed: false)
    }
    if AXUIElementSetAttributeValue(bar, axValueAttribute, NSNumber(value: target)) == .success {
      // Wait long enough that a slow update is not scrolled a second time below.
      var after = numberAttribute(bar, axValueAttribute)
      for _ in 0..<6 where abs((after ?? before) - before) <= 0.0001 {
        Thread.sleep(forTimeInterval: 0.05)
        after = numberAttribute(bar, axValueAttribute)
      }
      if let after, abs(after - before) > 0.0001 {
        return ScrollOutcome(
          direction: direction, pages: pages, area: areaName, before: before, after: after,
          changed: true)
      }
    }
  }

  // Web content and some custom scroll views only expose the page actions.
  let action = direction == "down" ? "AXScrollDownByPage" : "AXScrollUpByPage"
  var actionNames: CFArray?
  let actionError = AXUIElementCopyActionNames(area, &actionNames)
  let actions = actionError == .success ? (actionNames as? [String]) ?? [] : []
  let count = Int(pages.rounded(.up))
  var performed = 0
  var stopped: String?
  if actions.contains(action) {
    for sent in 0..<count {
      if cameForwardAfterStep(resolved.pid, wasFrontmost: wasFrontmost) {
        stopped =
          "stopped: the target app came to the front during the scroll, after \(sent) of "
          + "\(count) page actions; the rest were not sent"
        break
      }
      guard AXUIElementPerformAction(area, action as CFString) == .success else { break }
      performed += 1
    }
    Thread.sleep(forTimeInterval: 0.05)
  }
  let after = bar.flatMap { numberAttribute($0, axValueAttribute) }
  let changed: Bool = {
    if let before, let after { return abs(after - before) > 0.0001 }
    return performed > 0
  }()
  if stopped == nil, changed, performed < count {
    stopped =
      "incomplete scroll: \(performed) of \(count) page actions succeeded and the rest were "
      + "not confirmed; inspect the window before scrolling again"
  }
  // A batch step reports only the error, so the position goes into it as well.
  if let message = stopped, let before, let after {
    stopped = message + " (scroll position \(after), was \(before))"
  }
  return ScrollOutcome(
    direction: direction, pages: pages, area: areaName, before: before, after: after,
    changed: changed, error: stopped)
}

package struct ScreenshotOutcome: Encodable, Sendable {
  package let path: String
  package let window: String
  package let windowNumber: Int
  package let width: Int
  package let height: Int
  package let bytes: Int
  package var dryRun: Bool? = nil
}

/// Validates a screenshot path without writing. Dry runs use it too, so both reject the same paths.
func screenshotOutputURL(_ path: String) throws -> URL {
  let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
  let directory = url.deletingLastPathComponent()
  var isDirectory: ObjCBool = false
  guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
    throw CLIError("output directory does not exist: \(directory.path)", code: 2)
  }
  guard isDirectory.boolValue else {
    throw CLIError("output directory is not a directory: \(directory.path)", code: 2)
  }
  guard url.pathExtension.lowercased() == "png" else {
    throw CLIError("--out must end in .png", code: 2)
  }
  if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
    isDirectory.boolValue
  {
    throw CLIError("--out is a directory: \(url.path)", code: 2)
  }
  return url
}

/// Captures only the resolved window. There is deliberately no full-screen mode.
package func captureWindow(_ resolved: ResolvedWindow, to path: String) throws -> ScreenshotOutcome
{
  guard CGPreflightScreenCaptureAccess() else {
    throw CLIError("Screen Recording permission is not granted for this process", code: 3)
  }
  let url = try screenshotOutputURL(path)
  guard let number = resolved.number else {
    throw CLIError("window \"\(resolved.title)\" has no window number")
  }
  guard
    let image = CGWindowListCreateImage(
      .null, .optionIncludingWindow, CGWindowID(number), [.boundsIgnoreFraming])
  else {
    throw CLIError("could not capture window \(number)")
  }
  let png = NSMutableData()
  guard
    let destination = CGImageDestinationCreateWithData(
      png as CFMutableData, UTType.png.identifier as CFString, 1, nil)
  else { throw CLIError("cannot write \(url.path)") }
  CGImageDestinationAddImage(destination, image, nil)
  guard CGImageDestinationFinalize(destination) else { throw CLIError("cannot write \(url.path)") }
  try writePrivateFile(png as Data, to: url)
  let bytes = png.length
  return ScreenshotOutcome(
    path: url.path, window: resolved.title, windowNumber: number, width: image.width,
    height: image.height, bytes: bytes)
}
