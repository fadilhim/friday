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

@Test func blockedSitesAreCanonicalHostNames() throws {
  for (value, host) in [
    ("PayPal.com", "paypal.com"), ("paypal.com.", "paypal.com"), ("localhost", "localhost"),
    ("Bücher.de", "xn--bcher-kva.de"), ("xn--bcher-kva.de", "xn--bcher-kva.de"),
    ("127.0.0.1", "127.0.0.1"), ("::1", "[::1]"), ("[0:0:0::1]", "[::1]"),
  ] {
    #expect(try blockedHost(value) == host, "\(value)")
  }
  for invalid in [
    "", ".", ".paypal.com", "a..b", "https://paypal.com", "paypal.com/", "paypal.com/path",
    "paypal.com:443", "[::1]:80", "*.paypal.com", "pay pal.com", " paypal.com", "a@paypal.com",
    "pay%70al.com", "127.1", "0x7f.0.0.1", "010.0.0.1", "xn--a.com", "--write",
  ] {
    #expect(throws: CLIError.self, "\(invalid)") { try blockedHost(invalid) }
    #expect(throws: CLIError.self, "\(invalid)") {
      try ExecutionPolicy(arguments: ["--allow-all-sites", "--block-site", invalid])
    }
  }
}

@Test func browserFlagsNeverAllowAppWrites() throws {
  for flags in [["--allow-all-sites"], ["--block-site", "paypal.com"]] {
    let cli = try ExecutionPolicy(arguments: flags, defaultReadOnly: false)
    #expect(!cli.allowsWrites(forBundle: "a.b") && !cli.allowsWrites(forBundle: nil))
    #expect(try ExecutionPolicy(arguments: flags).readOnly)
  }
  let writer = try ExecutionPolicy(arguments: ["--write", "--allow-all-sites"])
  #expect(writer.allowsWrites && !writer.allowsWrites(forBundle: "a.b"))
  #expect(throws: CLIError.self) {
    try ExecutionPolicy(arguments: ["--write", "--block-site", "paypal.com"])
  }
  #expect(throws: CLIError.self) { try ExecutionPolicy(arguments: ["--allow-all-sites=yes"]) }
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
