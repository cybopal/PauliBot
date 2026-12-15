import AppKit
import SwiftUI

// Shared primitives for the floating Pauli mascot (blue-dot white-faced robot): state, top-right badge, and mouse interaction surface.
// Layout, scheduling, and rendering live in PauliView.swift; physics and animation live in PauliPet.swift.

enum MascotState: Equatable {
    /// Idle
    case idle
    /// Actively listening to voice input (recording)
    case listening
    /// Agent is thinking
    case thinking
    /// Performing computer actions
    case working
    /// Waiting for user input (confirmation, handoff, or permission)
    case attention
    /// Just finished a task
    case done
    /// Encountered an error or failure
    case failed
}

/// Small status badge shown at the top-right corner of the mascot.
enum MascotBadge: Equatable { case done, attention, failed, interrupted }

/// Corner status badge: green checkmark for done, orange exclamation for attention, red for failure, amber pause for interrupted.
struct BadgeView: View {
    var badge: MascotBadge
    var still: Bool
    @State private var shown = false

    private var color: Color {
        switch badge {
        case .done: return hudColor(0x19C332)
        case .attention: return hudColor(0xFF6A00)
        case .failed: return hudColor(0xF04438)
        case .interrupted: return hudColor(0xF79009)
        }
    }

    var body: some View {
        ZStack {
            Circle().fill(color).shadow(color: color.opacity(0.45), radius: 3, y: 2)
            switch badge {
            case .interrupted:
                // Pause bars
                HStack(spacing: 2.4) {
                    Capsule().fill(.white).frame(width: 2.4, height: 7.5)
                    Capsule().fill(.white).frame(width: 2.4, height: 7.5)
                }
            case .done:
                SVGPath(d: "M1.6 5.2L3.8 7.4L8.4 2.6", box: 10)
                    .stroke(.white, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .frame(width: 10, height: 10)
            case .attention, .failed:
                VStack(spacing: 1.2) {
                    Capsule().fill(.white).frame(width: 2.2, height: 6)
                    Circle().fill(.white).frame(width: 2.4, height: 2.4)
                }
            }
        }
        .frame(width: 19, height: 19)
        .scaleEffect(shown || still ? 1 : 0.3)
        .opacity(shown || still ? 1 : 0)
        .onAppear { withAnimation(.spring(response: 0.38, dampingFraction: 0.55)) { shown = true } }
        .allowsHitTesting(false)
    }
}

// MARK: - Mouse Input (Click, Drag, Right-Click)

/// Invisible overlay covering the mascot: distinguishes clicks from drags (dragging moves the window) and forwards right-clicks for context menus.
/// Backed by an NSView because SwiftUI's hosting view does not expose these events cleanly in a non-activating panel.
struct MascotMouseSurface: NSViewRepresentable {
    final class Handlers {
        var click: () -> Void = {}
        var rightClick: (NSEvent, NSView) -> Void = { _, _ in }
        var dragBegan: () -> Void = {}
        var dragMoved: () -> Void = {}
        var dragEnded: () -> Void = {}
    }

    final class Surface: NSView {
        let handlers = Handlers()
        private var downAt: NSPoint?
        private var originAtDown: NSPoint?
        private var dragging = false

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            downAt = NSEvent.mouseLocation
            originAtDown = window?.frame.origin
            dragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = downAt, let origin = originAtDown, let window else { return }
            let now = NSEvent.mouseLocation
            let dx = now.x - start.x, dy = now.y - start.y
            if !dragging {
                guard hypot(dx, dy) >= 4 else { return }   // Ignore minor pointer jitter before starting a drag
                dragging = true
                handlers.dragBegan()
            }
            window.setFrameOrigin(NSPoint(x: origin.x + dx, y: origin.y + dy))
            handlers.dragMoved()
        }

        override func mouseUp(with event: NSEvent) {
            defer { downAt = nil; originAtDown = nil }
            guard downAt != nil else { return }
            if dragging {
                dragging = false
                handlers.dragEnded()
            } else {
                handlers.click()
            }
        }

        override func rightMouseDown(with event: NSEvent) { handlers.rightClick(event, self) }
    }

    var handlers: (Handlers) -> Void

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        handlers(view.handlers)
        return view
    }

    func updateNSView(_ nsView: Surface, context: Context) { handlers(nsView.handlers) }
}
