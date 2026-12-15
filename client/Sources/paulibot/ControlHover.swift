import SwiftUI

/// Only the icon moves on pointer entry and exit. Keep hit targets and text in place.
struct HoverFeedback {
    let highlighted: Bool
    let reducedMotion: Bool

    var travel: CGFloat { highlighted && !reducedMotion ? 1.5 : 0 }
    var animation: Animation? {
        reducedMotion ? nil : .easeOut(duration: highlighted ? 0.12 : 0.16)
    }
}

struct ControlHover<Label: View>: View {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @State private var inside = false
    @ViewBuilder var label: (HoverFeedback) -> Label

    var body: some View {
        label(HoverFeedback(highlighted: enabled && inside, reducedMotion: reducedMotion))
            .onControlHover { entered in
                guard entered != inside else { return }
                let feedback = HoverFeedback(highlighted: entered, reducedMotion: reducedMotion)
                withAnimation(enabled ? feedback.animation : nil) { inside = entered }
            }
            .onDisappear { inside = false }
    }
}

extension View {
    func hoverTint(radius: CGFloat = 8, selected: Bool = false) -> some View {
        ControlHover { hover in
            background(Color.primary.opacity(selected ? 0.09 : hover.highlighted ? 0.055 : 0),
                       in: RoundedRectangle(cornerRadius: radius))
        }
    }

    func hoverEmphasis(pressed: Bool = false) -> some View {
        ControlHover { hover in
            opacity(pressed ? 0.75 : hover.highlighted ? 0.87 : 1)
        }
    }

    func onControlHover(_ change: @escaping (Bool) -> Void) -> some View {
        background(ControlHoverArea(onChange: change).accessibilityHidden(true))
    }
}

/// Track visible bounds even in inactive panels without intercepting clicks or drags.
private struct ControlHoverArea: NSViewRepresentable {
    var onChange: (Bool) -> Void

    final class Tracker: NSView {
        var onChange: (Bool) -> Void = { _ in }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            // .inVisibleRect follows scrolling and resizing without recreating the tracking area.
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func mouseEntered(with event: NSEvent) { onChange(true) }
        override func mouseExited(with event: NSEvent) { onChange(false) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Tracker {
        let view = Tracker(frame: .zero)
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: Tracker, context: Context) { view.onChange = onChange }
}
