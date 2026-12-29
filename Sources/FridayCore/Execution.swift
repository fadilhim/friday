import AppKit
import ApplicationServices
import Foundation

package struct Step: Codable, Sendable {
  package let op: String
  package var role: String?
  package var label: String?
  package var value: String?
  package var direction: String?
  package var pages: Double?
  package var timeoutMs: Double?
  package var checked: Bool?
  package var enabled: Bool?

  package init(
    op: String,
    role: String? = nil,
    label: String? = nil,
    value: String? = nil,
    direction: String? = nil,
    pages: Double? = nil,
    timeoutMs: Double? = nil,
    checked: Bool? = nil,
    enabled: Bool? = nil
  ) {
    self.op = op
    self.role = role
    self.label = label
    self.value = value
    self.direction = direction
    self.pages = pages
    self.timeoutMs = timeoutMs
    self.checked = checked
    self.enabled = enabled
  }
}

package struct StepResult: Encodable, Sendable {
  package let op: String
  package var role: String?
  package var label: String?
  package var method: String?
  package var before: Double?
  package var after: Double?
  package var changed: Bool?
  package var error: String?
}

package struct BatchOutcome: Encodable, Sendable {
  package let completed: Int
  package let total: Int
  package let steps: [StepResult]
  package let error: String?
  package var dryRun: Bool? = nil
}

package struct InspectOutcome: Encodable, Sendable {
  package let pid: Int32
  package let window: WindowInfo
  package let tree: [Node]
  package let truncated: Bool
}

package struct ErrorOutcome: Encodable, Sendable {
  package let error: String

  package init(error: String) {
    self.error = error
  }
}

package struct AppsOutcome: Encodable, Sendable {
  package let apps: [AppInfo]
}

/// Whether an outcome is a failure: a step error, or a real scroll that moved nothing.
/// Shared so the CLI exit code and the MCP `isError` flag cannot disagree.
package func isFailedOutcome(_ data: Data) -> Bool {
  struct Probe: Decodable {
    var error: String?
    var changed: Bool?
    var dryRun: Bool?
  }
  guard let probe = try? JSONDecoder().decode(Probe.self, from: data) else { return true }
  return probe.error != nil || (probe.changed == false && probe.dryRun != true)
}

package func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
  return try encoder.encode(value)
}

/// One driver command. The CLI builds it from flags; MCP decodes it from tool arguments.
package struct ExecutionRequest: Codable, Sendable {
  package var op: String
  package var pid: Int32?
  package var window: String?
  package var step: Step?
  package var steps: [Step]?
  package var direction: String?
  package var pages: Double?
  package var label: String?
  package var path: String?
  package var depth: Int?
  /// The user agreed that act or batch may interrupt them. See Background.swift.
  package var foreground: Bool?

  package init(op: String) {
    self.op = op
  }
}

private func requirePID(_ request: ExecutionRequest) throws -> pid_t {
  guard let pid = request.pid else { throw CLIError("missing --pid", code: 2) }
  guard pid > 0 else { throw CLIError("--pid must be a positive process id", code: 2) }
  return pid
}

private func requireWindowTitle(_ request: ExecutionRequest) throws -> String {
  guard let raw = request.window else { throw CLIError("missing --window", code: 2) }
  let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !title.isEmpty else {
    throw CLIError("--window must be an exact window title", code: 2)
  }
  return title
}

private func isMutating(_ op: String) -> Bool {
  switch op {
  case "press", "focus", "set", "scroll", "select": return true
  case "expect": return false
  default: return false
  }
}

private func expectTimeoutMs(_ step: Step) throws -> Double {
  let timeout = step.timeoutMs ?? 2000
  guard timeout.isFinite, timeout >= 0, timeout <= 10_000 else {
    throw CLIError("expect timeoutMs must be between 0 and 10000", code: 2)
  }
  return timeout
}

private func validateScroll(direction: String?, pages: Double?) throws -> (String, Double) {
  let resolvedDirection = direction ?? "down"
  guard resolvedDirection == "up" || resolvedDirection == "down" else {
    throw CLIError("--direction must be up or down", code: 2)
  }
  let resolvedPages = pages ?? 1
  guard resolvedPages.isFinite, resolvedPages > 0, resolvedPages <= 20 else {
    throw CLIError("--pages must be between 0 and 20", code: 2)
  }
  return (resolvedDirection, resolvedPages)
}

private func validateStep(_ step: Step) throws {
  switch step.op {
  case "press", "focus":
    guard let role = step.role, !role.isEmpty, let label = step.label, !label.isEmpty else {
      throw CLIError("\(step.op) requires role and label", code: 2)
    }
  case "set":
    guard let role = step.role, !role.isEmpty, let label = step.label, !label.isEmpty else {
      throw CLIError("set requires role and label", code: 2)
    }
    guard step.value != nil else { throw CLIError("set requires value", code: 2) }
  case "select":
    guard let role = step.role, !role.isEmpty, let label = step.label, !label.isEmpty else {
      throw CLIError("select requires role and label", code: 2)
    }
    guard let value = step.value, !value.isEmpty else {
      throw CLIError("select requires value", code: 2)
    }
  case "scroll":
    _ = try validateScroll(direction: step.direction, pages: step.pages)
    if let label = step.label, label.isEmpty {
      throw CLIError("scroll label must not be empty", code: 2)
    }
  case "expect":
    guard let role = step.role, !role.isEmpty, let label = step.label, !label.isEmpty else {
      throw CLIError("expect requires role and label", code: 2)
    }
    _ = try expectTimeoutMs(step)
  default:
    throw CLIError("unknown op \"\(step.op)\"", code: 2)
  }
}

private func enforceBudget(count: Int, policy: ExecutionPolicy) throws {
  guard count <= policy.maxActions else {
    throw CLIError(
      "action budget exceeded: \(count) requested, --max-actions is \(policy.maxActions)")
  }
}

private func bundleIdentifier(for pid: pid_t) -> String? {
  NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
}

private func requireWritePermission(policy: ExecutionPolicy, pid: pid_t) throws {
  guard policy.allowsWrites else {
    throw CLIError("policy denies write actions (read-only)")
  }
  if policy.writeAccess == .allowList {
    let bundle = bundleIdentifier(for: pid)
    guard policy.allowsWrites(forBundle: bundle) else {
      let described = bundle ?? "(unknown)"
      let allowed =
        policy.allowedBundles.isEmpty
        ? "(none)" : policy.allowedBundles.sorted().joined(separator: ", ")
      throw CLIError(
        "policy denies write actions for bundle \(described); allowed bundles: \(allowed)")
    }
  }
}

private func requireScreenshotPermission(policy: ExecutionPolicy) throws {
  guard policy.allowsScreenshots else {
    throw CLIError("policy denies screenshots (pass --allow-screenshot)")
  }
}

/// Refuses, before any step runs, the steps already known to be interrupting. Frontmost is
/// asked again at each step, because the user can switch apps during a batch.
private func refuseInterruptingSteps(
  _ steps: [Step], targetIsFrontmost: Bool, foreground: Bool
) throws {
  for step in steps {
    guard let action = InterruptingAction(rawValue: step.op),
      let refusal = interruptionRefusal(
        action, targetIsFrontmost: targetIsFrontmost, foreground: foreground)
    else { continue }
    throw refusal
  }
}

/// Executes one request under the given policy and returns the outcome as JSON.
///
/// `op` is `apps`, `inspect`, `act`, `batch`, `scroll` or `screenshot`. Validation,
/// policy and budget failures throw. Act/batch step failures are returned as a
/// BatchOutcome with an `error` string. An audit log that cannot be written is fatal.
package func execute(_ request: ExecutionRequest, policy: ExecutionPolicy) throws -> Data {
  let audit = try policy.auditPath.map { try AuditLog(path: $0) }
  func record(_ event: AuditEvent.Kind, error: (any Error)? = nil) throws {
    try audit?.append(AuditEvent(event: event, op: request.op, pid: request.pid, error: error))
  }
  try record(.request)
  do {
    return try executeRequest(request, policy: policy, audit: audit)
  } catch {
    try record(.error, error: error)
    throw error
  }
}

private func executeRequest(
  _ request: ExecutionRequest, policy: ExecutionPolicy, audit: AuditLog?
) throws -> Data {
  switch request.op {
  case "apps":
    try requireAccessibility()
    let output = try encodeJSON(AppsOutcome(apps: runningApps()))
    try audit?.append(AuditEvent(event: .result, op: request.op))
    return output

  case "inspect":
    let pid = try requirePID(request)
    let title = try requireWindowTitle(request)
    let depth = request.depth ?? 20
    guard depth > 0, depth <= 64 else { throw CLIError("--depth must be 1...64", code: 2) }
    try requireAccessibility()
    let window = try resolveWindow(pid: pid, title: title)
    var count = 0
    var truncated = false
    let root = observe(
      window.element, depth: 0, maxDepth: depth, maxNodes: 400, count: &count,
      truncated: &truncated)
    let outcome = InspectOutcome(
      pid: window.pid, window: WindowInfo(title: window.title, number: window.number),
      tree: root.map { [$0] } ?? [], truncated: truncated)
    let output = try encodeJSON(outcome)
    try audit?.append(AuditEvent(event: .result, op: request.op, pid: pid))
    return output

  case "act":
    let pid = try requirePID(request)
    let title = try requireWindowTitle(request)
    guard let step = request.step else { throw CLIError("missing --step", code: 2) }
    try validateStep(step)
    try enforceBudget(count: 1, policy: policy)
    if isMutating(step.op) {
      try requireWritePermission(policy: policy, pid: pid)
    }
    let foreground = request.foreground ?? false
    try refuseInterruptingSteps([step], targetIsFrontmost: false, foreground: foreground)
    if policy.dryRun {
      let outcome = BatchOutcome(
        completed: 0, total: 1,
        steps: [plannedStepResult(step)], error: nil, dryRun: true)
      let output = try encodeJSON(outcome)
      try audit?.append(
        AuditEvent(event: .result, op: request.op, pid: pid, changed: false, dryRun: true))
      return output
    }
    try requireAccessibility()
    let window = try resolveWindow(pid: pid, title: title)
    try refuseInterruptingSteps(
      [step], targetIsFrontmost: isFrontmost(pid), foreground: foreground)
    let outcome = try runBatch([step], window: window, foreground: foreground, audit: audit)
    return try encodeJSON(outcome)

  case "batch":
    let pid = try requirePID(request)
    let title = try requireWindowTitle(request)
    guard let steps = request.steps else { throw CLIError("missing --steps", code: 2) }
    guard !steps.isEmpty else { throw CLIError("steps must not be empty", code: 2) }
    for step in steps { try validateStep(step) }
    try enforceBudget(count: steps.count, policy: policy)
    if steps.contains(where: { isMutating($0.op) }) {
      try requireWritePermission(policy: policy, pid: pid)
    }
    let foreground = request.foreground ?? false
    try refuseInterruptingSteps(steps, targetIsFrontmost: false, foreground: foreground)
    if policy.dryRun {
      let outcome = BatchOutcome(
        completed: 0, total: steps.count,
        steps: steps.map(plannedStepResult), error: nil, dryRun: true)
      let output = try encodeJSON(outcome)
      try audit?.append(
        AuditEvent(event: .result, op: request.op, pid: pid, changed: false, dryRun: true))
      return output
    }
    try requireAccessibility()
    let window = try resolveWindow(pid: pid, title: title)
    try refuseInterruptingSteps(
      steps, targetIsFrontmost: isFrontmost(pid), foreground: foreground)
    let outcome = try runBatch(steps, window: window, foreground: foreground, audit: audit)
    return try encodeJSON(outcome)

  case "scroll":
    let pid = try requirePID(request)
    let title = try requireWindowTitle(request)
    let (direction, pages) = try validateScroll(
      direction: request.direction, pages: request.pages)
    if let label = request.label, label.isEmpty {
      throw CLIError("--label must not be empty", code: 2)
    }
    try enforceBudget(count: 1, policy: policy)
    try requireWritePermission(policy: policy, pid: pid)
    if policy.dryRun {
      let outcome = ScrollOutcome(
        direction: direction, pages: pages, area: request.label ?? "(dry-run)",
        before: nil, after: nil, changed: false, dryRun: true)
      let output = try encodeJSON(outcome)
      try audit?.append(
        AuditEvent(event: .result, op: request.op, pid: pid, changed: false, dryRun: true))
      return output
    }
    try requireAccessibility()
    let window = try resolveWindow(pid: pid, title: title)
    let wasFrontmost = isFrontmost(pid)
    var outcome = try scrollWindow(
      window, direction: direction, pages: pages, label: request.label, foreground: false)
    if outcome.error == nil, cameForwardAfterStep(pid, wasFrontmost: wasFrontmost) {
      outcome.error = "stopped: the target app came to the front during the scroll"
    }
    let output = try encodeJSON(outcome)
    try audit?.append(
      AuditEvent(event: .result, op: request.op, pid: pid, changed: outcome.changed))
    return output

  case "screenshot":
    let pid = try requirePID(request)
    let title = try requireWindowTitle(request)
    guard let rawPath = request.path, !rawPath.isEmpty else {
      throw CLIError("missing --out", code: 2)
    }
    try requireScreenshotPermission(policy: policy)
    if policy.dryRun {
      let expanded = (rawPath as NSString).expandingTildeInPath
      let url = URL(fileURLWithPath: expanded)
      let directory = url.deletingLastPathComponent()
      guard FileManager.default.fileExists(atPath: directory.path) else {
        throw CLIError("output directory does not exist: \(directory.path)", code: 2)
      }
      guard url.pathExtension.lowercased() == "png" else {
        throw CLIError("--out must end in .png", code: 2)
      }
      let outcome = ScreenshotOutcome(
        path: url.path, window: title, windowNumber: 0, width: 0, height: 0, bytes: 0,
        dryRun: true)
      let output = try encodeJSON(outcome)
      try audit?.append(
        AuditEvent(event: .result, op: request.op, pid: pid, changed: false, dryRun: true))
      return output
    }
    try requireAccessibility()
    let window = try resolveWindow(pid: pid, title: title)
    let outcome = try captureWindow(window, to: rawPath)
    let output = try encodeJSON(outcome)
    try audit?.append(AuditEvent(event: .result, op: request.op, pid: pid))
    return output

  default:
    throw CLIError("unknown op \"\(request.op)\"", code: 2)
  }
}

private func plannedStepResult(_ step: Step) -> StepResult {
  var result = StepResult(
    op: step.op, role: step.role.map(normalizedRole), label: step.label)
  result.method = "dry-run"
  result.changed = false
  return result
}

/// Runs steps sequentially. Stops at the first failure and never retries an action.
/// In background mode it also stops once the target app comes to the front.
private func runBatch(
  _ steps: [Step], window: ResolvedWindow, foreground: Bool, audit: AuditLog?
) throws -> BatchOutcome {
  var results: [StepResult] = []
  var completed = 0
  // Carried from step to step, so an app that activates itself late is still caught.
  var wasFrontmost = !foreground && isFrontmost(window.pid)
  for step in steps {
    try audit?.append(AuditEvent(event: .step, op: step.op, pid: window.pid))
    var result = StepResult(op: step.op, role: step.role, label: step.label)
    var failure: (any Error)?
    var started = false
    var dispatched = false
    do {
      if !foreground {
        let now = isFrontmost(window.pid)
        if targetCameForward(wasFrontmost: wasFrontmost, isFrontmost: now) {
          throw CLIError("stopped: the target app came to the front, so this step did not run")
        }
        wasFrontmost = now
      }
      started = true
      try verifyWindow(window)
      result = try runStep(
        step, window: window, foreground: foreground, dispatched: &dispatched)
      completed += 1
    } catch {
      failure = error
    }
    var message = failure.map { ($0 as? CLIError)?.description ?? String(describing: $0) }
    if started, !foreground, isMutating(step.op),
      cameForwardAfterStep(window.pid, wasFrontmost: wasFrontmost)
    {
      let note = cameForwardNote(failure: message, dispatched: dispatched)
      message = message.map { "\($0); \(note)" } ?? note
      failure = failure ?? CLIError(note)
    }
    result.error = message
    results.append(result)
    if let failure {
      try audit?.append(
        AuditEvent(event: .error, op: step.op, pid: window.pid, error: failure))
      return BatchOutcome(
        completed: completed, total: steps.count, steps: results, error: message)
    }
    try audit?.append(
      AuditEvent(event: .result, op: step.op, pid: window.pid, changed: result.changed))
  }
  return BatchOutcome(completed: completed, total: steps.count, steps: results, error: nil)
}

/// `dispatched` is set once the step goes on to act, after everything has been looked up.
private func runStep(
  _ step: Step, window: ResolvedWindow, foreground: Bool, dispatched: inout Bool
) throws -> StepResult {
  switch step.op {
  case "press", "focus", "set", "select":
    guard let role = step.role, let label = step.label else {
      throw CLIError("\(step.op) requires role and label", code: 2)
    }
    let target = try resolveTargetWhenReady(in: window.element, role: role, label: label)
    // Lookup may have retried; make sure the same window is still live before acting.
    try verifyWindow(window)
    dispatched = true
    switch step.op {
    case "press":
      if let action = InterruptingAction(pressingRole: FridayCore.role(of: target.element)),
        let refusal = interruptionRefusal(
          action, targetIsFrontmost: isFrontmost(window.pid), foreground: foreground)
      {
        throw refusal
      }
      try press(target)
      return StepResult(op: step.op, role: target.role, label: target.label)
    case "focus":
      if let refusal = interruptionRefusal(
        .focus, targetIsFrontmost: isFrontmost(window.pid), foreground: foreground)
      {
        throw refusal
      }
      let error = AXUIElementSetAttributeValue(
        target.element, axFocusedAttribute, kCFBooleanTrue)
      guard error == .success else {
        throw CLIError(
          "cannot focus \(target.role) \"\(target.label)\" (AXError \(error.rawValue))")
      }
      return StepResult(op: step.op, role: target.role, label: target.label)
    case "select":
      guard let value = step.value else {
        throw CLIError("select requires value", code: 2)
      }
      let method = try selectValue(target, window: window, value: value)
      return StepResult(op: step.op, role: target.role, label: target.label, method: method)
    default:
      guard let value = step.value else {
        throw CLIError("set requires value", code: 2)
      }
      let method = try setValue(target, window: window, value: value, foreground: foreground)
      return StepResult(op: step.op, role: target.role, label: target.label, method: method)
    }

  case "scroll":
    let outcome = try scrollWindow(
      window, direction: step.direction ?? "down", pages: step.pages ?? 1, label: step.label,
      foreground: foreground, willAct: { dispatched = true })
    if let error = outcome.error { throw CLIError(error) }
    guard outcome.changed else {
      throw CLIError("scroll did not move window \"\(window.title)\"")
    }
    return StepResult(
      op: step.op, label: outcome.area, before: outcome.before, after: outcome.after,
      changed: outcome.changed)

  case "expect":
    return try runExpect(step, window: window)

  default:
    throw CLIError("unknown op \"\(step.op)\"", code: 2)
  }
}

private func expectCondition(_ target: Target, step: Step) -> Bool {
  if let value = step.value, observedValue(target.element) != value { return false }
  if let checked = step.checked, observedChecked(target.element) != checked { return false }
  if let enabled = step.enabled, boolAttribute(target.element, axEnabledAttribute) != enabled {
    return false
  }
  return true
}

/// Polls the window for a target assertion within the bounded timeoutMs budget.
private func runExpect(_ step: Step, window: ResolvedWindow) throws -> StepResult {
  guard let role = step.role, let label = step.label else {
    throw CLIError("expect requires role and label", code: 2)
  }
  let timeoutMs = try expectTimeoutMs(step)
  let wantedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
  let normalized = normalizedRole(role)
  let deadline = Date().addingTimeInterval(timeoutMs / 1000.0)
  var lastNotFound: String?

  while true {
    try verifyWindow(window)
    do {
      let target = try resolveTarget(in: window.element, role: role, label: label)
      if step.value != nil || step.checked != nil {
        guard !isSecure(target.element) else {
          throw CLIError(
            "cannot verify value of secure field \(target.role) \"\(target.label)\"")
        }
      }
      if expectCondition(target, step: step) {
        return StepResult(op: step.op, role: target.role, label: target.label)
      }
    } catch let error as CLIError {
      guard error.description.hasPrefix("target not found") else { throw error }
      lastNotFound = error.description
    }

    if Date() >= deadline {
      let suffix = lastNotFound.map { ": \($0)" } ?? ": observed state did not match"
      throw CLIError(
        "expect timed out after \(Int(timeoutMs))ms for \(normalized) \"\(wantedLabel)\"\(suffix)")
    }
    let remaining = deadline.timeIntervalSinceNow
    if remaining > 0 {
      Thread.sleep(forTimeInterval: min(0.1, remaining))
    }
  }
}
