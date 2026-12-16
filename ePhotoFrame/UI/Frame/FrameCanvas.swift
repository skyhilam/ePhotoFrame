import SwiftUI

/// In landscape the controls sit on the shelf, below the tablet bezel.
/// In portrait leave space below the room for the two rows of controls.
struct FrameRoomLayout {
    let width: CGFloat
    let height: CGFloat
    let top: CGFloat
    let bottom: CGFloat

    init(size: CGSize) {
        let gutter = size.width >= 700 ? Theme.Space.xl : Theme.Space.gutter
        let available = max(1, size.height - 2 * gutter)
        width = min(Theme.Space.maxWidth, max(0, size.width - 2 * gutter), available * 2.21)
        height = max(width / 2.21, min(width / 1.2, available - 180))
        top = gutter + max(0, available - height - 180) / 2
        bottom = size.height - top - height
    }
}

struct FrameCanvas: View {
    let photo: Photo?
    let masterEnabled: Bool
    let storage: any PhotoStoring
    let room: Bool
    let fullScreen: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var scale
    @State private var slide: Slide?

    private struct Slide {
        let request: Request
        let image: CGImage?
    }

    struct Request: Hashable {
        let original: String
        let processed: String?
        let pixels: Int

        // Match Core's default sync variant. Never run an enhancement for playback.
        func load(from storage: any PhotoStoring) async -> CGImage? {
            if let processed, let image = storage.thumbnail(
                for: processed, isProcessed: true, maxPixelSize: pixels
            ) {
                return image
            }
            return storage.thumbnail(for: original, isProcessed: false, maxPixelSize: pixels)
        }
    }

    nonisolated static func processedFilename(for photo: Photo, masterEnabled: Bool) -> String? {
        photo.defaultProcessedFilename(masterEnabled: masterEnabled)
    }

    nonisolated static func makeRequest(
        for photo: Photo,
        masterEnabled: Bool,
        pixels: Int = 2048
    ) -> Request {
        Request(
            original: photo.originalFilename,
            processed: processedFilename(for: photo, masterEnabled: masterEnabled),
            pixels: pixels
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let request = photo.map {
                Self.makeRequest(
                    for: $0,
                    masterEnabled: masterEnabled,
                    pixels: max(size.width, size.height) * scale > 2048 ? 3072 : 2048
                )
            }
            ZStack {
                if let slide {
                    if let image = slide.image {
                        scene(image, size: size)
                            .id(slide.request)
                            .transition(.opacity)
                    } else {
                        ContentUnavailableView(
                            "無法讀取相片", systemImage: "exclamationmark.triangle",
                            description: Text("請返回編輯重新加入這張相片，或從 iPhone 再次傳送。")
                        )
                    }
                } else {
                    ProgressView("正在載入相片…").tint(Theme.Accent.gold)
                }
            }
            .frame(width: size.width, height: size.height)
            .animation(reduceMotion ? Theme.Motion.fade : .easeInOut(duration: 0.65), value: slide?.request)
            .task(id: request) {
                guard let request, request != slide?.request else { return }
                let image = await request.load(from: storage)
                guard !Task.isCancelled else { return }
                // Keep the previous image visible until the new one is ready.
                slide = Slide(request: request, image: image)
            }
        }
        .ignoresSafeArea(edges: fullScreen ? .all : [])
    }

    @ViewBuilder private func scene(_ image: CGImage, size: CGSize) -> some View {
        if fullScreen {
            if room {
                // Keep the entire tablet visible even on a portrait phone.
                RoomPreview(image: image)
                    .frame(width: min(size.width, size.height * 2.21), height: min(size.height, size.width / 1.08))
            } else {
                photoSurface(image)
            }
        } else if room {
            let layout = FrameRoomLayout(size: size)
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                RoomPreview(image: image)
                    .frame(width: layout.width, height: layout.height)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                    .shadow(color: Theme.Elevation.shadow, radius: Theme.Elevation.radius, y: 6)
                if layout.bottom >= 180 {
                    Text("客廳的 iPad · 實景預覽")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Text.secondary)
                }
            }
            .padding(.top, layout.top)
            .frame(maxHeight: .infinity, alignment: .top)
        } else {
            photoSurface(image)
                .aspectRatio(4 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                .shadow(color: Theme.Elevation.shadow, radius: Theme.Elevation.radius, y: 6)
                .frame(maxWidth: Theme.Space.maxWidth)
                .padding(Theme.Space.gutter)
        }
    }

    private func photoSurface(_ image: CGImage) -> some View {
        GeometryReader { proxy in
            let size = proxy.size
            let source = Image(decorative: image, scale: 1).resizable()
            let ratio = CGFloat(image.width) / CGFloat(image.height)
            ZStack {
                if abs(size.width - size.height * ratio) > 1 {
                    source.scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                        .blur(radius: 36, opaque: true)
                        .opacity(0.48)
                }
                source.scaledToFit()
                    .frame(width: size.width, height: size.height)
            }
            .background(.black)
            .clipped()
        }
    }
}
