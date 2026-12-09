import SwiftUI

/// Shown until Macal has full calendar access.
struct CalendarAccessView: View {
    let store: CalendarStore

    var body: some View {
        ContentUnavailableView {
            Label("Calendars", systemImage: "calendar")
        } description: {
            Text(message)
        } actions: {
            switch store.access {
            case .notDetermined:
                Button("Allow Access") {
                    Task { await store.requestAccess() }
                }
                .buttonStyle(.borderedProminent)
            case .denied, .writeOnly:
                Button("Open System Settings") {
                    store.openPrivacySettings()
                }
            case .granted:
                EmptyView()
            }
        }
    }

    private var message: String {
        switch store.access {
        case .notDetermined:
            "Macal shows the calendars from the accounts in System Settings. Allow access to see and edit your events."
        case .denied:
            "Macal doesn't have access to your calendars. You can allow it in System Settings under Privacy & Security > Calendars."
        case .writeOnly:
            "Macal can add events but can't read them. Allow full access in System Settings under Privacy & Security > Calendars."
        case .granted:
            ""
        }
    }
}
