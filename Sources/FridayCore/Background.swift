import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// Background mode is the default: the user keeps working on the same Mac, so a step that could
// take over their focus, keys or screen is refused unless the caller passed foreground.

/// The actions that could interrupt the user.
enum InterruptingAction: String {
  /// Opens a real menu, which can raise a covered window.
  case select
  /// Moves keyboard focus.
  case focus
  /// The `set` fallback: focus, selection and posted keys.
  case typedSet
  /// AXPress on a control that opens a real menu.
  case menuPress

  /// The action a press amounts to on an element of this role, or nil for an ordinary press.
  init?(pressingRole role: String) {
    guard role == "AXPopUpButton" || role == "AXMenuButton" else { return nil }
    self = .menuPress
  }
}

/// The refusal for an action that could interrupt the user, or nil when it may run.
/// Check it before changing anything. `typedSet` is the exception: it is only known to be
/// needed after the direct write, and its message says so.
func interruptionRefusal(
  _ action: InterruptingAction, targetIsFrontmost: Bool, foreground: Bool
) -> CLIError? {
  guard !foreground else { return nil }
  let reason: String
  switch action {
  case .select: reason = "select opens a real menu, which can raise the window"
  case .menuPress: reason = "pressing this opens a real menu, which can raise the window"
  case .focus where targetIsFrontmost:
    reason = "focus would move the cursor in the app the user is using"
  case .typedSet where targetIsFrontmost:
    reason = "set would have to focus the field and type in the app the user is using"
  case .focus, .typedSet: return nil
  }
  let state =
    action == .typedSet
    ? "The direct write was attempted and did not take effect when read back; focus and typing "
      + "were not attempted. Inspect the field, ask the user, then "
    : "The step changed nothing. Ask the user first, then "
  return CLIError(
    "refused, this step could interrupt the user: \(reason). \(state)"
      + "retry with foreground: true (CLI --foreground)")
}

/// Why typing must stop before the next chunk of text, or nil to carry on.
func typingStop(fieldFocused: Bool, targetIsFrontmost: Bool, foreground: Bool) -> String? {
  if !fieldFocused { return "the field lost focus" }
  if targetIsFrontmost && !foreground { return "the app came to the front" }
  return nil
}

/// True when the target app moved to the front between two looks. Another app coming
/// forward is the user switching, which is fine.
func targetCameForward(wasFrontmost: Bool, isFrontmost: Bool) -> Bool {
  !wasFrontmost && isFrontmost
}

/// The report for a state-changing step during which the target app came forward. `failure`
/// is the step's own error, and `dispatched` whether its action may have reached the app.
func cameForwardNote(failure: String?, dispatched: Bool) -> String {
  let note = "stopped: the target app came to the front during this step"
  guard let failure else { return note + "; the step ran, so do not resend it" }
  // Refusals ("refused", "refusing") never send the action.
  if !dispatched || failure.hasPrefix("refus") { return note }
  return note + "; the step may have run, so inspect the window before trying again"
}

/// Asks both the app and the workspace, and believes either one that says yes.
func isFrontmost(_ pid: pid_t) -> Bool {
  if boolAttribute(applicationElement(pid), kAXFrontmostAttribute as CFString) == true {
    return true
  }
  // NSWorkspace only notices an app switch when the run loop turns.
  CFRunLoopRunInMode(.defaultMode, 0, false)
  return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
}

/// Looks again after a state-changing step, allowing a moment for an app to activate itself.
func cameForwardAfterStep(_ pid: pid_t, wasFrontmost: Bool) -> Bool {
  guard !wasFrontmost else { return false }
  Thread.sleep(forTimeInterval: 0.1)
  return targetCameForward(wasFrontmost: wasFrontmost, isFrontmost: isFrontmost(pid))
}

/// The session dictionary is public API; the lock key in it is not documented.
func isScreenLocked() -> Bool {
  let session = CGSessionCopyCurrentDictionary() as? [String: Any]
  return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
}
