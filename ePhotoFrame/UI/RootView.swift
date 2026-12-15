import SwiftUI
import UIKit

/// PR1 最簡佔位根視圖：iPhone 預設顯示「編輯」，iPad 預設顯示「相框」。
/// 完整介面將於 PR3 替換。
struct RootView: View {
    @Environment(LibraryStore.self) private var libraryStore
    @Environment(SlideshowController.self) private var slideshowController

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.067, blue: 0.063)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: isPad ? "photo.on.rectangle.angled" : "slider.horizontal.3")
                    .font(.system(size: 40, weight: .medium))
                    .foregroundStyle(.tint)

                Text(isPad ? "相框" : "編輯")
                    .font(.largeTitle.weight(.semibold))
                    .foregroundStyle(.white)

                Text("ePhotoFrame • \(libraryStore.photos.count) 張相片")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
        }
        .onAppear {
            slideshowController.updatePhotoCount(libraryStore.photos.count)
        }
    }
}
