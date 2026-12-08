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

/// A secondary action beside the primary one: a hairline outline and primary text, no fill.
struct OutlineButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.controlSize) private var controlSize

  func makeBody(configuration: Configuration) -> some View {
    let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
    return configuration.label
      .font(controlSize == .small ? .callout : .body)
      .foregroundStyle(.primary)
      .padding(.horizontal, controlSize == .small ? DesignTokens.Spacing.xSmall : 10)
      .padding(.vertical, controlSize == .small ? 2 : DesignTokens.Spacing.xxSmall)
      .background(configuration.isPressed ? DesignTokens.Palette.selection : .clear, in: shape)
      .overlay(shape.strokeBorder(DesignTokens.Palette.outline, lineWidth: 0.5))
      .opacity(isEnabled ? 1 : 0.4)
      .contentShape(shape)
  }
}

extension ButtonStyle where Self == OutlineButtonStyle {
  static var outline: OutlineButtonStyle { OutlineButtonStyle() }
}

#Preview {
  HStack {
    Button("Save") {}.buttonStyle(.primary)
    Button("Save") {}.buttonStyle(.primary).disabled(true)
    Button("Cancel") {}
  }
  .padding()
}
