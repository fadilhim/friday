import Foundation

/// Canonical `scheme://host[:port]` of one `--allow-site` value, spelled like the browser's
/// `URL.origin` so the extension can compare strings. Exact match only: no wildcards, paths or
/// non-ASCII hosts (use the punycode form). A host the browser cannot read, or spells differently
/// in a way this does not convert, throws: such an origin would never match.
package func siteOrigin(_ value: String) throws -> String {
  let invalid = CLIError(
    "--allow-site requires an origin such as https://example.com or http://localhost:3000", code: 2)
  let pattern = #/(https?)://(\[[0-9a-f:.]+\]|[a-z0-9_.\-]+)(?::([0-9]{1,5}))?/?/#
  guard let match = value.lowercased().wholeMatch(of: pattern) else { throw invalid }
  let (_, scheme, rawHost, rawPort) = match.output
  guard let host = canonicalHost(String(rawHost)) else { throw invalid }
  var port: Int?
  if let rawPort {
    guard let number = Int(rawPort), (1...65535).contains(number) else { throw invalid }
    port = number
  }
  return originString(scheme: String(scheme), host: host, port: port)
}

private func originString(scheme: String, host: String, port: Int?) -> String {
  guard let port, port != (scheme == "https" ? 443 : 80) else { return "\(scheme)://\(host)" }
  return "\(scheme)://\(host):\(port)"
}

/// A lowercase ASCII host as the browser's URL parser spells it, with IPv6 in brackets, or nil
/// when the browser rejects it or it is an unusual IPv4 spelling such as `127.1`.
private func canonicalHost(_ host: String) -> String? {
  if host.hasPrefix("[") && host.hasSuffix("]") {
    return canonicalIPv6(String(host.dropFirst().dropLast()))
  }
  // `URLComponents.host` is nil for punycode that does not decode.
  guard host.wholeMatch(of: #/[a-z0-9_.\-]+/#) != nil,
    URLComponents(string: "http://\(host)")?.host != nil
  else { return nil }
  // The URL parser reads a host ending in a number as IPv4: take only the usual spelling.
  let name = host.hasSuffix(".") ? host.dropLast() : host[...]
  let labels = name.split(separator: ".", omittingEmptySubsequences: false)
  if labels.last?.wholeMatch(of: #/[0-9]+|0x[0-9a-f]*/#) != nil {
    guard name == host, labels.count == 4,
      labels.allSatisfy({ label in UInt8(label).map { "\($0)" == label } == true })
    else { return nil }
  }
  return host
}

/// `inet_ntop` writes some addresses with a dotted IPv4 tail, which browsers never do.
private func canonicalIPv6(_ value: String) -> String? {
  var address = in6_addr()
  guard inet_pton(AF_INET6, value, &address) == 1 else { return nil }
  let groups = withUnsafeBytes(of: &address) { bytes in
    (0..<8).map { UInt16(bytes[$0 * 2]) << 8 | UInt16(bytes[$0 * 2 + 1]) }
  }
  // "::" replaces the first longest run of two or more zero groups.
  var zeros = 0..<0
  var start = 0
  for index in 0...8 where index == 8 || groups[index] != 0 {
    if index - start > max(1, zeros.count) { zeros = start..<index }
    start = index + 1
  }
  let hex = groups.map { String($0, radix: 16) }
  if zeros.isEmpty { return "[\(hex.joined(separator: ":"))]" }
  let head = hex[..<zeros.lowerBound].joined(separator: ":")
  let tail = hex[zeros.upperBound...].joined(separator: ":")
  return "[\(head)::\(tail)]"
}

/// The host of one `--block-site` value, in the ASCII form the browser's URL parser gives it:
/// lowercase, punycode, no trailing dot. The extension blocks it and all of its subdomains.
/// Anything it cannot read exactly throws, so a block is never silently ignored.
package func blockedHost(_ value: String) throws -> String {
  let invalid = CLIError(
    "--block-site requires a bare host name such as paypal.com, without a scheme, path, port, "
      + "wildcard or spaces; got \"\(value)\"", code: 2)
  guard !value.hasPrefix("--"),
    !value.contains(where: { $0.isWhitespace || "/\\?#@%*".contains($0) })
  else { throw invalid }
  // Only an IPv6 address may hold colons.
  if value.contains(":") {
    let bare =
      value.hasPrefix("[") && value.hasSuffix("]") ? String(value.dropFirst().dropLast()) : value
    guard let host = canonicalIPv6(bare) else { throw invalid }
    return host
  }
  // `host` is nil for an international name that does not decode.
  guard let parsed = URLComponents(string: "http://\(value)"), parsed.host != nil,
    var host = parsed.encodedHost?.lowercased()
  else { throw invalid }
  if host.hasSuffix(".") { host.removeLast() }
  guard host.wholeMatch(of: #/[a-z0-9_\-]+(\.[a-z0-9_\-]+)*/#) != nil,
    let canonical = canonicalHost(host)
  else { throw invalid }
  return canonical
}

/// Applies the site rules to a navigation URL without the extension, for dry runs. Mirrors
/// `siteDenial` in extension/sites.js. A URL that Foundation and the browser could read
/// differently throws, so a dry run never approves a destination it did not check.
func requireAllowedDestination(_ url: String, policy: ExecutionPolicy) throws {
  // The browser reads "\" as "/" and drops tabs and newlines; Foundation does neither.
  guard !url.contains("\\"), !url.unicodeScalars.contains(where: { $0.value < 0x20 }),
    let parsed = URLComponents(string: url),
    let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https",
    let host = parsed.encodedHost.flatMap({ canonicalHost($0.lowercased()) }),
    (0...65535).contains(parsed.port ?? 0)
  else {
    throw CLIError(
      "url is not a valid http or https URL, or cannot be checked in a dry run", code: 2)
  }
  let name = String(host.reversed().drop { $0 == "." }.reversed())
  if policy.blockedSites.contains(where: { name == $0 || name.hasSuffix(".\($0)") }) {
    throw CLIError("policy denies this URL: blocked by --block-site")
  }
  let origin = originString(scheme: scheme, host: host, port: parsed.port)
  guard policy.allowsAllSites || policy.allowedSites.contains(origin) else {
    throw CLIError("policy denies this URL: not in --allow-site")
  }
}
