import AppKit
import Foundation
@preconcurrency import WebKit

private let fixtureHTML = """
  <!doctype html>
  <html>
  <head>
    <meta charset="utf-8">
    <title>F.R.I.D.A.Y web fixture</title>
    <style>
      body { font: 14px -apple-system, sans-serif; margin: 16px; max-width: 560px; }
      label { display: inline-block; width: 120px; }
      .row { margin: 8px 0; }
      input[type="text"], input[type="password"] { width: 220px; }
      .spacer { height: 1700px; }
    </style>
  </head>
  <body>
    <h1>F.R.I.D.A.Y web fixture</h1>
    <div class="row"><label for="email">Email</label>
      <input id="email" aria-label="Email" type="text" value="seed@example.invalid">
    </div>
    <div class="row"><label for="password">Password</label>
      <input id="password" aria-label="Password" type="password" value="initial-secret">
    </div>
    <div class="row">
      <label><input id="subscribe" aria-label="Subscribe to offers" type="checkbox"> Subscribe to offers</label>
    </div>
    <div class="row"><label for="country">Country</label>
      <select id="country" aria-label="Country">
        <option value="United Kingdom">United Kingdom</option>
        <option value="Canada">Canada</option>
        <option value="Japan">Japan</option>
      </select>
    </div>
    <div class="row"><button id="increment" type="button">Increment</button></div>
    <div class="row">
      <button class="duplicate" id="duplicate-one" type="button">Duplicate action</button>
      <button class="duplicate" id="duplicate-two" type="button">Duplicate action</button>
    </div>
    <div class="row"><button id="reveal" type="button">Reveal delayed</button></div>
    <div class="row"><span id="status" role="status" aria-label="Status">idle</span></div>
    <div class="row" id="delayed-slot"></div>
    <div class="spacer" aria-hidden="true"></div>
    <script>
      window.__incrementCount = 0;
      window.__duplicatePressCount = 0;
      function fixtureSnapshot() {
        return {
          email: document.getElementById('email').value,
          password: document.getElementById('password').value,
          subscribe: document.getElementById('subscribe').checked,
          country: document.getElementById('country').value,
          status: document.getElementById('status').textContent.trim(),
          delayedReady: !!document.getElementById('delayed'),
          scrollY: window.scrollY,
          incrementCount: window.__incrementCount,
          duplicatePressCount: window.__duplicatePressCount
        };
      }
      function sendFixtureState() {
        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.fixture) {
          window.webkit.messageHandlers.fixture.postMessage(fixtureSnapshot());
        }
      }
      window.__fixtureSend = sendFixtureState;
      document.getElementById('email').addEventListener('input', sendFixtureState);
      document.getElementById('password').addEventListener('input', sendFixtureState);
      document.getElementById('subscribe').addEventListener('change', sendFixtureState);
      document.getElementById('country').addEventListener('change', sendFixtureState);
      document.getElementById('increment').addEventListener('click', function () {
        window.__incrementCount += 1;
        sendFixtureState();
      });
      document.querySelectorAll('.duplicate').forEach(function (button) {
        button.addEventListener('click', function () {
          window.__duplicatePressCount += 1;
          sendFixtureState();
        });
      });
      document.getElementById('reveal').addEventListener('click', function () {
        setTimeout(function () {
          document.getElementById('status').textContent = 'ready';
          var slot = document.getElementById('delayed-slot');
          if (!document.getElementById('delayed')) {
            var span = document.createElement('span');
            span.id = 'delayed';
            span.setAttribute('aria-label', 'Delayed ready');
            span.textContent = 'Delayed ready';
            slot.appendChild(span);
          }
          sendFixtureState();
        }, 700);
      });
      var scrollTimer = null;
      window.addEventListener('scroll', function () {
        if (scrollTimer) clearTimeout(scrollTimer);
        scrollTimer = setTimeout(sendFixtureState, 50);
      });
    </script>
  </body>
  </html>
  """

/// Hosts a WKWebView fixture and forwards DOM state to the fixture store.
@MainActor
final class WebWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate,
  WKScriptMessageHandler
{
  let window: NSWindow
  let webView: WKWebView
  private weak var delegate: FixtureAppDelegate?

  init(title: String, delegate: FixtureAppDelegate) {
    self.delegate = delegate
    let configuration = WKWebViewConfiguration()
    webView = WKWebView(frame: .zero, configuration: configuration)
    webView.translatesAutoresizingMaskIntoConstraints = false
    window = NSWindow(
      contentRect: NSRect(x: 80, y: 120, width: 640, height: 720),
      styleMask: [.titled, .closable, .miniaturizable],
      backing: .buffered,
      defer: false)
    window.title = title
    window.isReleasedWhenClosed = false
    let content = NSView()
    content.addSubview(webView)
    NSLayoutConstraint.activate([
      webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      webView.topAnchor.constraint(equalTo: content.topAnchor),
      webView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
    window.contentView = content
    super.init()
    window.delegate = self
    configuration.userContentController.add(self, name: "fixture")
    webView.navigationDelegate = self
    webView.loadHTMLString(fixtureHTML, baseURL: nil)
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard let body = message.body as? [String: Any] else { return }
    delegate?.webStateUpdated(body)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    webView.evaluateJavaScript("window.__fixtureSend()") { _, error in
      guard let error else { return }
      let message = "Web fixture snapshot failed: \(error)\n"
      FileHandle.standardError.write(Data(message.utf8))
    }
  }

  func windowWillClose(_ notification: Notification) {
    delegate?.webWindowClosed()
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    let message = "Web fixture navigation failed: \(error)\n"
    FileHandle.standardError.write(Data(message.utf8))
  }
}
