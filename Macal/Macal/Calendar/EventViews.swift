import AppKit
import MacalKit
import SwiftUI

/// Callbacks from the grids to `CalendarRootView`, which owns selection, opening, creating,
/// deletion and navigation.
struct CalendarActions {
    var showDay: (Date) -> Void = { _ in }
    /// A single click on an event.
    var select: (CalendarSelection) -> Void = { _ in }
    /// A double click on an event, or Return on the selected one: opens the event view.
    var open: (CalendarSelection) -> Void = { _ in }
    /// A single click on empty space: deselects and remembers the place for Paste.
    var selectSlot: (CalendarSlot) -> Void = { _ in }
    /// Clears the selection without remembering a place (a drag starting).
    var deselect: () -> Void = {}
    /// A double click on empty space: creates "New Event" there and opens it.
    var create: (_ start: Date, _ end: Date, _ isAllDay: Bool) -> Void = { _, _, _ in }
    var delete: (CalendarEvent) -> Void = { _ in }
    /// A drag ended on a new place: moves the event to `timing`, or copies it there when
    /// `isCopy` (⌥ held).
    var drop: (_ event: CalendarEvent, _ timing: EventTiming, _ isCopy: Bool) -> Void = { _, _, _ in }
    /// The open event view saved the event; its identifier and start may have changed.
    var saved: (CalendarEvent) -> Void = { _ in }
    /// A text field in the open event view gained or lost focus.
    var editingText: (Bool) -> Void = { _ in }
    /// Changes each time an event view opens, so every opening starts fresh.
    var openID = 0
    /// The open event view focuses the title with its text selected (a just-created event).
    var selectsTitle = false
}

/// The selected event, as the piece of it that was clicked.
struct CalendarSelection: Equatable {
    /// The drawn piece (a day segment, an all-day bar or a month line). Opening anchors to it.
    let pieceID: String
    let event: CalendarEvent
    /// Start of the day the piece is drawn on.
    let day: Date
}

/// An empty place clicked in a grid: its day, and its time in the hour grid.
struct CalendarSlot: Equatable {
    let day: Date
    /// Seconds from the start of `day`; nil in the all-day row and the month view.
    let time: TimeInterval?
}

/// Click handlers read the click count of the current mouse event instead of using
/// `onTapGesture(count: 2)`, which holds back every single click on the view and its
/// children until the double-click interval has passed.
enum Click {
    @MainActor static var isDouble: Bool { (NSApp.currentEvent?.clickCount ?? 1) >= 2 }
}

/// The keyboard during an event drag: Esc cancels the drag, ⌥ switches between moving and
/// copying. A local event monitor, because the grid may not have keyboard focus and a held
/// mouse button sends no modifier changes to gestures.
@MainActor
final class EventDragKeys {
    private var monitor: Any?

    var isWatching: Bool { monitor != nil }

    /// Starts watching; does nothing when already watching. Stops on its own once no mouse
    /// button is down, in case a drag ends without reporting it.
    func start(onEscape: @escaping () -> Void, onOption: @escaping (Bool) -> Void) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard NSEvent.pressedMouseButtons & 1 != 0 else {
                self?.stop()
                return event
            }
            if event.type == .keyDown, event.keyCode == 53 {
                onEscape()
                self?.stop()
                return nil
            }
            if event.type == .flagsChanged {
                onOption(event.modifierFlags.contains(.option))
            }
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// ⌥ is held right now.
    static var isOptionDown: Bool { NSEvent.modifierFlags.contains(.option) }
}

extension PointerStyle {
    /// The system's copy cursor (an arrow with a plus), shown while ⌥-dragging an event.
    static var dragCopy: PointerStyle {
        let cursor = NSCursor.dragCopy
        let size = cursor.image.size
        let hotSpot = size.width > 0 && size.height > 0
            ? UnitPoint(x: cursor.hotSpot.x / size.width, y: cursor.hotSpot.y / size.height)
            : .topLeading
        return .image(Image(nsImage: cursor.image), hotSpot: hotSpot)
    }
}

/// The calendar color mark used everywhere an event or calendar is identified.
struct CalendarColorBar: View {
    let color: Color
    var height: CGFloat? = nil

    var body: some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(color)
            .frame(width: 3, height: height)
    }
}

/// A timed or all-day event drawn as a tinted block with the calendar color as its left edge.
/// Selection is a neutral outline; the tint stays the calendar's.
struct EventBlockView: View {
    let event: CalendarEvent
    let isSelected: Bool
    /// The block's height, known from the grid's layout (no GeometryReader per block).
    let height: CGFloat
    var showsTime = true

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let compact = height < 34
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(event.color)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                if compact || !showsTime {
                    singleLine
                } else {
                    Text(event.displayTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(max(1, Int((height - 18) / 14)))
                    Text(timeText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, compact ? 1 : 3)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(event.color.opacity(colorScheme == .dark ? 0.32 : 0.18))
        .background(.background)
        .clipShape(shape)
        .overlay {
            if isSelected {
                shape.strokeBorder(Color.primary.opacity(0.6), lineWidth: 1.5)
            }
        }
    }

    private var singleLine: some View {
        HStack(spacing: 4) {
            Text(event.displayTitle)
                .font(.caption.weight(.semibold))
                .layoutPriority(1)
            if showsTime && !event.belongsInAllDayRow {
                Text(event.start, format: .dateTime.hour().minute())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
    }

    private var timeText: String {
        (event.start..<event.end).formatted(.interval.hour().minute())
    }
}

extension View {
    /// The opened event's view, in a popover anchored to `rect` in this view's coordinate
    /// space. One per grid region, shown only while `opened` is set, instead of one per event.
    func openedEventPopover(
        _ opened: CalendarEvent?, at rect: CGRect, arrowEdge: Edge, isOpen: Binding<Bool>, actions: CalendarActions
    ) -> some View {
        popover(
            isPresented: Binding(get: { opened != nil }, set: { if !$0 { isOpen.wrappedValue = false } }),
            attachmentAnchor: .rect(.rect(rect)),
            arrowEdge: arrowEdge
        ) {
            if let opened {
                EventView(
                    event: opened,
                    selectsTitle: actions.selectsTitle,
                    onSaved: actions.saved,
                    onClose: { isOpen.wrappedValue = false },
                    onEditingText: actions.editingText
                )
                .id(actions.openID)
            }
        }
    }
}
