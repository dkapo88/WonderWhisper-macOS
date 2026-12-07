import SwiftUI

/// The one settings row: a title, at most one short muted subtitle, an optional info popover,
/// and the control on the trailing edge. Use it inside a `SettingsPage` section.
///
/// Text budget: the title names the setting in a few words; the subtitle, if any, is one short
/// line that says what it does. Anything longer goes in `info`, never in a footer.
struct SettingsRow<Trailing: View>: View {
  let title: String
  var subtitle: String?
  var info: String?
  private let trailing: Trailing

  init(
    _ title: String,
    subtitle: String? = nil,
    info: String? = nil,
    @ViewBuilder trailing: () -> Trailing
  ) {
    self.title = title
    self.subtitle = subtitle
    self.info = info
    self.trailing = trailing()
  }

  var body: some View {
    LabeledContent {
      trailing
    } label: {
      SettingsRowLabel(title: title, subtitle: subtitle, info: info)
    }
  }
}

/// A `SettingsRow` whose control is a switch.
struct SettingsToggleRow: View {
  let title: String
  var subtitle: String?
  var info: String?
  @Binding var isOn: Bool

  init(_ title: String, subtitle: String? = nil, info: String? = nil, isOn: Binding<Bool>) {
    self.title = title
    self.subtitle = subtitle
    self.info = info
    _isOn = isOn
  }

  var body: some View {
    Toggle(isOn: $isOn) {
      SettingsRowLabel(title: title, subtitle: subtitle, info: info)
    }
  }
}

/// Title, optional info button and optional subtitle, laid out the way a grouped `Form` styles
/// a label: the first view is the title, the next is the secondary line.
struct SettingsRowLabel: View {
  let title: String
  var subtitle: String?
  var info: String?

  var body: some View {
    if let info {
      HStack(spacing: DesignTokens.Spacing.xxSmall) {
        Text(title)
        InfoButton(title, message: info)
      }
    } else {
      Text(title)
    }
    if let subtitle {
      Text(subtitle)
    }
  }
}

#Preview {
  SettingsPage {
    Section("Example") {
      SettingsToggleRow("Paste as rich text", subtitle: "Keeps lists and bold.", isOn: .constant(true))
      SettingsRow("Version 1.0", info: "Longer help lives here.") {
        Button("Check for Updates…") {}
      }
    }
  }
  .frame(width: 560, height: 240)
}
