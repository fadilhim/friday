// Unit tests of the extension's site rules: node --test Tests/Extension/*.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { BLOCKED, DISALLOWED, siteDenial, siteRules } from "../../extension/sites.js";

const rules = (allSites, sites, blocked) =>
  siteRules({ sites: [], rules: { allSites, sites, blocked } });

test("a block covers its host and subdomains, and nothing that only looks like it", () => {
  const all = rules(true, [], ["paypal.com", "xn--bcher-kva.de", "127.0.0.1", "[0:0::1]"]);
  for (const [url, expected] of [
    ["https://paypal.com/a", BLOCKED],
    ["http://www.PayPal.com:8080", BLOCKED],
    ["https://a.b.paypal.com./", BLOCKED],
    ["ws://paypal.com", BLOCKED],
    ["https://pay%70al.com", BLOCKED],
    ["https://user@paypal.com", BLOCKED],
    ["https://notpaypal.com", undefined],
    ["https://paypal.com.evil.example", undefined],
    ["https://paypal.co", undefined],
    ["https://example.com/?u=https://paypal.com", undefined],
    ["https://Bücher.de", BLOCKED],
    ["https://shop.xn--bcher-kva.de", BLOCKED],
    ["http://127.0.0.1:3000", BLOCKED],
    ["http://0x7f.1", BLOCKED],
    ["http://127.0.0.2", undefined],
    ["http://[::1]:80", BLOCKED],
    ["http://192.168.1.1", undefined],
    ["file:///etc/passwd", DISALLOWED],
    ["about:blank", DISALLOWED],
    [undefined, DISALLOWED],
  ]) {
    assert.equal(siteDenial(url, all), expected, String(url));
  }
});

test("a block wins over an allowed origin, and alone allows nothing", () => {
  const listed = rules(false, ["https://www.paypal.com", "https://a.example"], ["paypal.com"]);
  assert.equal(siteDenial("https://www.paypal.com/x", listed), BLOCKED);
  assert.equal(siteDenial("https://a.example/x", listed), undefined);
  assert.equal(siteDenial("https://b.example", listed), DISALLOWED);
  assert.equal(siteDenial("https://b.example", rules(false, [], ["paypal.com"])), DISALLOWED);
});

test("plain requests keep exact origins, and an unreadable block denies all", () => {
  const plain = siteRules({ sites: ["https://a.example"] });
  assert.equal(siteDenial("https://a.example/x", plain), undefined);
  assert.equal(siteDenial("https://www.a.example", plain), DISALLOWED);
  assert.equal(siteDenial("https://a.example", rules(true, [], ["a b"])), BLOCKED);
});
