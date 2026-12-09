import MacalKit
import SwiftUI

/// Working hours, workdays and slot length for Insert Availability. Every change is stored
/// right away.
struct AvailabilitySettingsView: View {
    private typealias Key = AvailabilitySettings.Key
    private static let standard = AvailabilitySettings.standard

    @AppStorage(Key.dayStart) private var dayStart = standard.dayStartMinutes
    @AppStorage(Key.dayEnd) private var dayEnd = standard.dayEndMinutes
    @AppStorage(Key.workdays) private var workdays = AvailabilitySettings.workdaysString(standard.workdays)
    @AppStorage(Key.slotMinutes) private var slotMinutes = standard.slotMinutes

    var body: some View {
        Form {
            Section {
                LabeledContent("Working hours") {
                    HStack(spacing: 6) {
                        timePicker("Start", selection: $dayStart, options: Array(stride(from: 0, to: dayEnd, by: 30)))
                        Text("to")
                            .foregroundStyle(.secondary)
                        timePicker("End", selection: $dayEnd, options: Array(stride(from: dayStart + 30, through: 24 * 60, by: 30)))
                    }
                }
                LabeledContent("Workdays") {
                    HStack(spacing: 4) {
                        ForEach(Self.weekdayOrder, id: \.self) { weekday in
                            DayToggle(
                                title: Self.weekdaySymbol(weekday),
                                isOn: Binding(get: { days.contains(weekday) }, set: { setDay(weekday, on: $0) }))
                        }
                    }
                }
                Picker("Slot length", selection: $slotMinutes) {
                    ForEach(AvailabilitySettings.slotLengths, id: \.self) { minutes in
                        Text("\(minutes) min").tag(minutes)
                    }
                }
            } footer: {
                Text("Insert Availability in a new message offers free times within these hours.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var days: Set<Int> { AvailabilitySettings.workdays(from: workdays) }

    private func setDay(_ weekday: Int, on: Bool) {
        var next = days
        if on { next.insert(weekday) } else { next.remove(weekday) }
        workdays = AvailabilitySettings.workdaysString(next)
    }

    private func timePicker(_ label: String, selection: Binding<Int>, options: [Int]) -> some View {
        Picker(label, selection: selection) {
            ForEach(options, id: \.self) { minutes in
                Text(Self.timeLabel(minutes)).tag(minutes)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    /// Weekday numbers starting with the locale's first day of the week.
    private static var weekdayOrder: [Int] {
        let first = Calendar.autoupdatingCurrent.firstWeekday
        return (0..<7).map { (first - 1 + $0) % 7 + 1 }
    }

    private static func weekdaySymbol(_ weekday: Int) -> String {
        Calendar.autoupdatingCurrent.shortWeekdaySymbols[weekday - 1]
    }

    private static func timeLabel(_ minutes: Int) -> String {
        let calendar = Calendar.autoupdatingCurrent
        let date = calendar.date(byAdding: .minute, value: minutes, to: calendar.startOfDay(for: .now)) ?? .now
        return date.formatted(date: .omitted, time: .shortened)
    }
}

/// A day of the week that is on or off; neutral gray when on.
private struct DayToggle: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Text(title)
                .font(.callout)
                .foregroundStyle(isOn ? .primary : .secondary)
                .frame(width: 38, height: 22)
                .background {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isOn ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? [.isToggle, .isSelected] : .isToggle)
    }
}
