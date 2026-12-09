import MacalKit
import SwiftUI

/// The Insert Availability popover: this week and next as a time grid within the working
/// hours. Free slots toggle on click; Insert hands the picked slots, merged per day, to
/// `onInsert` as lines.
struct AvailabilityPicker: View {
    let store: CalendarStore
    let onInsert: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var grid: AvailabilityGrid?
    @State private var slotMinutes = AvailabilitySettings.standard.slotMinutes
    @State private var picked: Set<DateInterval> = []

    var body: some View {
        Group {
            if store.access == .granted {
                picker
            } else {
                access
            }
        }
        .padding(16)
        .onAppear(perform: reload)
        .onChange(of: store.revision) { reload() }
        .onChange(of: store.access) { reload() }
    }

    // MARK: Grid

    @ViewBuilder
    private var picker: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let grid, !grid.days.isEmpty, !grid.rowMinutes.isEmpty {
                HStack(alignment: .top, spacing: 18) {
                    hourLabels(grid)
                    ForEach(Array(grid.weeks.enumerated()), id: \.offset) { _, week in
                        HStack(alignment: .top, spacing: 3) {
                            ForEach(week) { day in
                                dayColumn(day)
                            }
                        }
                    }
                }
            } else {
                Text("Choose your working hours and days in Settings.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Insert", action: insert)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(picked.isEmpty)
            }
        }
        .font(.callout)
    }

    private var rowHeight: CGFloat { CGFloat(slotMinutes) / 30 * 11 + 2 }
    private let rowSpacing: CGFloat = 2
    private let headerHeight: CGFloat = 32

    private func hourLabels(_ grid: AvailabilityGrid) -> some View {
        VStack(alignment: .trailing, spacing: rowSpacing) {
            Color.clear.frame(height: headerHeight)
            ForEach(grid.rowMinutes, id: \.self) { minutes in
                Text(showsLabel(minutes) ? Self.timeLabel(minutes, slotMinutes: slotMinutes) : "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(height: rowHeight, alignment: .top)
                    .offset(y: -4)
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }

    private func showsLabel(_ minutes: Int) -> Bool {
        slotMinutes >= 60 || minutes % 60 == 0
    }

    private func dayColumn(_ day: AvailabilityDay) -> some View {
        VStack(spacing: rowSpacing) {
            VStack(spacing: 0) {
                Text(day.date, format: .dateTime.weekday(.abbreviated))
                    .foregroundStyle(.secondary)
                Text(day.date, format: .dateTime.day())
            }
            .font(.caption)
            .frame(height: headerHeight)
            ForEach(Array(day.slots.enumerated()), id: \.offset) { _, slot in
                cell(slot)
            }
        }
        .frame(width: 34)
    }

    @ViewBuilder
    private func cell(_ slot: AvailabilitySlot?) -> some View {
        if let slot, slot.state == .free {
            SlotCell(
                isPicked: picked.contains(slot.interval),
                label: Self.slotLabel(slot.interval),
                height: rowHeight
            ) {
                if picked.remove(slot.interval) == nil { picked.insert(slot.interval) }
            }
        } else {
            // Busy, past, or a time that doesn't exist that day: not offered.
            Color.clear
                .frame(height: rowHeight)
                .accessibilityHidden(true)
        }
    }

    // MARK: Access

    private var access: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Macal needs access to your calendars to show when you’re free.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Allow Calendar Access") {
                if store.access == .notDetermined {
                    Task { await store.requestAccess() }
                } else {
                    store.openPrivacySettings()
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(width: 280, alignment: .leading)
    }

    // MARK: Actions

    private func reload() {
        guard store.access == .granted else { return }
        let settings = AvailabilitySettings(defaults: .standard)
        let calendar = Calendar.autoupdatingCurrent
        let now = Date()
        let interval = FreeSlots.queryInterval(now: now, weeks: 2, calendar: calendar)
        let next = FreeSlots.grid(
            settings: settings, events: store.busyEvents(in: interval), now: now, weeks: 2, calendar: calendar)
        slotMinutes = settings.slotMinutes
        grid = next
        // Keep only picks that are still free.
        let free = Set(next.days.flatMap { $0.slots.compactMap { $0?.state == .free ? $0?.interval : nil } })
        picked.formIntersection(free)
    }

    private func insert() {
        let ranges = SlotMerger.merge(Array(picked), calendar: .autoupdatingCurrent)
        guard !ranges.isEmpty else { return }
        onInsert(AvailabilityFormatter().lines(for: ranges))
        dismiss()
    }

    // MARK: Labels

    /// "9 AM" on the hour, "10:30 AM" otherwise, in the user's locale.
    private static func timeLabel(_ minutes: Int, slotMinutes: Int) -> String {
        let calendar = Calendar.autoupdatingCurrent
        let date = calendar.date(byAdding: .minute, value: minutes, to: calendar.startOfDay(for: .now)) ?? .now
        return minutes % 60 == 0
            ? date.formatted(.dateTime.hour())
            : date.formatted(.dateTime.hour().minute())
    }

    /// "Tue, Dec 15, 2:00 – 2:30 PM", for the tooltip and VoiceOver.
    private static func slotLabel(_ interval: DateInterval) -> String {
        interval.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) + ", "
            + (interval.start..<interval.end).formatted(.interval.hour().minute())
    }
}

/// One free slot: a quiet gray block, darker gray when picked.
private struct SlotCell: View {
    let isPicked: Bool
    let label: String
    let height: CGFloat
    let toggle: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: toggle) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(fill)
                .frame(height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isPicked ? [.isToggle, .isSelected] : .isToggle)
    }

    private var fill: AnyShapeStyle {
        if isPicked { return AnyShapeStyle(.secondary) }
        return isHovered ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.quaternary)
    }
}
