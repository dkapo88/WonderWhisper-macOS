import AppKit
import ApplicationServices

/// Clicks a menu item in the frontmost app's menu bar through Accessibility.
enum FrontmostAppMenu {
  /// The Edit menu's title in an app running in English. Other languages fall back to the
  /// whole menu bar.
  static let editMenuTitle = "Edit"

  /// Presses the first menu item (depth-first) for which `isMatch` returns true. `isMatch`
  /// runs only for elements whose role is a menu item and reads whatever attributes it needs.
  static func pressItem(where isMatch: (AXUIElement) -> Bool) -> Bool {
    guard let menubar = frontmostMenuBar(),
          let item = findItem(in: menubar, where: isMatch) else { return false }
    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
  }

  /// Like `pressItem`, but looks in the Edit menu first, which is where Paste lives. That
  /// skips walking the Apple, app and File menus (and their submenus) on the way, the bulk of
  /// the search. The menu bar is read fresh on every call, so no element is ever kept across
  /// a focus change. When there is no menu titled Edit, or it holds no match, the whole menu
  /// bar is searched as before.
  static func pressEditMenuItem(where isMatch: (AXUIElement) -> Bool) -> Bool {
    guard let menubar = frontmostMenuBar() else { return false }
    let menus = children(of: menubar)
    let item: AXUIElement?
    if let index = editMenuIndex(inTitles: menus.map { title(of: $0) }),
       let found = findItem(in: menus[index], where: isMatch) {
      item = found
    } else {
      item = findItem(in: menubar, where: isMatch)
    }
    guard let item else { return false }
    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
  }

  /// Which top-level menu is Edit, given the menu bar's titles in order.
  static func editMenuIndex(inTitles titles: [String?]) -> Int? {
    titles.firstIndex { $0 == editMenuTitle }
  }

  private static func frontmostMenuBar() -> AXUIElement? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let appAX = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(appAX, 0.25)
    var menubarObj: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appAX, kAXMenuBarAttribute as CFString, &menubarObj) == .success,
          let menubarCF = menubarObj else { return nil }
    guard CFGetTypeID(menubarCF) == AXUIElementGetTypeID() else { return nil }
    return (menubarCF as! AXUIElement)
  }

  private static func children(of element: AXUIElement) -> [AXUIElement] {
    AXUIElementSetMessagingTimeout(element, 0.25)
    var childrenObj: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenObj) == .success
    else { return [] }
    return childrenObj as? [AXUIElement] ?? []
  }

  private static func title(of element: AXUIElement) -> String? {
    var titleObj: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleObj) == .success
    else { return nil }
    return titleObj as? String
  }

  private static func findItem(
    in element: AXUIElement,
    depth: Int = 0,
    where isMatch: (AXUIElement) -> Bool
  ) -> AXUIElement? {
    if depth > 6 { return nil } // avoid runaway recursion
    for child in children(of: element) {
      var roleObj: CFTypeRef?
      _ = AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleObj)
      let role = roleObj as? String ?? ""
      if role == (kAXMenuItemRole as String), isMatch(child) { return child }
      if let found = findItem(in: child, depth: depth + 1, where: isMatch) { return found }
    }
    return nil
  }
}
