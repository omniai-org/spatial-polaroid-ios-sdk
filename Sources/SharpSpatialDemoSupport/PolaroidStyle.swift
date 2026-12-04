import SwiftUI

public enum PolaroidStyle {
    public static let shell = color(0xEFE8DA)
    public static let paper = color(0xFFFCF2)
    public static let ink = color(0x1F1D1A)
    public static let muted = color(0x6B6358)
    public static let hairline = color(0xD9CFBD)
    public static let shutter = color(0xAD301F)
    public static let error = color(0xA8321F)
    public static let errorSurface = color(0xF6E3DC)
    public static let success = color(0x3D6B46)

    private static func color(_ rgb: UInt32) -> Color {
        Color(red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }
}

public struct PolaroidButtonStyle: ButtonStyle {
    let primary: Bool

    public init(primary: Bool = false) { self.primary = primary }

    public func makeBody(configuration: Configuration) -> some View {
        Pill(configuration: configuration, primary: primary)
    }

    private struct Pill: View {
        @Environment(\.isEnabled) var enabled
        let configuration: Configuration
        let primary: Bool

        var body: some View {
            configuration.label
                .font(.callout.weight(.semibold))
                .foregroundStyle(primary ? PolaroidStyle.paper : PolaroidStyle.ink)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 15)
                .padding(.vertical, 8)
                .frame(minHeight: 48)
                .background(primary ? PolaroidStyle.shutter : .clear, in: Capsule())
                .overlay { Capsule().strokeBorder(primary ? .clear : PolaroidStyle.hairline) }
                .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.45)
                .contentShape(Capsule())
        }
    }
}
