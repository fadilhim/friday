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
