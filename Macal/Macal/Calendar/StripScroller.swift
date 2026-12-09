import AppKit
import MacalKit
import SwiftUI

/// Scrolls a calendar strip position with the trackpad and the mouse wheel, and snaps it to a
/// whole day or week when scrolling ends. One per `CalendarRootView`; the grids hand it the
/// scroll wheel events over them through `ScrollWheelReader`.
@MainActor
final class StripScroller {
    private var tracker = StripScrollTracker()
    private var pendingSnap: Task<Void, Never>?

    /// Handles a scroll wheel event for a strip along `axis` whose units are `unitLength`
    /// points long. Returns true when the event was used and must not reach the views under
    /// it. `onMove` runs whenever the position changes.
    func handle(
        _ event: NSEvent, isInside: Bool, axis: StripScrollTracker.Axis, unitLength: CGFloat,
        position: Binding<Double>, onMove: () -> Void
    ) -> Bool {
        // A held mouse button is an event drag; scrolling under it would move the drop target.
        guard NSEvent.pressedMouseButtons & 1 == 0 else { return false }
        let result = tracker.handle(
            StripScrollTracker.Event(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                isPrecise: event.hasPreciseScrollingDeltas,
                phase: Self.phase(event.phase),
                momentumPhase: Self.phase(event.momentumPhase),
                isInside: isInside
            ),
            axis: axis,
            unitLength: Double(unitLength)
        )
        if result.consumes {
            pendingSnap?.cancel()
            pendingSnap = nil
        }
        if result.move != 0 {
            position.wrappedValue += result.move
            onMove()
        }
        if result.step != 0 {
            withAnimation(.snappy(duration: 0.25)) {
                position.wrappedValue = position.wrappedValue.rounded() + Double(result.step)
            }
            onMove()
        }
        switch result.snap {
        case .none:
            break
        case .now:
            snap(position)
        case .after(let seconds):
            pendingSnap?.cancel()
            pendingSnap = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                self?.snap(position)
            }
        }
        return result.consumes
    }

    /// Stops a snap that is waiting, before the position is set some other way.
    func cancelSnap() {
        pendingSnap?.cancel()
        pendingSnap = nil
    }

    private func snap(_ position: Binding<Double>) {
        pendingSnap = nil
        let snapped = position.wrappedValue.rounded()
        guard snapped != position.wrappedValue else { return }
        withAnimation(.snappy(duration: 0.3)) { position.wrappedValue = snapped }
    }

    private static func phase(_ phase: NSEvent.Phase) -> StripScrollTracker.Phase {
        if phase.contains(.began) { return .began }
        if phase.contains(.changed) { return .changed }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.cancelled) { return .cancelled }
        if phase.contains(.mayBegin) { return .mayBegin }
        if phase.contains(.stationary) { return .stationary }
        return .none
    }
}

/// Hands the scroll wheel events of this view's window to `handler` before any view sees
/// them, with whether the pointer is over this view; `handler` returns true to keep an event
/// from the views under the pointer. Placed as a background, it never takes clicks.
struct ScrollWheelReader: NSViewRepresentable {
    let handler: (NSEvent, Bool) -> Bool

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.handler = handler
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.handler = handler
    }

    static func dismantleNSView(_ view: ReaderView, coordinator: ()) {
        view.stop()
    }

    final class ReaderView: NSView {
        var handler: ((NSEvent, Bool) -> Bool)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window === window, let handler = self.handler else {
                    return event
                }
                let isInside = self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                return handler(event, isInside) ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
