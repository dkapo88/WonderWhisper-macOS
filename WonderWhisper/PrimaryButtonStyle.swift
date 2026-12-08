import SwiftUI

/// The one filled action on a screen, and the default button of a sheet: neutral fill
/// (near-black in light, near-white in dark) with inverse text, never the accent colour.
struct PrimaryButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.controlSize) private var controlSize

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(controlSize == .small ? .callout.weight(.semibold) : .body.weight(.semibold))
      .foregroundStyle(DesignTokens.Palette.onPrimary)
      .padding(.horizontal, controlSize == .small ? DesignTokens.Spacing.xSmall : 10)
      .padding(.vertical, controlSize == .small ? 2 : DesignTokens.Spacing.xxSmall)
      .background(
        DesignTokens.Palette.primary,
        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
      )
      .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
      .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous))
  }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
  static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
}

#Preview {
  HStack {
    Button("Save") {}.buttonStyle(.primary)
    Button("Save") {}.buttonStyle(.primary).disabled(true)
    Button("Cancel") {}
  }
  .padding()
}
