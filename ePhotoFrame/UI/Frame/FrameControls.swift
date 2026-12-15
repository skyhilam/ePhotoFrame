import SwiftUI

struct FrameControls: View {
    enum Action {
        case previous, togglePlayback, next, toggleFullScreen, toggleRoom, edit
    }

    let index: Int
    let count: Int
    let paused: Bool
    let fullScreen: Bool
    let room: Bool
    let perform: (Action) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.xs) {
                playback
                divider
                destinations
            }
            .fixedSize()
            .glassBar()

            VStack(spacing: Theme.Space.sm) {
                playback.glassBar()
                destinations.glassBar()
            }
        }
        .buttonStyle(.plain)
        .font(Theme.Typography.label)
        .shadow(color: Theme.Elevation.shadow, radius: Theme.Elevation.radius, y: 4)
    }

    private var playback: some View {
        HStack(spacing: 0) {
            icon("上一張", "chevron.left", .previous)
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(count < 2)
            icon(paused ? "播放" : "暫停", paused ? "play.fill" : "pause.fill", .togglePlayback)
                .keyboardShortcut(.space, modifiers: [])
            icon("下一張", "chevron.right", .next)
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(count < 2)
            Text("\(index + 1) / \(count)")
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, Theme.Space.sm)
                .accessibilityLabel("第 \(index + 1) 張，共 \(count) 張")
            icon(
                fullScreen ? "退出全螢幕" : "全螢幕",
                fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                .toggleFullScreen
            )
            .keyboardShortcut("f", modifiers: [.control, .command])
        }
    }

    private var destinations: some View {
        HStack(spacing: Theme.Space.xs) {
            destination(room ? "只看相片" : "客廳實景", room ? "photo" : "sofa", .toggleRoom)
                .keyboardShortcut("r", modifiers: .command)
            destination("返回編輯", "slider.horizontal.3", .edit)
                .keyboardShortcut(.cancelAction)
        }
    }

    private var divider: some View {
        Rectangle().fill(Theme.Surface.selected).frame(width: 1, height: 22)
    }

    private func icon(_ title: String, _ symbol: String, _ action: Action) -> some View {
        Button { perform(action) } label: {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(action == .togglePlayback ? Theme.Accent.gold : Theme.Text.primary)
                .frame(minWidth: Theme.Space.tap, minHeight: Theme.Space.tap)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }

    private func destination(_ title: String, _ symbol: String, _ action: Action) -> some View {
        Button { perform(action) } label: {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: symbol).fixedSize()
                Text(title).fixedSize()
                Image(systemName: symbol)
            }
            .padding(.horizontal, Theme.Space.sm)
            .frame(minWidth: Theme.Space.tap, minHeight: Theme.Space.tap)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }
}

private extension View {
    func glassBar() -> some View {
        padding(.horizontal, Theme.Space.sm)
            .padding(.vertical, Theme.Space.xs)
            .photoGlass()
    }
}
