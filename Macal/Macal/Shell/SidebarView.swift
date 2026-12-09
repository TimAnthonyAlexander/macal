import MacalKit
import SwiftUI

/// Today, then Inbox, Sent and Junk across all accounts, then Calendar, then Mailboxes, and a Settings
/// button at the bottom. Individual folders and the calendar list live elsewhere.
struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List(selection: selection) {
            row(.today)
            divider
            row(.inbox, count: model.unseenCount(role: .inbox))
            row(.sent)
            row(.junk, count: model.unseenCount(role: .junk))
            divider
            row(.calendar)
            divider
            row(.mailboxes)
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                SettingsLink {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Settings")
                .accessibilityLabel("Settings")
                Spacer()
                if model.isFetchingMail {
                    ProgressView()
                        .controlSize(.mini)
                        .opacity(0.5)
                        .help("Checking for mail")
                        .accessibilityLabel("Checking for mail")
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: model.isFetchingMail)
            .padding(.leading, 14)
            .padding(.trailing, 16)
            .padding(.bottom, 10)
        }
    }

    private func row(_ item: SidebarSelection, count: Int = 0) -> some View {
        Label(item.title, systemImage: item.symbol)
            .padding(.vertical, 3)
            .badge(count)
            .tag(item)
    }

    /// A thin rule between groups. Not selectable: it carries no tag.
    private var divider: some View {
        Divider()
            .padding(.vertical, 2)
            .selectionDisabled()
            .accessibilityHidden(true)
    }

    private var selection: Binding<SidebarSelection?> {
        Binding(
            get: { model.selection },
            set: { newValue in
                if let newValue { model.selection = newValue }
            }
        )
    }
}
