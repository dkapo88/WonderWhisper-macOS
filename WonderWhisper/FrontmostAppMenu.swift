import AppKit
import ApplicationServices

/// Clicks a menu item in the frontmost app's menu bar through Accessibility.
enum FrontmostAppMenu {
  /// Presses the first menu item (depth-first) for which `isMatch` returns true. `isMatch`
  /// runs only for elements whose role is a menu item and reads whatever attributes it needs.
  static func pressItem(where isMatch: (AXUIElement) -> Bool) -> Bool {
    guard let app = NSWorkspace.shared.frontmostApplication else { return false }
    let appAX = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(appAX, 0.25)
    var menubarObj: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appAX, kAXMenuBarAttribute as CFString, &menubarObj) == .success,
          let menubarCF = menubarObj else { return false }
    guard CFGetTypeID(menubarCF) == AXUIElementGetTypeID() else { return false }
    let menubar = menubarCF as! AXUIElement
    if let item = findItem(in: menubar, where: isMatch) {
      let res = AXUIElementPerformAction(item, kAXPressAction as CFString)
      return res == .success
    }
    return false
  }

  private static func findItem(
    in element: AXUIElement,
    depth: Int = 0,
    where isMatch: (AXUIElement) -> Bool
  ) -> AXUIElement? {
    if depth > 6 { return nil } // avoid runaway recursion
    AXUIElementSetMessagingTimeout(element, 0.25)
    var childrenObj: CFTypeRef?
    if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenObj) != .success { return nil }
    guard let children = childrenObj as? [AXUIElement] else { return nil }
    for child in children {
      var roleObj: CFTypeRef?
      _ = AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleObj)
      let role = roleObj as? String ?? ""
      if role == (kAXMenuItemRole as String), isMatch(child) { return child }
      if let found = findItem(in: child, depth: depth + 1, where: isMatch) { return found }
    }
    return nil
  }
}
