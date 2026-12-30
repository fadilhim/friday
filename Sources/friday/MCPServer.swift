import CoreFoundation
import Foundation
import FridayCore

/// Runs the Foundation-only MCP stdio server.
///
/// `arguments` are the policy arguments that follow the `mcp` verb
/// (`--allow-bundle`, `--allow-site`, `--allow-all-sites`, `--block-site`, `--write`,
/// `--read-only`, `--allow-screenshot`, `--dry-run`, `--max-actions`, `--audit`). The default is
/// read-only.
/// Once serving, stdout carries JSON-RPC messages only; diagnostics go to stderr.
func runMCP(_ arguments: [String]) throws {
  var policyArguments = arguments
  if policyArguments.first == "mcp" {
    policyArguments.removeFirst()
  }
  let policy = try ExecutionPolicy(arguments: policyArguments)
  // A client that closed stdout must surface as a write error, not kill the process silently.
  signal(SIGPIPE, SIG_IGN)
  var server = MCPServer(policy: policy)
  server.serve()
}

private let mcpProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
private let mcpPreferredProtocolVersion = "2025-06-18"
private let mcpMaximumMessageBytes = 1_048_576

private struct MCPRequestError: Error {
  let code: Int
  let message: String
}

struct MCPArgumentError: Error {
  let message: String
}

private struct MCPServer {
  let policy: ExecutionPolicy
  var initialized = false

  // Reads newline-delimited JSON-RPC messages serially until EOF.
  // Oversized lines are discarded up to the next newline and reported without
  // affecting later messages.
  mutating func serve() {
    var buffer = Data()
    var dropping = false
    var chunk = [UInt8](repeating: 0, count: 65_536)

    while true {
      // POSIX read returns what is available; FileHandle would wait to fill the buffer.
      let count = read(STDIN_FILENO, &chunk, chunk.count)
      if count < 0, errno == EINTR { continue }
      if count < 0 {
        exitAfterTransportFailure("cannot read stdin: \(String(cString: strerror(errno)))")
      }
      if count == 0 { break }
      for byte in chunk[..<count] {
        if byte == 0x0A {
          if dropping {
            dropping = false
            buffer.removeAll(keepingCapacity: true)
            sendError(id: NSNull(), code: -32600, message: "Request exceeds the message size limit")
            continue
          }
          let line = buffer
          buffer.removeAll(keepingCapacity: true)
          processLine(line)
        } else if !dropping {
          buffer.append(byte)
          if buffer.count > mcpMaximumMessageBytes {
            dropping = true
            buffer.removeAll(keepingCapacity: false)
          }
        }
      }
    }

    if dropping {
      sendError(id: NSNull(), code: -32600, message: "Request exceeds the message size limit")
    } else if !buffer.isEmpty {
      processLine(buffer)
    }
  }

  private mutating func processLine(_ rawLine: Data) {
    var line = rawLine
    while let last = line.last, last == 0x0D || last == 0x20 || last == 0x09 {
      line.removeLast()
    }
    while let first = line.first, first == 0x20 || first == 0x09 {
      line.removeFirst()
    }
    if line.isEmpty { return }

    let parsed: Any
    do {
      parsed = try JSONSerialization.jsonObject(with: line)
    } catch {
      sendError(id: NSNull(), code: -32700, message: "Parse error")
      return
    }

    guard let request = parsed as? [String: Any] else {
      sendError(id: NSNull(), code: -32600, message: "Invalid Request")
      return
    }

    let hasID = request.keys.contains("id")
    let rawID = request["id"] ?? NSNull()
    if hasID && !isValidRequestID(rawID) {
      sendError(id: NSNull(), code: -32600, message: "Invalid Request: invalid id")
      return
    }

    guard (request["jsonrpc"] as? String) == "2.0" else {
      sendError(
        id: hasID ? rawID : NSNull(), code: -32600, message: "Invalid Request: jsonrpc must be 2.0")
      return
    }
    guard let method = request["method"] as? String, !method.isEmpty else {
      sendError(
        id: hasID ? rawID : NSNull(), code: -32600, message: "Invalid Request: missing method")
      return
    }

    let params = request["params"]
    if let params, !(params is [String: Any]) {
      if hasID {
        sendError(id: rawID, code: -32602, message: "Invalid params: params must be an object")
      }
      return
    }

    // Notifications need no response. `notifications/initialized` changes nothing either: only an
    // answered initialize request opens the session.
    if !hasID { return }

    handleRequest(id: rawID, method: method, params: params as? [String: Any])
  }

  private func isValidRequestID(_ value: Any) -> Bool {
    if value is String || value is NSNull { return true }
    if let number = value as? NSNumber {
      return CFGetTypeID(number) != CFBooleanGetTypeID()
    }
    return false
  }

  private mutating func handleRequest(id: Any, method: String, params: [String: Any]?) {
    switch method {
    case "initialize":
      handleInitialize(id: id, params: params)
    case "ping":
      sendResult(id: id, result: [String: Any]())
    case "tools/list":
      guard initialized else {
        sendError(id: id, code: -32002, message: "Server not initialized")
        return
      }
      sendResult(id: id, result: ["tools": mcpToolDefinitions()])
    case "tools/call":
      guard initialized else {
        sendError(id: id, code: -32002, message: "Server not initialized")
        return
      }
      do {
        let result = try callTool(params: params)
        sendResult(id: id, result: result)
      } catch let error as MCPRequestError {
        sendError(id: id, code: error.code, message: error.message)
      } catch let error as MCPArgumentError {
        sendError(id: id, code: -32602, message: error.message)
      } catch {
        sendError(id: id, code: -32603, message: "Internal error: \(error)")
      }
    default:
      sendError(id: id, code: -32601, message: "Method not found: \(method)")
    }
  }

  private mutating func handleInitialize(id: Any, params: [String: Any]?) {
    var requestedVersion: String?
    if let params {
      if let value = params["protocolVersion"] {
        guard let version = value as? String else {
          sendError(
            id: id, code: -32602, message: "Invalid params: protocolVersion must be a string")
          return
        }
        requestedVersion = version
      }
    }
    let negotiated =
      requestedVersion.flatMap { mcpProtocolVersions.contains($0) ? $0 : nil }
      ?? mcpPreferredProtocolVersion
    initialized = true
    sendResult(
      id: id,
      result: [
        "protocolVersion": negotiated,
        "capabilities": [
          "tools": ["listChanged": false]
        ],
        "serverInfo": [
          "name": "friday",
          "version": "1.0.0",
        ],
      ])
  }

  private mutating func callTool(params: [String: Any]?) throws -> [String: Any] {
    guard let params else {
      throw MCPRequestError(code: -32602, message: "tools/call requires params")
    }
    guard let name = params["name"] as? String, !name.isEmpty else {
      throw MCPRequestError(code: -32602, message: "tools/call requires a tool name")
    }
    let rawArguments = params["arguments"] ?? [String: Any]()
    guard let arguments = rawArguments as? [String: Any] else {
      throw MCPRequestError(code: -32602, message: "tools/call arguments must be an object")
    }

    switch name {
    case "friday_apps":
      try rejectUnknownKeys(arguments, allowed: [], tool: name)
      return executeApps()

    case "friday_inspect":
      try rejectUnknownKeys(arguments, allowed: ["pid", "window"], tool: name)
      let target = try parseTarget(arguments)
      return awaitEngine([
        "op": "inspect",
        "pid": target.pid,
        "window": target.window,
      ])

    case "friday_act":
      try rejectUnknownKeys(
        arguments, allowed: ["pid", "window", "step", "foreground"], tool: name)
      let target = try parseTarget(arguments)
      let foreground = try parseForeground(arguments)
      guard let step = arguments["step"] else {
        throw MCPArgumentError(message: "friday_act requires step")
      }
      try validateStep(step, context: "friday_act.step")
      return awaitEngine([
        "op": "act",
        "pid": target.pid,
        "window": target.window,
        "step": step,
        "foreground": foreground,
      ])

    case "friday_batch":
      try rejectUnknownKeys(
        arguments, allowed: ["pid", "window", "steps", "foreground"], tool: name)
      let target = try parseTarget(arguments)
      let foreground = try parseForeground(arguments)
      guard let steps = arguments["steps"] as? [Any], !steps.isEmpty else {
        throw MCPArgumentError(message: "friday_batch requires a non-empty steps array")
      }
      for (index, step) in steps.enumerated() {
        try validateStep(step, context: "friday_batch.steps[\(index)]")
      }
      return awaitEngine([
        "op": "batch",
        "pid": target.pid,
        "window": target.window,
        "steps": steps,
        "foreground": foreground,
      ])

    case "friday_scroll":
      try rejectUnknownKeys(
        arguments, allowed: ["pid", "window", "direction", "pages", "label"], tool: name)
      let target = try parseTarget(arguments)
      var payload: [String: Any] = [
        "op": "scroll",
        "pid": target.pid,
        "window": target.window,
      ]
      if let directionValue = arguments["direction"] {
        guard let direction = directionValue as? String, direction == "up" || direction == "down"
        else {
          throw MCPArgumentError(message: "friday_scroll direction must be \"up\" or \"down\"")
        }
        payload["direction"] = direction
      }
      if let pagesValue = arguments["pages"] {
        guard let pages = numberValue(pagesValue), pages > 0, pages <= 20 else {
          throw MCPArgumentError(message: "friday_scroll pages must be between 0 and 20")
        }
        payload["pages"] = pages
      }
      if let labelValue = arguments["label"] {
        guard let label = labelValue as? String, !label.isEmpty else {
          throw MCPArgumentError(message: "friday_scroll label must be a non-empty string")
        }
        payload["label"] = label
      }
      return awaitEngine(payload)

    case "friday_screenshot":
      try rejectUnknownKeys(arguments, allowed: ["pid", "window"], tool: name)
      let target = try parseTarget(arguments)
      return executeScreenshot(pid: target.pid, window: target.window)

    default:
      guard let op = mcpBrowserOp(name) else {
        throw MCPRequestError(code: -32602, message: "Unknown tool: \(name)")
      }
      return runBrowserTool(try mcpBrowserRequest(op, arguments))
    }
  }

  private func parseTarget(_ arguments: [String: Any]) throws -> (pid: Int, window: String) {
    guard let pidValue = arguments["pid"], let pid = integerValue(pidValue), pid > 0,
      pid <= Int(Int32.max)
    else {
      throw MCPArgumentError(message: "pid must be a positive integer")
    }
    guard let window = arguments["window"] as? String, !window.isEmpty else {
      throw MCPArgumentError(message: "window must be a non-empty string")
    }
    return (pid, window)
  }

  private func parseForeground(_ arguments: [String: Any]) throws -> Bool {
    guard let value = arguments["foreground"] else { return false }
    guard let foreground = booleanValue(value) else {
      throw MCPArgumentError(message: "foreground must be a boolean")
    }
    return foreground
  }

  private func validateStep(_ value: Any, context: String) throws {
    guard let step = value as? [String: Any] else {
      throw MCPArgumentError(message: "\(context) must be an object")
    }
    guard let op = step["op"] as? String else {
      throw MCPArgumentError(message: "\(context) requires op")
    }

    func rejectExtra(_ allowed: Set<String>) throws {
      for key in step.keys where key != "op" && !allowed.contains(key) {
        throw MCPArgumentError(message: "\(context) step \(op) does not accept \"\(key)\"")
      }
    }
    func requireString(_ key: String, allowEmpty: Bool = false) throws -> String {
      guard let value = step[key] as? String, allowEmpty || !value.isEmpty else {
        throw MCPArgumentError(
          message: "\(context) step \(op) requires a \(allowEmpty ? "" : "non-empty ")string \(key)"
        )
      }
      return value
    }

    switch op {
    case "press", "focus":
      try rejectExtra(["role", "label"])
      _ = try requireString("role")
      _ = try requireString("label")
    case "set":
      try rejectExtra(["role", "label", "value"])
      _ = try requireString("role")
      _ = try requireString("label")
      guard let value = step["value"] as? String else {
        throw MCPArgumentError(message: "\(context) step set requires string value")
      }
      _ = value
    case "scroll":
      try rejectExtra(["direction", "pages", "label"])
      if let directionValue = step["direction"] {
        guard let direction = directionValue as? String, direction == "up" || direction == "down"
        else {
          throw MCPArgumentError(
            message: "\(context) step scroll direction must be \"up\" or \"down\"")
        }
      }
      if let pagesValue = step["pages"] {
        guard let pages = numberValue(pagesValue), pages > 0, pages <= 20 else {
          throw MCPArgumentError(message: "\(context) step scroll pages must be between 0 and 20")
        }
      }
      if let labelValue = step["label"] {
        guard let label = labelValue as? String, !label.isEmpty else {
          throw MCPArgumentError(message: "\(context) step scroll label must be a non-empty string")
        }
      }
    case "expect":
      try rejectExtra(["role", "label", "value", "checked", "enabled", "timeoutMs"])
      _ = try requireString("role")
      _ = try requireString("label")
      if let value = step["value"], !(value is String) {
        throw MCPArgumentError(message: "\(context) step expect value must be a string")
      }
      if let checked = step["checked"], booleanValue(checked) == nil {
        throw MCPArgumentError(message: "\(context) step expect checked must be a boolean")
      }
      if let timeout = step["timeoutMs"] {
        guard let milliseconds = numberValue(timeout), (0...10_000).contains(milliseconds) else {
          throw MCPArgumentError(message: "\(context) step expect timeoutMs must be 0...10000")
        }
      }
      if let enabled = step["enabled"], booleanValue(enabled) == nil {
        throw MCPArgumentError(message: "\(context) step expect enabled must be a boolean")
      }
    case "select":
      try rejectExtra(["role", "label", "value"])
      _ = try requireString("role")
      _ = try requireString("label")
      _ = try requireString("value")
    default:
      throw MCPArgumentError(message: "\(context) has unknown op \"\(op)\"")
    }
  }

  private func executeApps() -> [String: Any] {
    awaitEngine(["op": "apps"])
  }

  private func runEngine(_ payload: [String: Any]) throws -> Data {
    let data = try JSONSerialization.data(withJSONObject: payload)
    let request: ExecutionRequest
    do {
      request = try JSONDecoder().decode(ExecutionRequest.self, from: data)
    } catch {
      throw CLIError("invalid tool arguments", code: 2)
    }
    return try execute(request, policy: policy)
  }

  private func awaitEngine(_ payload: [String: Any]) -> [String: Any] {
    do {
      return formatEngineOutput(try runEngine(payload))
    } catch {
      return errorToolResult(String(describing: error))
    }
  }

  private func formatEngineOutput(_ data: Data) -> [String: Any] {
    var result: [String: Any] = [
      "content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]
    ]
    if isFailedOutcome(data) { result["isError"] = true }
    return result
  }

  private func runBrowserTool(_ request: BrowserRequest) -> [String: Any] {
    do {
      let output = try executeBrowser(request, policy: policy)
      guard request.op == .screenshot, !policy.dryRun else { return formatEngineOutput(output) }
      guard let result = try JSONSerialization.jsonObject(with: output) as? [String: Any],
        let image = result["data"] as? String
      else { return errorToolResult("screenshot did not produce an image") }
      return ["content": [["type": "image", "data": image, "mimeType": "image/png"]]]
    } catch {
      return errorToolResult(String(describing: error))
    }
  }

  private func errorToolResult(_ message: String) -> [String: Any] {
    let text = message.isEmpty ? "Tool execution failed" : message
    return [
      "content": [["type": "text", "text": text]],
      "isError": true,
    ]
  }

  private func executeScreenshot(pid: Int, window: String) -> [String: Any] {
    let directory: URL
    do {
      directory = try makePrivateTemporaryDirectory()
    } catch {
      return errorToolResult("cannot create screenshot directory: \(error)")
    }
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("window.png")

    do {
      let output = try runEngine([
        "op": "screenshot", "pid": pid, "window": window, "path": file.path,
      ])
      if policy.dryRun { return formatEngineOutput(output) }
      guard let image = try? Data(contentsOf: file), !image.isEmpty else {
        return errorToolResult("screenshot did not produce an image")
      }
      return [
        "content": [
          ["type": "image", "data": image.base64EncodedString(), "mimeType": "image/png"]
        ]
      ]
    } catch {
      return errorToolResult(String(describing: error))
    }
  }

  private func makePrivateTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("friday-mcp-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    return directory
  }

  private func sendResult(id: Any, result: Any) {
    send(["jsonrpc": "2.0", "id": id, "result": result])
  }

  private func sendError(id: Any, code: Int, message: String) {
    send([
      "jsonrpc": "2.0",
      "id": id,
      "error": ["code": code, "message": message],
    ])
  }

  private func send(_ object: [String: Any]) {
    do {
      var line = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
      line.append(0x0A)
      try FileHandle.standardOutput.write(contentsOf: line)
    } catch {
      exitAfterTransportFailure("cannot send a response: \(error)")
    }
  }

  /// Stops serving: acting on more requests is unsafe when their replies cannot be delivered.
  private func exitAfterTransportFailure(_ message: String) -> Never {
    logToStandardError("MCP server: \(message)")
    exit(1)
  }
}

func rejectUnknownKeys(_ arguments: [String: Any], allowed: Set<String>, tool: String)
  throws
{
  for key in arguments.keys where !allowed.contains(key) {
    throw MCPArgumentError(message: "\(tool) does not accept argument \"\(key)\"")
  }
}

func integerValue(_ value: Any) -> Int? {
  guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
    return nil
  }
  return Int(exactly: number.doubleValue)
}

/// Accepts JSON true and false only. `as? Bool` would also accept the numbers 0 and 1.
func booleanValue(_ value: Any) -> Bool? {
  guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
    return nil
  }
  return number.boolValue
}

func numberValue(_ value: Any) -> Double? {
  guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
    return nil
  }
  return number.doubleValue
}

private func mcpTargetProperties() -> [String: Any] {
  [
    "pid": [
      "type": "integer",
      "minimum": 1,
      "description": "Process id of the app that owns the window.",
    ],
    "window": [
      "type": "string",
      "minLength": 1,
      "description": "Exact window title. There is no frontmost-window fallback.",
    ],
  ]
}

private func mcpStepSchema() -> [String: Any] {
  let role: [String: Any] = [
    "type": "string", "minLength": 1,
    "description": "Accessibility role, for example button or textfield.",
  ]
  let label: [String: Any] = [
    "type": "string", "minLength": 1, "description": "Exact control label or title.",
  ]
  func branch(_ op: String, properties: [String: Any], required: [String]) -> [String: Any] {
    var fields = properties
    fields["op"] = ["const": op]
    return [
      "type": "object",
      "properties": fields,
      "required": ["op"] + required,
      "additionalProperties": false,
    ]
  }
  return [
    "oneOf": [
      branch("press", properties: ["role": role, "label": label], required: ["role", "label"]),
      branch("focus", properties: ["role": role, "label": label], required: ["role", "label"]),
      branch(
        "set",
        properties: [
          "role": role,
          "label": label,
          "value": ["type": "string", "description": "Text to write and read back."],
        ],
        required: ["role", "label", "value"]),
      branch(
        "scroll",
        properties: [
          "direction": ["type": "string", "enum": ["up", "down"]],
          "pages": ["type": "number", "exclusiveMinimum": 0, "maximum": 20],
          "label": [
            "type": "string", "minLength": 1, "description": "Optional scroll area label.",
          ],
        ],
        required: []),
      branch(
        "expect",
        properties: [
          "role": role,
          "label": label,
          "value": ["type": "string"],
          "checked": ["type": "boolean"],
          "enabled": ["type": "boolean"],
          "timeoutMs": ["type": "number", "minimum": 0, "maximum": 10_000],
        ],
        required: ["role", "label"]),
      branch(
        "select",
        properties: [
          "role": role,
          "label": label,
          "value": ["type": "string", "minLength": 1],
        ],
        required: ["role", "label", "value"]),
    ]
  ]
}

private func mcpForegroundSchema() -> [String: Any] {
  [
    "type": "boolean",
    "description":
      "Allow steps that could interrupt the user (select, pressing a pop-up or menu button, and focus or typing in the frontmost app). Defaults to false. Ask the user before setting it.",
  ]
}

private func mcpToolDefinitions() -> [[String: Any]] {
  let targetProperties = mcpTargetProperties()
  func targetSchema(extra: [String: Any] = [:], requiredExtra: [String] = []) -> [String: Any] {
    var properties = targetProperties
    for (key, value) in extra { properties[key] = value }
    return [
      "type": "object",
      "properties": properties,
      "required": ["pid", "window"] + requiredExtra,
      "additionalProperties": false,
    ]
  }
  return [
    [
      "name": "friday_apps",
      "description": "List processes that expose accessibility windows. Read-only.",
      "inputSchema": [
        "type": "object",
        "properties": [String: Any](),
        "additionalProperties": false,
      ],
    ],
    [
      "name": "friday_inspect",
      "description":
        "Return the compact accessibility tree for one exact window. Secure field values are never read.",
      "inputSchema": targetSchema(),
    ],
    [
      "name": "friday_act",
      "description":
        "Run one accessibility step in one exact window. Fails closed when a target is missing, duplicated or changed. Steps that could interrupt the user are refused; ask them before retrying with foreground.",
      "inputSchema": targetSchema(
        extra: [
          "step": mcpStepSchema(),
          "foreground": mcpForegroundSchema(),
        ],
        requiredExtra: ["step"]),
    ],
    [
      "name": "friday_batch",
      "description":
        "Run steps sequentially in one exact window, stopping at the first failure. Steps that could interrupt the user are refused; ask them before retrying with foreground.",
      "inputSchema": targetSchema(
        extra: [
          "steps": [
            "type": "array",
            "minItems": 1,
            "items": mcpStepSchema(),
          ],
          "foreground": mcpForegroundSchema(),
        ],
        requiredExtra: ["steps"]),
    ],
    [
      "name": "friday_scroll",
      "description":
        "Scroll one window's scroll area and report the observed position. Fails when nothing moved.",
      "inputSchema": targetSchema(
        extra: [
          "direction": [
            "type": "string",
            "enum": ["up", "down"],
            "description": "Scroll direction, defaults to down.",
          ],
          "pages": [
            "type": "number",
            "exclusiveMinimum": 0,
            "maximum": 20,
            "description": "Pages to scroll, defaults to 1.",
          ],
          "label": [
            "type": "string",
            "minLength": 1,
            "description": "Optional scroll area label when a window has several.",
          ],
        ]),
    ],
    [
      "name": "friday_screenshot",
      "description":
        "Capture only the named window and return it as a base64 PNG image. No caller-supplied output path.",
      "inputSchema": targetSchema(),
    ],
  ] + mcpBrowserToolDefinitions()
}
