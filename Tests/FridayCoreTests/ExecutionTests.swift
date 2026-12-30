import CoreGraphics
import Foundation
import Testing

@testable import FridayCore

/// Everything here fails or returns before Accessibility is touched, so it needs no
/// permissions and cannot reach a real window.
private func request(_ op: String, steps: [Step]? = nil) -> ExecutionRequest {
  var request = ExecutionRequest(op: op)
  request.pid = 2_147_483_646
  request.window = "no such window"
  request.steps = steps
  return request
}

private let press = Step(op: "press", role: "button", label: "Go")
private let unrestrictedDryRun = ["--dry-run"]

private func temporaryDirectory() throws -> URL {
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("friday-tests-\(UUID().uuidString)")
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
  return url
}

/// The error description, or an empty string when `body` succeeds.
func failure<T>(_ body: () throws -> T) -> String {
  do {
    _ = try body()
    return ""
  } catch {
    return "\(error)"
  }
}

@Test func policyDefaultsAndWriteOptIn() throws {
  let server = try ExecutionPolicy(arguments: [])
  #expect(server.writeAccess == .readOnly && !server.allowsScreenshots && server.maxActions == 20)
  let cli = try ExecutionPolicy(arguments: [], defaultReadOnly: false)
  #expect(cli.writeAccess == .unrestricted && cli.maxActions == .max)
  #expect(throws: CLIError.self) { try ExecutionPolicy(arguments: ["--write"]) }
  let writer = try ExecutionPolicy(arguments: ["--write", "--allow-bundle", "a.b"])
  #expect(writer.allowsWrites(forBundle: "a.b"))
  #expect(!writer.allowsWrites(forBundle: "c.d") && !writer.allowsWrites(forBundle: nil))
}

@Test func readOnlyDeniesActionsAndScreenshots() throws {
  let policy = try ExecutionPolicy(arguments: [])
  #expect(
    failure { try execute(request("batch", steps: [press]), policy: policy) }
      .contains("read-only"))
  var shot = request("screenshot")
  shot.path = "/tmp/never.png"
  #expect(failure { try execute(shot, policy: policy) }.contains("--allow-screenshot"))
}

@Test func budgetAndValidationRejectTheWholeBatch() throws {
  let limited = try ExecutionPolicy(
    arguments: ["--max-actions", "1"] + unrestrictedDryRun, defaultReadOnly: false)
  #expect(
    failure { try execute(request("batch", steps: [press, press]), policy: limited) }
      .contains("action budget exceeded"))
  let open = try ExecutionPolicy(arguments: unrestrictedDryRun, defaultReadOnly: false)
  let broken = Step(op: "set", role: "textfield", label: "Email")
  #expect(
    failure { try execute(request("batch", steps: [press, broken]), policy: open) }
      .contains("set requires value"))
}

@Test func dryRunPlansWithoutResolvingAWindow() throws {
  let policy = try ExecutionPolicy(arguments: unrestrictedDryRun, defaultReadOnly: false)
  let data = try execute(request("batch", steps: [press]), policy: policy)
  let json = String(decoding: data, as: UTF8.self)
  #expect(json.contains(#""dryRun":true"#) && json.contains(#""completed":0"#))
}

@Test func dryRunScreenshotRejectsPathsThatCannotBeWritten() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let file = directory.appendingPathComponent("file")
  try Data().write(to: file)
  let policy = try ExecutionPolicy(arguments: unrestrictedDryRun, defaultReadOnly: false)
  func capture(_ url: URL) -> String {
    var shot = request("screenshot")
    shot.path = url.path
    return failure { try execute(shot, policy: policy) }
  }
  let output = directory.appendingPathComponent("window.png")
  #expect(capture(output).isEmpty)
  #expect(!FileManager.default.fileExists(atPath: output.path))
  #expect(capture(file.appendingPathComponent("window.png")).contains("not a directory"))
  #expect(capture(directory.appendingPathComponent("no/window.png")).contains("does not exist"))
  #expect(capture(directory.appendingPathComponent("window.jpg")).contains("must end in .png"))
}

@Test func privateOutputReplacesOnlyTheRequestedDirectoryEntry() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let original = directory.appendingPathComponent("original")
  let output = directory.appendingPathComponent("output.png")
  try Data("original".utf8).write(to: original)
  try FileManager.default.createSymbolicLink(at: output, withDestinationURL: original)
  try writePrivateFile(Data("private".utf8), to: output)
  let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
  #expect(attributes[.posixPermissions] as? Int == 0o600)
  #expect(try Data(contentsOf: original) == Data("original".utf8))
  #expect(try Data(contentsOf: output) == Data("private".utf8))
}

@Test func auditRequiresASingleLink() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let log = directory.appendingPathComponent("audit.jsonl")
  try Data().write(to: log)
  try FileManager.default.linkItem(at: log, to: directory.appendingPathComponent("other"))
  #expect(throws: CLIError.self) { try AuditLog(path: log.path) }
}

@Test func auditIsOwnerOnlyAndHoldsNoRequestContent() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let path = directory.appendingPathComponent("audit.jsonl").path
  let policy = try ExecutionPolicy(
    arguments: ["--audit", path] + unrestrictedDryRun, defaultReadOnly: false)
  var secret = request(
    "batch", steps: [Step(op: "set", role: "secretrole", label: "secretlabel", value: "hunter2")])
  secret.window = "secretwindow"
  secret.path = "/secretpath"
  _ = try execute(secret, policy: policy)
  secret.steps = [Step(op: "secretop")]
  #expect(failure { try execute(secret, policy: policy) }.contains("unknown op"))
  secret.op = "secretcommand"
  #expect(failure { try execute(secret, policy: policy) }.contains("unknown op"))
  let log = try AuditLog(path: path)
  try log.append(AuditEvent(event: .error, error: CLIError("target not found (hunter2)")))

  let text = try String(contentsOfFile: path, encoding: .utf8)
  #expect(!text.contains("secret") && !text.contains("hunter2"))
  struct Record: Decodable, Equatable {
    let event: String
    var op: String?
    var error: String?
  }
  let records = try text.split(separator: "\n").map {
    try JSONDecoder().decode(Record.self, from: Data($0.utf8))
  }
  #expect(
    records == [
      Record(event: "request", op: "batch"), Record(event: "result", op: "batch"),
      Record(event: "request", op: "batch"),
      Record(event: "error", op: "batch", error: "invalid-request"),
      // An unknown command name is request content, so it is left out.
      Record(event: "request"), Record(event: "error", error: "invalid-request"),
      Record(event: "error", error: "target-not-found"),
    ])
  let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
  #expect(mode == 0o600)
}

@Test func onlyARealUnmovedScrollOrAStepErrorIsAFailure() {
  func failed(_ json: String) -> Bool { isFailedOutcome(Data(json.utf8)) }
  #expect(failed(#"{"changed":false,"direction":"up"}"#))
  #expect(failed(#"{"completed":0,"error":"nope"}"#))
  #expect(!failed(#"{"changed":false,"dryRun":true}"#))
  #expect(!failed(#"{"changed":true}"#))
  #expect(!failed(#"{"completed":1,"steps":[{"changed":false}]}"#))
}

@Test func unwritableAuditFailsClosed() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(at: directory) }
  let link = directory.appendingPathComponent("audit.jsonl")
  try FileManager.default.createSymbolicLink(
    at: link, withDestinationURL: directory.appendingPathComponent("elsewhere"))
  let policy = try ExecutionPolicy(
    arguments: ["--audit", link.path] + unrestrictedDryRun, defaultReadOnly: false)
  #expect(
    failure { try execute(request("batch", steps: [press]), policy: policy) }
      .contains("cannot open audit log"))
}

@Test func backgroundModeRefusesOnlyWhatCouldInterruptTheUser() {
  func refused(_ action: InterruptingAction, front: Bool, foreground: Bool = false) -> Bool {
    interruptionRefusal(action, targetIsFrontmost: front, foreground: foreground) != nil
  }
  for action in [InterruptingAction.select, .menuPress] {
    #expect(refused(action, front: false) && refused(action, front: true))
  }
  for action in [InterruptingAction.focus, .typedSet] {
    #expect(refused(action, front: true) && !refused(action, front: false))
  }
  for action in [InterruptingAction.select, .menuPress, .focus, .typedSet] {
    #expect(!refused(action, front: true, foreground: true))
  }
  for role in ["AXPopUpButton", "AXMenuButton"] {
    #expect(InterruptingAction(pressingRole: role) == .menuPress)
  }
  for role in ["AXButton", "AXCheckBox", "AXRadioButton", "AXLink", "AXTabGroup", "AXComboBox"] {
    #expect(InterruptingAction(pressingRole: role) == nil)
  }
  func message(_ action: InterruptingAction) -> String {
    interruptionRefusal(action, targetIsFrontmost: true, foreground: false)?.description ?? ""
  }
  #expect(message(.menuPress).contains("changed nothing"))
  #expect(message(.typedSet).contains("direct write was attempted"))
  #expect(!message(.typedSet).contains("changed nothing"))
}

@Test func onlyAnActionThatMayHaveReachedTheAppIsReportedAsPossiblyRun() {
  func note(_ failure: String?, dispatched: Bool = true) -> String {
    cameForwardNote(failure: failure, dispatched: dispatched)
  }
  #expect(note(nil).hasSuffix("the step ran, so do not resend it"))
  #expect(note("press failed").contains("may have run, so inspect the window"))
  #expect(!note("target not found", dispatched: false).contains("may have run"))
  for refusal in ["refused, this step could interrupt the user", "refusing to write"] {
    #expect(!note(refusal).contains("may have run"))
  }
}

@Test func typingStopsOnLostFocusOrAnAppComingForward() {
  func stops(focused: Bool, front: Bool, foreground: Bool) -> Bool {
    typingStop(fieldFocused: focused, targetIsFrontmost: front, foreground: foreground) != nil
  }
  #expect(!stops(focused: true, front: false, foreground: false))
  #expect(stops(focused: true, front: true, foreground: false))
  #expect(!stops(focused: true, front: true, foreground: true))
  #expect(stops(focused: false, front: false, foreground: true))
}

@Test func onlyTheTargetMovingToTheFrontCounts() {
  #expect(targetCameForward(wasFrontmost: false, isFrontmost: true))
  // Another app coming forward, or the target already being there, is the user.
  #expect(!targetCameForward(wasFrontmost: false, isFrontmost: false))
  #expect(!targetCameForward(wasFrontmost: true, isFrontmost: true))
  #expect(!targetCameForward(wasFrontmost: true, isFrontmost: false))
}

@Test func selectIsRefusedBeforeAnyStepUnlessForeground() throws {
  let select = Step(op: "select", role: "popupbutton", label: "Plan", value: "Pro")
  let open = try ExecutionPolicy(arguments: unrestrictedDryRun, defaultReadOnly: false)
  var batch = request("batch", steps: [press, select])
  #expect(failure { try execute(batch, policy: open) }.contains("could interrupt the user"))
  batch.foreground = true
  #expect(failure { try execute(batch, policy: open) }.isEmpty)
  // Foreground is consent to interrupt, never a policy grant.
  let readOnly = try ExecutionPolicy(arguments: [])
  #expect(failure { try execute(batch, policy: readOnly) }.contains("read-only"))
}

@Test func missingWindowSaysWhy() {
  func message(locked: Bool = false, hidden: Bool = false, offScreen: Bool = false) -> String {
    windowNotFoundMessage(
      title: "T", pid: 1, available: [], screenLocked: locked, appHidden: hidden,
      offScreen: offScreen)
  }
  #expect(message(locked: true, hidden: true).hasPrefix("screen is locked"))
  #expect(message(hidden: true, offScreen: true).hasSuffix("the app is hidden"))
  #expect(message(offScreen: true).contains("another Space"))
  #expect(message() == #"window not found: "T" for pid 1"#)
}

@Test func windowNumberNeverComesFromAConflictingTitle() {
  let frame = CGRect(x: 10, y: 20, width: 300, height: 200)
  func entry(_ number: Int, _ title: String?, at frame: CGRect = frame) -> [String: Any] {
    var entry: [String: Any] = [
      kCGWindowNumber as String: number,
      kCGWindowBounds as String: frame.dictionaryRepresentation,
    ]
    entry[kCGWindowName as String] = title
    return entry
  }
  func number(_ onScreen: [[String: Any]], _ all: [[String: Any]] = []) -> Int? {
    matchingWindowNumber(title: "Target", frame: frame, in: [onScreen, all])
  }
  let elsewhere = frame.offsetBy(dx: 50, dy: 0)
  #expect(number([entry(1, "Sibling")]) == nil)
  // The target is off screen behind a visible sibling with the same frame.
  #expect(number([entry(1, "Sibling")], [entry(1, "Sibling"), entry(2, "Target")]) == 2)
  #expect(number([entry(1, "Target", at: elsewhere), entry(2, "Target")]) == 2)
  // Titles are missing without Screen Recording permission, so the frame has to do.
  #expect(number([entry(1, nil), entry(2, nil, at: elsewhere)]) == 1)
  #expect(number([entry(1, nil), entry(2, nil)]) == nil)
}
