import SwiftUI

/// A settings section header with an optional info popover and an optional trailing accessory
/// (such as a Refresh button). Plain `Text` is enough when neither is needed.
struct SettingsSectionTitle<Accessory: View>: View {
  let title: String
  var info: String?
  private let accessory: Accessory

  init(_ title: String, info: String? = nil, @ViewBuilder accessory: () -> Accessory) {
    self.title = title
    self.info = info
    self.accessory = accessory()
  }

  var body: some View {
    HStack(spacing: DesignTokens.Spacing.xxSmall) {
      Text(title)
        .accessibilityAddTraits(.isHeader)
      if let info {
        InfoButton(title, message: info)
      }
      Spacer(minLength: DesignTokens.Spacing.xSmall)
      accessory
    }
  }
}

extension SettingsSectionTitle where Accessory == EmptyView {
  init(_ title: String, info: String? = nil) {
    self.init(title, info: info) { EmptyView() }
  }
}
