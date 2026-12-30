import Foundation
import Testing

@testable import FridayCore

@Test func siteOriginsAreCanonicalAndExact() throws {
  #expect(try siteOrigin("HTTPS://Example.com:443/") == "https://example.com")
  #expect(try siteOrigin("http://localhost:3000") == "http://localhost:3000")
  #expect(try siteOrigin("http://[::1]:80") == "http://[::1]")
  #expect(try siteOrigin("http://127.0.0.1:443") == "http://127.0.0.1:443")
  // Chrome compresses IPv6 and never writes a dotted IPv4 tail.
  #expect(try siteOrigin("http://[0:0:0::1]:3000") == "http://[::1]:3000")
  #expect(try siteOrigin("http://[2001:DB8:0:0:1:0:0:1]") == "http://[2001:db8::1:0:0:1]")
  #expect(try siteOrigin("http://[::ffff:127.0.0.1]") == "http://[::ffff:7f00:1]")
  for invalid in [
    "example.com", "https://*.example.com", "https://example.com/path", "https://a@example.com",
    "file:///tmp", "https://example.com?q", "https://example.com:0", "https://example.com:70000",
    "https://exämple.com", "", "http://127.1", "http://010.0.0.1", "http://1.2.3.256",
    "http://[::1", "http://[1:2]", "https://xn--a.com",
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
  #expect(try ExecutionPolicy(arguments: flags).writeAccess == .readOnly)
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
    #expect(try ExecutionPolicy(arguments: flags).writeAccess == .readOnly)
  }
  let writer = try ExecutionPolicy(arguments: ["--write", "--allow-all-sites"])
  #expect(writer.allowsWrites && !writer.allowsWrites(forBundle: "a.b"))
  #expect(throws: CLIError.self) {
    try ExecutionPolicy(arguments: ["--write", "--block-site", "paypal.com"])
  }
  #expect(throws: CLIError.self) { try ExecutionPolicy(arguments: ["--allow-all-sites=yes"]) }
}

@Test func dryRunNavigationAppliesTheSiteRules() throws {
  func navigate(_ url: String, _ flags: [String]) throws -> String {
    var request = BrowserRequest(op: .navigate)
    request.url = url
    let policy = try ExecutionPolicy(arguments: flags + ["--dry-run"])
    return failure { try executeBrowser(request, policy: policy) }
  }
  let one = ["--allow-site", "https://example.com"]
  #expect(try navigate("https://example.com/path?q=1", one).isEmpty)
  #expect(try navigate("https://other.com/", one).contains("not in --allow-site"))
  #expect(try navigate("http://example.com/", one).contains("not in --allow-site"))
  #expect(try navigate("https://", one).contains("not a valid"))

  let blocked = ["--allow-all-sites", "--block-site", "paypal.com"]
  #expect(try navigate("https://notpaypal.com/", blocked).isEmpty)
  for url in ["https://paypal.com/", "https://www.PayPal.com./pay"] {
    #expect(try navigate(url, blocked).contains("blocked by --block-site"), "\(url)")
  }
}

/// Runs `body` with a pipe whose ends are always closed. `body` may close the writer early.
private func withPipe(_ body: (_ reader: Int32, _ writer: FileHandle) throws -> Void) throws {
  var ends: [Int32] = [-1, -1]
  try #require(pipe(&ends) == 0)
  let reader = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true)
  let writer = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
  defer {
    try? reader.close()
    try? writer.close()
  }
  try body(ends[0], writer)
}

@Test func framesRoundTripAndRejectOversizedMessages() throws {
  try withPipe { reader, writer in
    let descriptor = writer.fileDescriptor
    try writeFrame(descriptor, Data("hello".utf8), limit: 16)
    #expect(
      failure { try writeFrame(descriptor, Data(count: 17), limit: 16) }.contains("out of bounds"))
    #expect(try readFrame(reader, limit: 16) == Data("hello".utf8))
    // The rejected frame wrote nothing, so the pipe is empty.
    #expect(
      failure { try readFrame(reader, limit: 16, deadline: Date().addingTimeInterval(0.05)) }
        .contains("timed out"))
    try writeFrame(descriptor, Data("toolong".utf8), limit: 16)
    #expect(failure { try readFrame(reader, limit: 4) }.contains("out of bounds"))
  }
}

@Test func onlyAStreamEndingBetweenFramesIsACleanEnd() throws {
  let frame = withUnsafeBytes(of: UInt32(5)) { Data($0) } + Data("hello".utf8)
  // Cut inside the header, right after it, and inside the payload.
  for length in [2, 4, 7] {
    try withPipe { reader, writer in
      try writer.write(contentsOf: frame.prefix(length))
      try writer.close()
      #expect(
        failure { try readFrame(reader, limit: 16) }.contains("mid-message"), "\(length) bytes")
    }
  }
  try withPipe { reader, writer in
    try writer.close()
    #expect(try readFrame(reader, limit: 16) == nil)
  }
}
