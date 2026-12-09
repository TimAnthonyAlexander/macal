import SwiftUI

/// Calendar visibility list grouped by account, shown in Settings > Calendars.
/// Use `CalendarListView` standalone, or `CalendarListSections` inside an existing `List`.
struct CalendarListView: View {
    let store: CalendarStore

    var body: some View {
        List {
            CalendarListSections(store: store)
        }
        .listStyle(.bordered)
        .alternatingRowBackgrounds(.disabled)
        .padding(20)
    }
}

struct CalendarListSections: View {
    let store: CalendarStore

    var body: some View {
        ForEach(store.sourceGroups) { group in
            Section {
                ForEach(group.calendars) { calendar in
                    Toggle(isOn: Binding(
                        get: { store.isVisible(calendar.id) },
                        set: { store.setVisible($0, calendarID: calendar.id) }
                    )) {
                        Text(calendar.title)
                            .lineLimit(1)
                    }
                    .toggleStyle(CalendarCheckboxStyle(color: calendar.color))
                }
            } header: {
                Text(group.title)
                    .help(group.typeName)
            }
        }
    }
}

/// A checkbox filled with the calendar's own color. The system checkbox only shows its tint
/// in the key window, which would hide the color whenever Macal is in the background.
private struct CalendarCheckboxStyle: ToggleStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 7) {
                ZStack {
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .fill(configuration.isOn ? color : .clear)
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .strokeBorder(color, lineWidth: 1.5)
                    if configuration.isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 14, height: 14)
                configuration.label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}
