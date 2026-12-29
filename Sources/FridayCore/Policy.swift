import Foundation

/// Execution permissions and safety limits.
///
/// `ExecutionPolicy(arguments:)` is read-only by default (the MCP server default).
/// The CLI uses `init(arguments:defaultReadOnly:)` with `defaultReadOnly: false` so
/// legacy commands stay unrestricted unless policy flags are passed.
package struct ExecutionPolicy: Sendable {
  package enum WriteAccess: Sendable, Equatable {
    case readOnly
    case allowList
    case unrestricted
  }

  package let writeAccess: WriteAccess
  package let allowedBundles: Set<String>
  /// Canonical origins the browser tools may touch. Without these or `allowsAllSites`, every
  /// browser tool is denied.
  package let allowedSites: Set<String>
  /// The browser tools may touch any http or https site.
  package let allowsAllSites: Bool
  /// Hosts the browser tools never touch, nor their subdomains. Wins over both of the above.
  package let blockedSites: Set<String>
  package let allowsScreenshots: Bool
  package let dryRun: Bool
  package let maxActions: Int
  package let auditPath: String?

  package var readOnly: Bool { writeAccess == .readOnly }
  package var allowsWrites: Bool { writeAccess != .readOnly }
  package var actionsUnlimited: Bool { maxActions == Int.max }

  /// Accepts only policy flags. Defaults to read-only, matching the MCP server.
  package init(arguments: [String]) throws {
    try self.init(arguments: arguments, defaultReadOnly: true)
  }

  /// Parses policy flags. With `defaultReadOnly: false` the absent-permission default
  /// is the legacy unrestricted CLI behavior; explicit flags still restrict it.
  package init(arguments: [String], defaultReadOnly: Bool) throws {
    var write = false
    var readOnly = false
    var allowScreenshot = false
    var dryRun = false
    var bundles = Set<String>()
    var sites = Set<String>()
    var allSites = false
    var blocked = Set<String>()
    var maxActions: Int?
    var auditPath: String?

    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      guard argument.hasPrefix("--") else {
        throw CLIError("unexpected argument: \(argument)", code: 2)
      }
      let body = String(argument.dropFirst(2))
      var key = body
      var inlineValue: String?
      if let equals = body.firstIndex(of: "=") {
        key = String(body[..<equals])
        inlineValue = String(body[body.index(after: equals)...])
      }

      func requireValue() throws -> String {
        if let inlineValue { return inlineValue }
        guard index + 1 < arguments.count else {
          throw CLIError("missing value for --\(key)", code: 2)
        }
        index += 1
        return arguments[index]
      }

      switch key {
      case "write":
        guard inlineValue == nil else { throw CLIError("--write does not take a value", code: 2) }
        write = true
      case "read-only":
        guard inlineValue == nil else {
          throw CLIError("--read-only does not take a value", code: 2)
        }
        readOnly = true
      case "allow-bundle":
        let value = try requireValue().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.hasPrefix("--") else {
          throw CLIError("--allow-bundle requires a bundle identifier", code: 2)
        }
        bundles.insert(value)
      case "allow-site":
        sites.insert(try siteOrigin(try requireValue()))
      case "allow-all-sites":
        guard inlineValue == nil else {
          throw CLIError("--allow-all-sites does not take a value", code: 2)
        }
        allSites = true
      case "block-site":
        blocked.insert(try blockedHost(try requireValue()))
      case "allow-screenshot":
        guard inlineValue == nil else {
          throw CLIError("--allow-screenshot does not take a value", code: 2)
        }
        allowScreenshot = true
      case "dry-run":
        guard inlineValue == nil else { throw CLIError("--dry-run does not take a value", code: 2) }
        dryRun = true
      case "max-actions":
        let raw = try requireValue()
        guard let value = Int(raw), value >= 0, value <= 100_000 else {
          throw CLIError("--max-actions must be an integer between 0 and 100000", code: 2)
        }
        maxActions = value
      case "audit":
        let value = try requireValue().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.hasPrefix("--") else {
          throw CLIError("--audit requires a path", code: 2)
        }
        auditPath = value
      default:
        throw CLIError("unknown policy option: --\(key)", code: 2)
      }
      index += 1
    }

    guard !(write && readOnly) else {
      throw CLIError("--write and --read-only cannot be combined", code: 2)
    }
    if write && bundles.isEmpty && sites.isEmpty && !allSites {
      throw CLIError(
        "--write requires at least one --allow-bundle <bundle id>, --allow-site <origin> "
          + "or --allow-all-sites",
        code: 2)
    }

    if defaultReadOnly {
      if write {
        self.writeAccess = .allowList
      } else {
        self.writeAccess = .readOnly
      }
      self.allowsScreenshots = allowScreenshot
      self.maxActions = maxActions ?? 20
    } else {
      if readOnly {
        self.writeAccess = .readOnly
      } else if write || !bundles.isEmpty || !sites.isEmpty || allSites || !blocked.isEmpty {
        self.writeAccess = .allowList
      } else {
        self.writeAccess = .unrestricted
      }
      // Legacy CLI allowed screenshots; a read-only policy opts into capture explicitly.
      self.allowsScreenshots = readOnly ? allowScreenshot : true
      self.maxActions = maxActions ?? Int.max
    }
    self.allowedBundles = bundles
    self.allowedSites = sites
    self.allowsAllSites = allSites
    self.blockedSites = blocked
    self.dryRun = dryRun
    self.auditPath = auditPath
  }

  /// True when a write action is allowed for the given process bundle identifier.
  package func allowsWrites(forBundle bundleId: String?) -> Bool {
    switch writeAccess {
    case .readOnly:
      return false
    case .unrestricted:
      return true
    case .allowList:
      guard let bundleId else { return false }
      return allowedBundles.contains(bundleId)
    }
  }
}
