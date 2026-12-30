import ApplicationServices
import CoreGraphics
import Foundation

/// Reads one accessibility attribute, returning nil instead of an AX error.
func attribute(_ node: AXUIElement, _ name: CFString) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(node, name, &value) == .success else { return nil }
  return value
}

/// Bridges an attribute value that is expected to be an AX element.
func axElement(_ value: CFTypeRef?) -> AXUIElement? {
  guard let value else { return nil }
  return unsafeDowncast(value, to: AXUIElement.self)
}

func axValue(_ value: CFTypeRef?) -> AXValue? {
  guard let value else { return nil }
  return unsafeDowncast(value, to: AXValue.self)
}

func stringAttribute(_ node: AXUIElement, _ name: CFString) -> String? {
  guard let value = attribute(node, name) else { return nil }
  if let string = value as? String {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
  return nil
}

func numberAttribute(_ node: AXUIElement, _ name: CFString) -> Double? {
  guard let value = attribute(node, name) else { return nil }
  if let number = value as? NSNumber { return number.doubleValue }
  return nil
}

func boolAttribute(_ node: AXUIElement, _ name: CFString) -> Bool? {
  guard let value = attribute(node, name) else { return nil }
  if let number = value as? NSNumber { return number.boolValue }
  return nil
}

var axRoleAttribute: CFString { kAXRoleAttribute as CFString }
var axSubroleAttribute: CFString { kAXSubroleAttribute as CFString }
var axTitleAttribute: CFString { kAXTitleAttribute as CFString }
var axDescriptionAttribute: CFString { kAXDescriptionAttribute as CFString }
var axPlaceholderAttribute: CFString { kAXPlaceholderValueAttribute as CFString }
var axValueAttribute: CFString { kAXValueAttribute as CFString }
var axChildrenAttribute: CFString { kAXChildrenAttribute as CFString }
var axEnabledAttribute: CFString { kAXEnabledAttribute as CFString }
var axFocusedAttribute: CFString { kAXFocusedAttribute as CFString }
var axSelectedAttribute: CFString { kAXSelectedAttribute as CFString }
var axWindowNumberAttribute: CFString { "AXWindowNumber" as CFString }

/// Role aliases accepted on the command line, so callers do not need the AX prefix.
private let roleAliases: [String: String] = [
  "button": "AXButton", "axbutton": "AXButton",
  "textfield": "AXTextField", "axtextfield": "AXTextField",
  "checkbox": "AXCheckBox", "axcheckbox": "AXCheckBox",
  "radiobutton": "AXRadioButton", "axradiobutton": "AXRadioButton",
  "statictext": "AXStaticText", "axstatictext": "AXStaticText",
  "scrollarea": "AXScrollArea", "axscrollarea": "AXScrollArea",
  "popupbutton": "AXPopUpButton", "axpopupbutton": "AXPopUpButton",
  "menuitem": "AXMenuItem", "axmenuitem": "AXMenuItem",
  "menu": "AXMenu", "axmenu": "AXMenu",
  "link": "AXLink", "axlink": "AXLink",
  "group": "AXGroup", "axgroup": "AXGroup",
  "row": "AXRow", "axrow": "AXRow",
  "table": "AXTable", "axtable": "AXTable",
  "outline": "AXOutline", "axoutline": "AXOutline",
  "webarea": "AXWebArea", "axwebarea": "AXWebArea",
  "combobox": "AXComboBox", "axcombobox": "AXComboBox",
  "slider": "AXSlider", "axslider": "AXSlider",
  "tab": "AXTabGroup", "axtabgroup": "AXTabGroup",
  "window": "AXWindow", "axwindow": "AXWindow",
  "textview": "AXTextArea", "axtextarea": "AXTextArea",
  "textarea": "AXTextArea", "textfieldcell": "AXTextField",
]

func normalizedRole(_ raw: String) -> String {
  let trimmed = raw.trimmingCharacters(in: .whitespaces)
  return roleAliases[trimmed.lowercased()] ?? trimmed
}

func role(of node: AXUIElement) -> String {
  stringAttribute(node, axRoleAttribute) ?? "?"
}

func isSecure(_ node: AXUIElement) -> Bool {
  let roleName = role(of: node)
  let sub = stringAttribute(node, axSubroleAttribute)
  return roleName == "AXSecureTextField" || sub == "AXSecureTextField"
}

/// Human-facing label used for targeting: title, then description, then placeholder, then value.
func label(of node: AXUIElement) -> String? {
  let candidates = [axTitleAttribute, axDescriptionAttribute, axPlaceholderAttribute]
  for name in candidates {
    if let value = stringAttribute(node, name) { return value }
  }
  if isSecure(node) { return nil }
  if let raw = attribute(node, axValueAttribute) {
    if let text = raw as? String {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    if let number = raw as? NSNumber { return number.stringValue }
  }
  return nil
}

package struct Node: Encodable, Sendable {
  package let role: String
  package var label: String?
  package var value: String?
  package var enabled: Bool?
  package var children: [Node]?

  init(
    role: String, label: String? = nil, value: String? = nil, enabled: Bool? = nil,
    children: [Node]? = nil
  ) {
    self.role = role
    self.label = label
    self.value = value
    self.enabled = enabled
    self.children = children
  }
}

private func trimmed(_ text: String, limit: Int = 120) -> String {
  let flat = text.replacingOccurrences(of: "\n", with: " ")
  return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
}

/// Builds a compact observation tree. Secure field values are never read.
package func observe(
  _ node: AXUIElement, depth: Int, maxDepth: Int, maxNodes: Int, count: inout Int,
  truncated: inout Bool
) -> Node? {
  guard count < maxNodes else {
    truncated = true
    return nil
  }
  count += 1
  let nodeRole = role(of: node)
  var item = Node(role: nodeRole)
  item.label = label(of: node).map { trimmed($0) }
  let secure = isSecure(node)
  if !secure, let raw = attribute(node, axValueAttribute) {
    let text: String?
    if let string = raw as? String {
      text = string
    } else if let number = raw as? NSNumber {
      text = number.stringValue
    } else {
      text = nil
    }
    if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      text != item.label || ["AXCheckBox", "AXRadioButton", "AXSlider"].contains(nodeRole)
    {
      item.value = trimmed(text)
    }
  }
  if boolAttribute(node, axEnabledAttribute) == false { item.enabled = false }
  // Secure fields can expose their content through child text nodes, so stop here.
  if !secure, let children = attribute(node, axChildrenAttribute) as? [AXUIElement],
    !children.isEmpty
  {
    guard depth < maxDepth else {
      truncated = true
      return item
    }
    let observed = children.compactMap {
      observe(
        $0, depth: depth + 1, maxDepth: maxDepth, maxNodes: maxNodes, count: &count,
        truncated: &truncated)
    }
    if !observed.isEmpty { item.children = observed }
  }
  return item
}

struct CollectedNodes {
  let nodes: [AXUIElement]
  let truncated: Bool
}

/// Collects all descendants, bounded. Reports truncation so callers can fail closed.
/// A secure node is kept, but its children can expose its content, so they are never visited.
func collectNodes(_ root: AXUIElement, limit: Int = 5000) -> CollectedNodes {
  var nodes: [AXUIElement] = []
  var visited = 0
  var truncated = false

  func visit(_ node: AXUIElement) {
    if truncated { return }
    guard visited < limit else {
      truncated = true
      return
    }
    visited += 1
    if role(of: node) != "AXWindow" { nodes.append(node) }
    if isSecure(node) { return }
    var value: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(node, axChildrenAttribute, &value)
    // An unreadable subtree could hide a duplicate, so it counts as incomplete.
    if status != .success, status != .noValue, status != .attributeUnsupported {
      truncated = true
      return
    }
    guard let children = value as? [AXUIElement] else { return }
    for child in children {
      if truncated { return }
      visit(child)
    }
  }

  visit(root)
  return CollectedNodes(nodes: nodes, truncated: truncated)
}

package struct Target {
  package let element: AXUIElement
  package let role: String
  package let label: String
}

/// Resolves exactly one element by role and label inside one window.
package func resolveTarget(
  in window: AXUIElement, role wantedRole: String, label wantedLabel: String
)
  throws -> Target
{
  let collected = collectNodes(window)
  let normalized = normalizedRole(wantedRole)
  let wantedText = wantedLabel.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !collected.truncated else {
    throw CLIError(
      "accessibility tree truncated while searching for \(normalized) \"\(wantedText)\"; refusing to act on incomplete results"
    )
  }
  let all = collected.nodes
  let matches = all.filter {
    normalizedRole(role(of: $0)) == normalized && label(of: $0) == wantedText
  }
  guard !matches.isEmpty else {
    let nearby = all.compactMap { candidate -> String? in
      guard normalizedRole(role(of: candidate)) == normalized else { return nil }
      guard let text = label(of: candidate) else { return nil }
      return "\(text)"
    }
    let hint =
      nearby.isEmpty
      ? "no \(normalized) elements found"
      : "available: \(nearby.prefix(12).joined(separator: ", "))"
    throw CLIError("target not found: \(normalized) \"\(wantedText)\" (\(hint))")
  }
  guard matches.count == 1, let element = matches.first else {
    throw CLIError(
      "ambiguous target: \(matches.count) \(normalized) elements labelled \"\(wantedText)\"")
  }
  return Target(element: element, role: normalized, label: wantedText)
}

/// WebKit builds its accessibility tree lazily, so a fresh window can briefly lack
/// controls that appear moments later. Retries only the lookup, never the action.
package func resolveTargetWhenReady(in window: AXUIElement, role: String, label: String) throws
  -> Target
{
  var attempts = 0
  while true {
    do {
      return try resolveTarget(in: window, role: role, label: label)
    } catch let error as CLIError {
      guard error.description.hasPrefix("target not found"), attempts < 10 else { throw error }
      attempts += 1
      Thread.sleep(forTimeInterval: 0.1)
    }
  }
}

/// Sets a text field value, falling back to focus + selected-text replacement for web fields.
/// WebKit can accept AXValue without applying it, so the result is read back and verified.
/// Returns the attribute that actually changed the field.
///
/// The direct write needs no focus. The fallbacks are refused in the frontmost app unless
/// `foreground`, and stop as soon as the field loses focus.
package func setValue(
  _ target: Target, window: ResolvedWindow, value: String, foreground: Bool
) throws -> String {
  let element = target.element
  guard !isSecure(element) else {
    throw CLIError("refusing to write a secure text field")
  }
  guard let original = observedValue(element) else {
    throw CLIError("cannot read the current value of \"\(target.label)\"")
  }
  if original == value { return "existing" }

  // Direct value writes replace the whole field and need no focus.
  _ = AXUIElementSetAttributeValue(element, axValueAttribute, value as CFString)
  let afterValueWrite = observedValue(element)
  if afterValueWrite == value { return "AXValue" }
  if afterValueWrite != original {
    throw CLIError("AXValue wrote an unexpected value to \"\(target.label)\"")
  }

  if let refusal = interruptionRefusal(
    .typedSet, targetIsFrontmost: isFrontmost(window.pid), foreground: foreground)
  {
    throw refusal
  }

  // Fallbacks insert at the selection, so focus and a full selection must be verified first.
  // Web content only takes focus in the app's main window; this does not activate the app.
  _ = AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
  guard AXUIElementSetAttributeValue(element, axFocusedAttribute, kCFBooleanTrue) == .success,
    waitForFocus(element, window: window)
  else {
    throw CLIError("cannot focus \"\(target.label)\" before typing")
  }
  if !original.isEmpty, !selectAllText(element) {
    throw CLIError("cannot select existing text in \"\(target.label)\" before typing")
  }

  func checkBeforeTyping() throws {
    let stop = typingStop(
      fieldFocused: isFocused(element, window: window),
      targetIsFrontmost: !foreground && isFrontmost(window.pid), foreground: foreground)
    if let stop {
      throw CLIError(
        "stopped typing into \"\(target.label)\": \(stop); the text may be partly written")
    }
  }

  try checkBeforeTyping()
  _ = AXUIElementSetAttributeValue(
    element, kAXSelectedTextAttribute as CFString, value as CFString)
  let afterSelectionWrite = observedValue(element)
  if afterSelectionWrite == value { return "AXSelectedText" }
  if afterSelectionWrite != original {
    throw CLIError("AXSelectedText did not replace \"\(target.label)\"")
  }

  guard isFocused(element, window: window),
    original.isEmpty || selectAllText(element)
  else {
    throw CLIError("focus or selection changed before typing into \"\(target.label)\"")
  }
  try typeIntoPid(window.pid, value, beforeEach: checkBeforeTyping)
  let deadline = Date().addingTimeInterval(1)
  while Date() < deadline {
    if observedValue(element) == value { return "keyboard" }
    Thread.sleep(forTimeInterval: 0.05)
  }
  throw CLIError("cannot set value on \(target.role) \"\(target.label)\"")
}

/// Verifies the field itself holds focus. Inactive apps often report no
/// application-level focused element, so that check applies only when available.
func isFocused(_ element: AXUIElement, window: ResolvedWindow) -> Bool {
  guard boolAttribute(element, axFocusedAttribute) == true else { return false }
  let app = applicationElement(window.pid)
  if let appFocused = axElement(attribute(app, kAXFocusedUIElementAttribute as CFString)) {
    return CFEqual(appFocused, element)
  }
  if let focusedWindow = axElement(attribute(app, kAXFocusedWindowAttribute as CFString)) {
    return CFEqual(focusedWindow, window.element)
  }
  return false
}

/// Focus moves asynchronously when the window has only just become main.
private func waitForFocus(_ element: AXUIElement, window: ResolvedWindow) -> Bool {
  for _ in 0..<10 {
    if isFocused(element, window: window) { return true }
    Thread.sleep(forTimeInterval: 0.05)
  }
  return false
}

/// Selects the whole field so an insertion replaces rather than appends. Verified by read-back.
func selectAllText(_ element: AXUIElement) -> Bool {
  guard let text = observedValue(element) else { return false }
  var range = CFRange(location: 0, length: (text as NSString).length)
  guard let value = AXValueCreate(.cfRange, &range),
    AXUIElementSetAttributeValue(
      element, kAXSelectedTextRangeAttribute as CFString, value) == .success,
    let selected = axValue(attribute(element, kAXSelectedTextRangeAttribute as CFString))
  else { return false }
  var confirmed = CFRange()
  guard AXValueGetValue(selected, .cfRange, &confirmed) else { return false }
  return confirmed.location == 0 && confirmed.length == range.length
}

/// Posts key events straight to the target process, so focus never leaves the current app.
/// Used only after the field has been focused through AX. `beforeEach` runs before every
/// character and throws to stop. The private source and empty flags keep modifiers the user
/// is holding out of the events. Both halves of a key press are created before either is
/// posted, so a failure never leaves a key down.
func typeIntoPid(_ pid: pid_t, _ text: String, beforeEach: () throws -> Void) throws {
  let source = CGEventSource(stateID: .privateState)
  for character in text {
    try beforeEach()
    let units = Array(String(character).utf16)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
    else {
      throw CLIError("cannot create keyboard events; the text may be partly written")
    }
    for event in [down, up] {
      event.flags = []
      event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
      event.postToPid(pid)
    }
  }
}

func observedValue(_ node: AXUIElement) -> String? {
  guard !isSecure(node), let raw = attribute(node, axValueAttribute) else { return nil }
  if let text = raw as? String { return text }
  if let number = raw as? NSNumber { return number.stringValue }
  return nil
}

/// Reads the checkbox/radio style boolean AXValue without ever touching secure fields.
func observedChecked(_ node: AXUIElement) -> Bool? {
  guard !isSecure(node), let raw = attribute(node, axValueAttribute) else { return nil }
  if let number = raw as? NSNumber { return number.boolValue }
  if let text = raw as? String {
    switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "1", "true", "yes", "on": return true
    case "0", "false", "no", "off": return false
    default: return nil
    }
  }
  return nil
}

/// Press performs the AX action exactly once; callers must not retry it.
package func press(_ target: Target) throws {
  let error = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
  guard error == .success else {
    throw CLIError("press failed on \(target.role) \"\(target.label)\" (AXError \(error.rawValue))")
  }
}

/// Chooses one option of a pop-up button and verifies the read-back.
///
/// The menu is opened once, the single item with that exact title is pressed once, and a
/// missing or duplicated item closes the menu without choosing anything.
package func selectValue(_ target: Target, window: ResolvedWindow, value wanted: String) throws
  -> String
{
  let element = target.element
  let name = "\(target.role) \"\(target.label)\""
  guard !isSecure(element) else { throw CLIError("refusing to select a secure field") }
  guard target.role == "AXPopUpButton" else {
    throw CLIError("select supports only pop-up buttons, not \(name)")
  }
  guard let current = observedValue(element) else {
    throw CLIError("select unsupported for \(name): current value unavailable")
  }
  if current == wanted { return "existing" }

  // Native menus hang off the button and WebKit menus off the window, so take whatever
  // menu nodes appear anywhere in the window after the press.
  // An incomplete search can hide a duplicate option, so it never leads to a press.
  let incomplete = CLIError(
    "accessibility tree truncated while searching menus of \(name); refusing to select")
  let before = menuNodes(in: window.element)
  guard !before.truncated else { throw incomplete }
  func isNew(_ node: AXUIElement) -> Bool {
    !before.nodes.contains { CFEqual($0, node) }
  }
  func opened() -> CollectedNodes {
    let current = menuNodes(in: window.element)
    return CollectedNodes(nodes: current.nodes.filter(isNew), truncated: current.truncated)
  }
  // Opening the menu can report a timeout while it still opens, so look for the menu.
  _ = AXUIElementPerformAction(element, kAXPressAction as CFString)
  var menus = CollectedNodes(nodes: [], truncated: false)
  for _ in 0..<20
  where menus.truncated || !menus.nodes.contains(where: { role(of: $0) == "AXMenuItem" }) {
    Thread.sleep(forTimeInterval: 0.05)
    menus = opened()
  }
  // Cancels only menus that were not there before the press. The popup's own children are
  // read directly as well, in case a truncated window search never reaches its menu.
  func closeMenu() {
    let children = attribute(element, axChildrenAttribute) as? [AXUIElement] ?? []
    for menu in opened().nodes + children.filter(isNew) where role(of: menu) == "AXMenu" {
      _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
    }
  }
  guard !menus.truncated else {
    closeMenu()
    throw incomplete
  }
  let matches = menus.nodes.filter {
    role(of: $0) == "AXMenuItem" && stringAttribute($0, axTitleAttribute) == wanted
  }
  guard matches.count == 1, let item = matches.first else {
    closeMenu()
    throw CLIError("select needs exactly one option in \(name), found \(matches.count)")
  }
  do {
    try verifyWindow(window)
  } catch {
    closeMenu()
    throw error
  }
  _ = AXUIElementPerformAction(item, kAXPressAction as CFString)
  for _ in 0..<20 {
    if observedValue(element) == wanted { return "AXMenuItem" }
    Thread.sleep(forTimeInterval: 0.05)
  }
  closeMenu()
  throw CLIError("select was not verified for \(name)")
}

private func menuNodes(in root: AXUIElement) -> CollectedNodes {
  let collected = collectNodes(root)
  return CollectedNodes(
    nodes: collected.nodes.filter { ["AXMenu", "AXMenuItem"].contains(role(of: $0)) },
    truncated: collected.truncated)
}
