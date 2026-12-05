import SwiftUI

/// iOS 27 Liquid Glass optical surface styling (refraction sheen, specular rim, deep floating shadow).
struct LiquidGlassBackground<S: InsettableShape>: View {
    let shape: S
    var tint: Color = .clear

    var body: some View {
        ZStack {
            shape
                .fill(.ultraThinMaterial)
            shape
                .fill(
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity(0.24), location: 0.0),
                            .init(color: .white.opacity(0.05), location: 0.38),
                            .init(color: .white.opacity(0.01), location: 0.65),
                            .init(color: .white.opacity(0.14), location: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            if tint != .clear {
                shape.fill(tint)
            }
        }
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.72), location: 0.0),
                        .init(color: .white.opacity(0.18), location: 0.35),
                        .init(color: .white.opacity(0.07), location: 0.65),
                        .init(color: .white.opacity(0.45), location: 1.0)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.9
            )
        )
        .shadow(color: .black.opacity(0.48), radius: 18, x: 0, y: 8)
    }
}

struct LiquidPressButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.91

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .brightness(configuration.isPressed ? 0.08 : 0.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.68), value: configuration.isPressed)
    }
}

extension View {
    func liquidGlassCapsule(tint: Color = .clear) -> some View {
        self.background(LiquidGlassBackground(shape: Capsule(), tint: tint))
    }

    func liquidGlassCircle(tint: Color = .clear) -> some View {
        self.background(LiquidGlassBackground(shape: Circle(), tint: tint))
    }

    func liquidGlassRounded(_ radius: CGFloat = 22, tint: Color = .clear) -> some View {
        self.background(LiquidGlassBackground(shape: RoundedRectangle(cornerRadius: radius, style: .continuous), tint: tint))
    }
}

struct GlassDivider: View {
    var height: CGFloat = 22

    var body: some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: [.clear, .white.opacity(0.28), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .frame(width: 1, height: height)
    }
}
