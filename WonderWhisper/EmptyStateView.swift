import SwiftUI

/// The one empty state: a symbol, a short title, at most one line of guidance and an optional
/// action. Built on `ContentUnavailableView` so it looks like the system's.
struct EmptyStateView: View {
  let title: String
  let systemImage: String
  var message: String?
  var actionTitle: String?
  var action: (() -> Void)?

  init(
    _ title: String,
    systemImage: String,
    message: String? = nil,
    actionTitle: String? = nil,
    action: (() -> Void)? = nil
  ) {
    self.title = title
    self.systemImage = systemImage
    self.message = message
    self.actionTitle = actionTitle
    self.action = action
  }

  var body: some View {
    ContentUnavailableView {
      Label(title, systemImage: systemImage)
    } description: {
      if let message {
        Text(message)
      }
    } actions: {
      if let actionTitle, let action {
        Button(actionTitle, action: action)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

#Preview {
  EmptyStateView(
    "No meetings yet",
    systemImage: "person.2",
    message: "Start one from the toolbar.",
    actionTitle: "Start Meeting"
  ) {}
  .frame(width: 400, height: 300)
}
