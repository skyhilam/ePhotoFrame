import SwiftUI

/// Screen coordinates in the 1983 × 793 Room asset. Scale the whole
/// composition together so the bezel stays aligned even in a narrow card.
struct RoomPreview: View {
    let image: CGImage?
    var empty = false

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, geometry.size.height * 2.21)
            let height = width / 2.21
            Image("Room")
                .resizable()
                .frame(width: width, height: height)
                .overlay {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .frame(width: width * 812 / 1983, height: height * 546 / 793)
                            .background(.black)
                            .clipShape(RoundedRectangle(cornerRadius: width * 0.01))
                            .position(x: width * 990 / 1983, y: height * 368 / 793)
                    } else if empty {
                        Image(systemName: "photo.badge.plus")
                            .font(.system(size: width * 0.088, weight: .light))
                            .foregroundStyle(Theme.Accent.gradient)
                            .offset(y: -height * 0.035)
                    } else {
                        ProgressView().tint(Theme.Accent.gold)
                    }
                }
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("客廳的 iPad 實景預覽")
    }
}
