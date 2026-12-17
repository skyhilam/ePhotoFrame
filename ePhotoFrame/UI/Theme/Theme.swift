import SwiftUI

/// Native Astryx tokens for the gallery. Both system appearances use the
/// same dark canvas, system text styles, 4 pt spacing scale and gold accent.
enum Theme {
    enum Surface {
        static let background = Color(red: 0.078, green: 0.075, blue: 0.071)
        static let raised = Color(red: 0.118, green: 0.110, blue: 0.102)
        static let card = Color.white.opacity(0.045)
        static let inset = Color.black.opacity(0.24)
        static let selected = Color.white.opacity(0.13)
        static let selectedOption = Accent.gold.opacity(0.10)
        static let border = Color.white.opacity(0.12)
    }

    enum Text {
        static let primary = Color.white
        static let secondary = Color(white: 0.75)
        static let onGold = Color(red: 0.18, green: 0.115, blue: 0.045)
    }

    enum Accent {
        static let gold = Color(red: 1, green: 0.851, blue: 0.541)
        static let honey = Color(red: 0.961, green: 0.769, blue: 0.420)
        static let gradient = LinearGradient(
            colors: [gold, honey], startPoint: .topLeading, endPoint: .bottomTrailing
        )
    }

    // Status foregrounds on the gallery canvas in both system appearances.
    enum Status {
        static let success = Color(red: 0.52, green: 0.88, blue: 0.72)
        static let warning = Color(red: 1, green: 0.77, blue: 0.46)
        static let danger = Color(red: 1, green: 0.60, blue: 0.58)
    }

    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let gutter: CGFloat = 16
        static let lg: CGFloat = 20
        static let xl: CGFloat = 32
        static let tap: CGFloat = 44
        // Thumbnail strip, import note, pose controls through Start and pinned send bar.
        static let editorControls: CGFloat = 368
        static let resumeRow: CGFloat = 60
        static let maxWidth: CGFloat = 1180
    }

    enum Radius {
        static let element: CGFloat = 12
        static let button: CGFloat = 16
        static let card: CGFloat = 20
        static let photo: CGFloat = 24
    }

    enum Typography {
        static let status = Font.title2.bold()
        static let body = Font.subheadline
        static let title = Font.title3.bold()
        static let action = Font.headline
        static let label = Font.subheadline.weight(.semibold)
        static let detail = Font.caption
        static let estimate = detail.monospacedDigit()
    }

    enum Elevation {
        static let shadow = Color.black.opacity(0.22)
        static let radius: CGFloat = 14
    }

    enum Motion {
        static let fade = Animation.easeOut(duration: 0.16)
        static let selection = Animation.snappy(duration: 0.25)
    }
}

struct GalleryBackground: View {
    var body: some View {
        LinearGradient(
            colors: [Theme.Surface.background, Theme.Surface.raised, Theme.Surface.background],
            startPoint: .top, endPoint: .bottom
        )
        .overlay {
            RadialGradient(
                colors: [Theme.Accent.honey.opacity(0.065), .clear],
                center: .bottomLeading, startRadius: 0, endRadius: 640
            )
        }
        .ignoresSafeArea()
    }
}

extension View {
    func galleryPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card)
        return background(Theme.Surface.card, in: shape)
            .overlay { shape.strokeBorder(Theme.Surface.border) }
    }

    func photoGlass() -> some View {
        foregroundStyle(.white)
            .background(.black.opacity(0.42), in: Capsule())
            .background(.ultraThinMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(Theme.Surface.border) }
    }
}

struct GoldButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.Typography.action)
            .foregroundStyle(Theme.Text.onGold)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Theme.Accent.gradient, in: RoundedRectangle(cornerRadius: Theme.Radius.button))
            .shadow(color: Theme.Elevation.shadow, radius: Theme.Elevation.radius, y: 5)
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
