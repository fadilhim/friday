import Foundation
import Testing

@testable import FridayCore

@Test func siteOriginsAreCanonicalAndExact() throws {
  #expect(try siteOrigin("HTTPS://Example.com:443/") == "https://example.com")
  #expect(try siteOrigin("http://localhost:3000") == "http://localhost:3000")
  #expect(try siteOrigin("http://[::1]:80") == "http://[::1]")
  #expect(try siteOrigin("http://127.0.0.1:443") == "http://127.0.0.1:443")
  for invalid in [
    "example.com", "https://*.example.com", "https://example.com/path", "https://a@example.com",
    "file:///tmp", "https://example.com?q", "https://example.com:0", "https://example.com:70000",
    "https://exämple.com", "",
  ] {
    #expect(throws: CLIError.self, "\(invalid)") { try siteOrigin(invalid) }
  }
}

@Test func siteOnlyPoliciesNeverAllowAppWrites() throws {
  let flags = ["--allow-site", "https://example.com"]
  for policy in [
    try ExecutionPolicy(arguments: flags + ["--write"]),
    try ExecutionPolicy(arguments: flags, defaultReadOnly: false),
  ] {
    #expect(policy.allowsWrites)
    #expect(!policy.allowsWrites(forBundle: "a.b") && !policy.allowsWrites(forBundle: nil))
  }
  #expect(try ExecutionPolicy(arguments: flags).readOnly)
}

@Test func framesRoundTripAndRejectOversizedOrTruncatedMessages() throws {
  var ends: [Int32] = [0, 0]
  #expect(pipe(&ends) == 0)
  defer { close(ends[0]) }
  try writeFrame(ends[1], Data("hello".utf8), limit: 16)
  #expect(throws: CLIError.self) { try writeFrame(ends[1], Data(count: 17), limit: 16) }
  #expect(try readFrame(ends[0], limit: 16) == Data("hello".utf8))
  #expect(throws: CLIError.self) {
    try readFrame(ends[0], limit: 16, deadline: Date().addingTimeInterval(0.05))
  }
  try writeFrame(ends[1], Data("toolong".utf8), limit: 16)
  close(ends[1])
  #expect(throws: CLIError.self) { try readFrame(ends[0], limit: 4) }
}
