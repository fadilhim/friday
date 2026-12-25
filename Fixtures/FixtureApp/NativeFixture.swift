import AppKit
import Foundation

/// Flipped document view so scroll offset grows downward from zero.
final class FlippedView: NSView {
  override var isFlipped: Bool { true }
}

struct NativeControlValues {
  let windowNumber: Int
  let checkboxChecked: Bool
  let email: String
  let secureValue: String
  let status: String
  let delayedReady: Bool
  let popupValue: String
  let comboValue: String
  let scrollY: Double
}

/// Builds one disposable native AppKit fixture window.
@MainActor
final class NativeWindowController {
  let window: NSWindow
  let stateKey: NativeKey
  private weak var delegate: FixtureAppDelegate?

  private let checkbox: NSButton
  private let emailField: NSTextField
  private let secureField: NSSecureTextField
  private let statusLabel: NSTextField
  private let popupButton: NSPopUpButton
  private let comboBox: NSComboBox
  private let scrollView: NSScrollView
  private let stack: NSStackView
  private var delayedLabel: NSTextField?
  private(set) var delayedReady = false

  init(title: String, stateKey: NativeKey, delegate: FixtureAppDelegate) {
    self.stateKey = stateKey
    self.delegate = delegate

    emailField = NSTextField(string: "seed@example.invalid")
    emailField.placeholderString = "Email"
    emailField.setAccessibilityLabel("Email")
    emailField.setAccessibilityTitle("Email")

    secureField = NSSecureTextField(string: "initial-secret")
    secureField.placeholderString = "Password"
    secureField.setAccessibilityLabel("Password")
    secureField.setAccessibilityTitle("Password")

    checkbox = NSButton(
      checkboxWithTitle: "Subscribe to offers", target: nil, action: nil)
    checkbox.setAccessibilityLabel("Subscribe to offers")
    checkbox.setAccessibilityTitle("Subscribe to offers")

    popupButton = NSPopUpButton(frame: .zero, pullsDown: false)
    popupButton.addItems(withTitles: ["Starter", "Pro", "Team"])
    popupButton.selectItem(withTitle: "Starter")
    popupButton.setAccessibilityLabel("Plan")
    popupButton.setAccessibilityTitle("Plan")

    comboBox = NSComboBox()
    comboBox.addItems(withObjectValues: ["Local", "Europe", "North America"])
    comboBox.selectItem(withObjectValue: "Local")
    comboBox.isEditable = false
    comboBox.setAccessibilityLabel("Region")
    comboBox.setAccessibilityTitle("Region")

    statusLabel = NSTextField(labelWithString: "idle")
    statusLabel.setAccessibilityLabel("Status")
    statusLabel.setAccessibilityTitle("Status")

    let incrementButton = NSButton(title: "Increment", target: nil, action: nil)
    let revealButton = NSButton(title: "Reveal delayed", target: nil, action: nil)
    let replaceButton = NSButton(title: "Replace window", target: nil, action: nil)
    let closeButton = NSButton(title: "Close window", target: nil, action: nil)
    let duplicateOne = NSButton(title: "Duplicate action", target: nil, action: nil)
    let duplicateTwo = NSButton(title: "Duplicate action", target: nil, action: nil)

    scrollView = NSScrollView()
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = false
    scrollView.scrollerStyle = .legacy
    scrollView.borderType = .bezelBorder
    scrollView.setAccessibilityLabel("Scroll area")
    scrollView.setAccessibilityTitle("Scroll area")
    let document = FlippedView(frame: NSRect(x: 0, y: 0, width: 480, height: 1040))
    for line in 1...40 {
      let label = NSTextField(labelWithString: "Line \(line)")
      label.frame = NSRect(x: 8, y: CGFloat(line - 1) * 26 + 4, width: 440, height: 18)
      document.addSubview(label)
    }
    scrollView.documentView = document

    stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false

    func row(_ caption: String, _ view: NSView) -> NSStackView {
      let name = NSTextField(labelWithString: caption)
      name.frame = NSRect(x: 0, y: 0, width: 70, height: 20)
      let row = NSStackView(views: [name, view])
      row.orientation = .horizontal
      row.alignment = .centerY
      row.spacing = 8
      return row
    }

    let heading = NSTextField(labelWithString: "F.R.I.D.A.Y native fixture")
    heading.font = NSFont.boldSystemFont(ofSize: 14)

    stack.addArrangedSubview(heading)
    stack.addArrangedSubview(row("Email", emailField))
    stack.addArrangedSubview(row("Password", secureField))
    stack.addArrangedSubview(checkbox)
    stack.addArrangedSubview(row("Plan", popupButton))
    stack.addArrangedSubview(row("Region", comboBox))
    stack.addArrangedSubview(row("State", statusLabel))

    let buttonRow = NSStackView(views: [incrementButton, revealButton])
    buttonRow.orientation = .horizontal
    buttonRow.spacing = 8
    stack.addArrangedSubview(buttonRow)

    let windowRow = NSStackView(views: [replaceButton, closeButton])
    windowRow.orientation = .horizontal
    windowRow.spacing = 8
    stack.addArrangedSubview(windowRow)

    let duplicateRow = NSStackView(views: [duplicateOne, duplicateTwo])
    duplicateRow.orientation = .horizontal
    duplicateRow.spacing = 8
    stack.addArrangedSubview(duplicateRow)
    stack.addArrangedSubview(scrollView)

    let content = NSView()
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
      stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
      stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -16),
      scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor),
      scrollView.heightAnchor.constraint(equalToConstant: 210),
    ])

    window = NSWindow(
      contentRect: NSRect(x: stateKey == .primary ? 80 : 660, y: 120, width: 560, height: 780),
      styleMask: [.titled, .closable, .miniaturizable],
      backing: .buffered,
      defer: false)
    window.title = title
    window.contentView = content
    window.isReleasedWhenClosed = false

    incrementButton.target = self
    incrementButton.action = #selector(incrementPressed)
    revealButton.target = self
    revealButton.action = #selector(revealPressed)
    replaceButton.target = self
    replaceButton.action = #selector(replacePressed)
    closeButton.target = self
    closeButton.action = #selector(closePressed)
    duplicateOne.target = self
    duplicateOne.action = #selector(duplicatePressed)
    duplicateTwo.target = self
    duplicateTwo.action = #selector(duplicatePressed)
    checkbox.target = self
    checkbox.action = #selector(controlChanged)
    popupButton.target = self
    popupButton.action = #selector(controlChanged)
    comboBox.target = self
    comboBox.action = #selector(controlChanged)

    window.makeKeyAndOrderFront(nil)
  }

  func values() -> NativeControlValues {
    NativeControlValues(
      windowNumber: window.windowNumber,
      checkboxChecked: checkbox.state == .on,
      email: emailField.stringValue,
      secureValue: secureField.stringValue,
      status: statusLabel.stringValue,
      delayedReady: delayedReady,
      popupValue: popupButton.titleOfSelectedItem ?? "",
      comboValue: comboBox.stringValue,
      scrollY: Double(scrollView.contentView.bounds.origin.y))
  }

  func showDelayedResult() {
    guard !delayedReady else { return }
    delayedReady = true
    let label = NSTextField(labelWithString: "Delayed ready")
    label.setAccessibilityLabel("Delayed ready")
    label.setAccessibilityTitle("Delayed ready")
    delayedLabel = label
    stack.insertArrangedSubview(label, at: stack.arrangedSubviews.count - 1)
    statusLabel.stringValue = "ready"
    window.layoutIfNeeded()
  }

  @objc private func controlChanged() {
    delegate?.syncNative(stateKey)
  }

  @objc private func incrementPressed() {
    delegate?.incrementNative(stateKey)
  }

  @objc private func duplicatePressed() {
    delegate?.duplicateNative(stateKey)
  }

  @objc private func revealPressed() {
    delegate?.revealDelayed(stateKey, controller: self)
  }

  @objc private func replacePressed() {
    delegate?.replaceNative(stateKey)
  }

  @objc private func closePressed() {
    delegate?.closeNative(stateKey)
  }
}
