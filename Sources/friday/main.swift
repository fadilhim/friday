import Foundation
import FridayCore

let usage = """
  friday — window-scoped macOS accessibility CLI

  Usage:
    friday apps
    friday inspect --pid <pid> --window <exact title> [--depth 20]
    friday act     --pid <pid> --window <exact title> --step '<json>' [--foreground]
    friday batch   --pid <pid> --window <exact title> (--steps '<json>' | --steps-file <path> | --steps -) [--foreground]
    friday scroll  --pid <pid> --window <exact title> --direction up|down [--pages 1] [--label <area>]
    friday screenshot --pid <pid> --window <exact title> --out <path.png>
    friday mcp     [policy options]      MCP server on stdio, read-only by default
    friday setup   <claude|codex|cursor|t3|skill|browser|remove|doctor>

  Steps:
    {"op":"press","role":"button","label":"Continue"}
    {"op":"set","role":"textfield","label":"Email","value":"case@example.invalid"}
    {"op":"focus","role":"textfield","label":"Email"}
    {"op":"select","role":"popupbutton","label":"Plan","value":"Pro"}
    {"op":"expect","role":"checkbox","label":"Terms","checked":true,"timeoutMs":2000}
    {"op":"scroll","direction":"down","pages":1,"label":"optional scroll area"}

  Steps that could interrupt the user (select, pressing a pop-up or menu button, and focus or
  typing in the frontmost app) are refused. Pass --foreground to act or batch only after the
  user agreed.

  Policy options (CLI commands are unrestricted unless one is passed):
    --read-only, --write, --allow-bundle <id>, --allow-site <origin>, --allow-all-sites,
    --block-site <domain>, --allow-screenshot, --dry-run, --max-actions <n>, --audit <path>

  Targeting is always pid + exact window title. Every action re-resolves exactly one
  role+label inside that window; missing, changed or duplicate targets fail closed.
  No screenshots are taken unless the screenshot command runs.
  """

private let policySwitches: Set = [
  "--write", "--read-only", "--allow-all-sites", "--allow-screenshot", "--dry-run",
]
private let policyValues: Set = [
  "--allow-bundle", "--allow-site", "--block-site", "--max-actions", "--audit",
]

/// Options each command accepts, besides `--help` and the policy options.
private let commandOptions: [String: Set<String>] = [
  "apps": [],
  "inspect": ["pid", "window", "depth"],
  "act": ["pid", "window", "step", "foreground"],
  "batch": ["pid", "window", "steps", "steps-file", "foreground"],
  "scroll": ["pid", "window", "direction", "pages", "label"],
  "screenshot": ["pid", "window", "out"],
]

/// Command options split into command arguments and execution-policy flags.
struct Options {
  var values: [String: String] = [:]
  var policy: [String] = []

  /// Rejects options outside `allowed`; nil skips that check.
  init(_ arguments: [String], allowed: Set<String>?) throws {
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      guard argument.hasPrefix("--") else {
        throw CLIError("unexpected argument: \(argument)", code: 2)
      }
      index += 1
      let name = String(argument.dropFirst(2))
      if argument == "--help" {
        values["help"] = "1"
      } else if policySwitches.contains(argument) {
        policy.append(argument)
      } else if let allowed, !policyValues.contains(argument), !allowed.contains(name) {
        throw CLIError("unknown option for this command: \(argument)", code: 2)
      } else if argument == "--foreground" {
        values["foreground"] = "1"
      } else {
        guard index < arguments.count else {
          throw CLIError("missing value for \(argument)", code: 2)
        }
        if policyValues.contains(argument) {
          policy += [argument, arguments[index]]
        } else {
          values[name] = arguments[index]
        }
        index += 1
      }
    }
  }

  func required(_ key: String) throws -> String {
    guard let value = values[key], !value.isEmpty else {
      throw CLIError("missing --\(key)", code: 2)
    }
    return value
  }

  func number(_ key: String) throws -> Double? {
    guard let raw = values[key] else { return nil }
    guard let value = Double(raw), value.isFinite else {
      throw CLIError("--\(key) must be a number", code: 2)
    }
    return value
  }

  func pid() throws -> pid_t {
    guard let value = pid_t(try required("pid")), value > 0 else {
      throw CLIError("--pid must be a positive process id", code: 2)
    }
    return value
  }
}

private func decodeJSONArgument<T: Decodable>(_ raw: String, as type: T.Type, name: String) throws
  -> T
{
  do {
    return try JSONDecoder().decode(type, from: Data(raw.utf8))
  } catch {
    throw CLIError("invalid \(name) JSON: \(error)", code: 2)
  }
}

private func readSteps(_ options: Options) throws -> [Step] {
  guard options.values["steps"] == nil || options.values["steps-file"] == nil else {
    throw CLIError("--steps and --steps-file cannot be combined", code: 2)
  }
  let raw: String
  if let inline = options.values["steps"] {
    raw =
      inline == "-"
      ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
      : inline
  } else if let path = options.values["steps-file"] {
    raw = try String(contentsOfFile: path, encoding: .utf8)
  } else {
    throw CLIError("provide --steps '<json>', --steps-file <path>, or --steps -", code: 2)
  }
  return try decodeJSONArgument(raw, as: [Step].self, name: "steps")
}

private func makeRequest(_ command: String, _ options: Options) throws -> ExecutionRequest {
  var request = ExecutionRequest(op: command)
  request.foreground = options.values["foreground"] != nil
  if command == "apps" { return request }
  request.pid = try options.pid()
  request.window = try options.required("window")
  switch command {
  case "inspect":
    if let depth = try options.number("depth") {
      guard let exact = Int(exactly: depth) else {
        throw CLIError("--depth must be 1...64", code: 2)
      }
      request.depth = exact
    }
  case "act":
    request.step = try decodeJSONArgument(
      try options.required("step"), as: Step.self, name: "step")
  case "batch":
    request.steps = try readSteps(options)
  case "scroll":
    request.direction = options.values["direction"]
    request.pages = try options.number("pages")
    request.label = options.values["label"]
  case "screenshot":
    request.path = try options.required("out")
  default:
    break
  }
  return request
}

private func emit(_ data: Data) {
  FileHandle.standardOutput.write(data + Data("\n".utf8))
}

/// Diagnostics for the modes whose stdout carries a protocol: the MCP server and native host.
func logToStandardError(_ message: String) {
  try? FileHandle.standardError.write(contentsOf: Data("F.R.I.D.A.Y \(message)\n".utf8))
}

func run(_ arguments: [String]) throws {
  guard let command = arguments.first, !["-h", "--help", "help"].contains(command) else {
    print(usage)
    return
  }
  let rest = Array(arguments.dropFirst())
  // Chrome launches this binary as the extension's native messaging host.
  if command == browserExtensionOrigin { runNativeHost() }
  if command == "mcp" { return try runMCP(rest) }
  if command == "setup" { return try runSetup(rest) }

  let allowed = commandOptions[command]
  let options = try Options(rest, allowed: allowed)
  if options.values["help"] != nil {
    print(usage)
    return
  }
  guard allowed != nil else {
    throw CLIError("unknown command \"\(command)\"", code: 2)
  }
  let policy = try ExecutionPolicy(arguments: options.policy, defaultReadOnly: false)
  let output = try execute(try makeRequest(command, options), policy: policy)
  emit(output)
  if isFailedOutcome(output) { exit(1) }
}

do {
  try run(Array(CommandLine.arguments.dropFirst()))
} catch {
  let failure = error as? CLIError
  if let data = try? encodeJSON(ErrorOutcome(error: failure?.description ?? "\(error)")) {
    emit(data)
  }
  exit(failure?.exitCode ?? 1)
}
