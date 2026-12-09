#if DEBUG
import SwiftUI

/// Preview-only sample data. Never used by the running app, which shows EventKit data only.
enum CalendarPreviewData {
    static let personal = CalendarInfo(id: "personal", title: "Personal", color: Color(red: 0.20, green: 0.55, blue: 0.35), allowsModifications: true)
    static let work = CalendarInfo(id: "work", title: "Work", color: Color(red: 0.17, green: 0.42, blue: 0.80), allowsModifications: true)
    static let holidays = CalendarInfo(id: "holidays", title: "Holidays", color: Color(red: 0.80, green: 0.33, blue: 0.22), allowsModifications: false)

    static let groups = [
        CalendarSourceGroup(id: "icloud", title: "iCloud", typeName: "iCloud", calendars: [personal]),
        CalendarSourceGroup(id: "exchange", title: "Exchange", typeName: "Exchange", calendars: [work]),
        CalendarSourceGroup(id: "subscribed", title: "Subscribed Calendars", typeName: "Subscribed", calendars: [holidays]),
    ]

    static var events: [CalendarEvent] {
        let calendar = Calendar.autoupdatingCurrent
        let weekStart = calendar.dateInterval(of: .weekOfYear, for: .now)?.start ?? calendar.startOfDay(for: .now)

        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            let date = calendar.date(byAdding: .day, value: day, to: weekStart) ?? weekStart
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: date) ?? date
        }

        func event(
            _ title: String, _ info: CalendarInfo, _ start: Date, _ end: Date,
            allDay: Bool = false, location: String? = nil, notes: String? = nil, recurring: Bool = false
        ) -> CalendarEvent {
            CalendarEvent(
                id: "\(title)|\(start.timeIntervalSinceReferenceDate)",
                eventIdentifier: title,
                title: title,
                start: start,
                end: end,
                isAllDay: allDay,
                calendarID: info.id,
                calendarTitle: info.title,
                color: info.color,
                location: location,
                notes: notes,
                url: nil,
                isRecurring: recurring,
                isEditable: info.allowsModifications
            )
        }

        var result: [CalendarEvent] = []
        for day in 0..<5 {
            result.append(event("Standup", work, at(day, 9, 30), at(day, 9, 45), recurring: true))
        }
        result += [
            event("Design review", work, at(1, 10), at(1, 11, 30), location: "Room 2"),
            event("Customer call", work, at(1, 10, 30), at(1, 11)),
            event("Lunch", personal, at(1, 12), at(1, 13)),
            event("Planning", work, at(2, 14), at(2, 16), notes: "Q1 roadmap"),
            event("Gym", personal, at(2, 18), at(2, 19, 15)),
            event("Dentist", personal, at(3, 8), at(3, 8, 45), location: "Hafenstraße 12"),
            event("Release", work, at(3, 15), at(3, 15, 30)),
            event("Retro", work, at(3, 15), at(3, 16)),
            event("Sync", work, at(3, 15, 15), at(3, 16, 30)),
            event("Dinner", personal, at(4, 19), at(4, 21)),
            event("Trip", personal, at(5, 0), at(7, 0).addingTimeInterval(-1), allDay: true),
            event("Holiday", holidays, at(3, 0), at(4, 0).addingTimeInterval(-1), allDay: true),
            event("Next week kickoff", work, at(8, 10), at(8, 11)),
            event("Offsite", work, at(10, 0), at(12, 0).addingTimeInterval(-1), allDay: true),
        ]
        return result
    }

    static func store() -> CalendarStore {
        CalendarStore(inMemoryGroups: groups, events: events)
    }
}

#Preview("Week") {
    CalendarRootView(store: CalendarPreviewData.store(), initialMode: .week)
        .frame(width: 1100, height: 760)
}

#Preview("Day") {
    CalendarRootView(store: CalendarPreviewData.store(), initialMode: .day)
        .frame(width: 800, height: 760)
}

#Preview("Month") {
    CalendarRootView(store: CalendarPreviewData.store(), initialMode: .month)
        .frame(width: 1100, height: 760)
}

#Preview("Calendar List") {
    CalendarListView(store: CalendarPreviewData.store())
        .frame(width: 240, height: 320)
}
#endif
