import Foundation

/// Canonical `scheme://host[:port]` of one `--allow-site` value, spelled like the browser's
/// `URL.origin` so the extension can compare strings. Exact match only: no wildcards, paths or
/// non-ASCII hosts (use the punycode form).
package func siteOrigin(_ value: String) throws -> String {
  let invalid = CLIError(
    "--allow-site requires an origin such as https://example.com or http://localhost:3000", code: 2)
  let pattern = #/(https?)://(\[[0-9a-f:.]+\]|[a-z0-9_.\-]+)(?::([0-9]{1,5}))?/?/#
  guard let match = value.lowercased().wholeMatch(of: pattern) else { throw invalid }
  let (_, scheme, host, rawPort) = match.output
  var origin = "\(scheme)://\(host)"
  if let rawPort {
    guard let port = Int(rawPort), (1...65535).contains(port) else { throw invalid }
    if port != (scheme == "https" ? 443 : 80) { origin += ":\(port)" }
  }
  return origin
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
    var address = in6_addr()
    var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    guard inet_pton(AF_INET6, bare, &address) == 1,
      inet_ntop(AF_INET6, &address, &text, socklen_t(text.count)) != nil
    else { throw invalid }
    return "[\(String(decoding: text.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self))]"
  }
  // `host` is nil for an international name that does not decode.
  guard let parsed = URLComponents(string: "http://\(value)"), parsed.host != nil,
    var host = parsed.encodedHost?.lowercased()
  else { throw invalid }
  if host.hasSuffix(".") { host.removeLast() }
  guard host.wholeMatch(of: #/[a-z0-9_\-]+(\.[a-z0-9_\-]+)*/#) != nil else { throw invalid }
  // The URL parser reads a host ending in a number as IPv4: take only the usual spelling.
  let labels = host.split(separator: ".")
  if labels.last?.wholeMatch(of: #/[0-9]+|0x[0-9a-f]*/#) != nil {
    guard labels.count == 4,
      labels.allSatisfy({ label in UInt8(label).map { "\($0)" == label } == true })
    else { throw invalid }
  }
  return host
}
