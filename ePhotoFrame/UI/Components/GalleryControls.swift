import SwiftUI

struct GallerySegment: View {
    let title: String
    var symbol: String?
    var compactTitle: String?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                if let symbol {
                    Label(title, systemImage: symbol).fixedSize()
                    if let compactTitle {
                        Text(compactTitle).multilineTextAlignment(.center)
                    } else {
                        Image(systemName: symbol)
                    }
                } else {
                    Text(title).multilineTextAlignment(.center)
                }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(selected ? Theme.Text.primary : Theme.Text.secondary)
            .padding(.horizontal, Theme.Space.xs)
            .frame(maxWidth: .infinity, minHeight: Theme.Space.tap - 2 * Theme.Space.xs)
            .background(
                selected ? Theme.Surface.selected : .clear,
                in: RoundedRectangle(cornerRadius: symbol == nil ? 10 : 22)
            )
            .padding(.vertical, Theme.Space.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct GallerySegments<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    var rounded = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: rounded ? 26 : Theme.Radius.element)
        let layout = typeSize.isAccessibilitySize && !rounded
            ? AnyLayout(VStackLayout(spacing: 0))
            : AnyLayout(HStackLayout(spacing: 0))
        layout(content)
            .padding(.horizontal, Theme.Space.xs)
            .background(Theme.Surface.inset, in: shape)
            .overlay { shape.strokeBorder(Theme.Surface.border) }
    }
}

struct GallerySwitch: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: Theme.Space.sm) {
                configuration.label
                    .frame(maxWidth: .infinity, alignment: .leading)
                Capsule()
                    .fill(configuration.isOn ? Theme.Accent.gold : Theme.Surface.selected)
                    .frame(width: 44, height: 26)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle()
                            .fill(configuration.isOn ? Theme.Text.onGold : Theme.Text.secondary)
                            .padding(3)
                    }
                    .id(reduceMotion && configuration.isOn)
                    .transition(.opacity)
            }
            .animation(reduceMotion ? Theme.Motion.fade : Theme.Motion.selection, value: configuration.isOn)
            .frame(minHeight: Theme.Space.tap)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

struct PhotoGlassButton: View {
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .frame(width: 36, height: 36)
                .photoGlass()
                .frame(minWidth: Theme.Space.tap, minHeight: Theme.Space.tap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}
