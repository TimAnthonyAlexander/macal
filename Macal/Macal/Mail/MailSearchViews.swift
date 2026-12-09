import MacalKit
import SwiftUI

/// The message list header's leading part: the list title with a search button, or, while
/// searching, the search field in the title's place. ⌥⌘F opens it, Esc clears it.
struct ListHeaderTitle: View {
    let title: String
    @Bindable var controller: MailController

    var body: some View {
        if controller.isSearchActive {
            MailSearchField(controller: controller)
        } else {
            Text(title)
                .font(.title2.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            Button {
                controller.beginSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Search (⌥⌘F)")
            .accessibilityLabel("Search")
        }
    }
}

private struct MailSearchField: View {
    @Bindable var controller: MailController
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search", text: $controller.searchText)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($isFocused)
                .onKeyPress(.escape) {
                    controller.endSearch()
                    return .handled
                }
                .onExitCommand { controller.endSearch() }
                .accessibilityLabel("Search Mail")
            if !controller.searchText.isEmpty {
                Button {
                    controller.searchText = ""
                    isFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Clear Search")
                .accessibilityLabel("Clear Search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .frame(maxWidth: .infinity)
        .onAppear { isFocused = true }
        .onChange(of: controller.searchFocusRequest) { isFocused = true }
        .onChange(of: isFocused) { _, focused in
            // Leaving an empty field brings the title back.
            if !focused, controller.searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                controller.endSearch()
            }
        }
    }
}

/// The "On Server" section under the local search results.
struct ServerSearchSection: View {
    let list: MessageListModel
    let rows: [MessageSummary]
    let row: (MessageSummary) -> MessageRow

    var body: some View {
        if list.serverSearch != .idle {
            Section {
                ForEach(rows) { message in
                    row(message).tag(message.id)
                }
                switch list.serverSearch {
                case .searching:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Searching…").foregroundStyle(.secondary)
                    }
                    .selectionDisabled()
                case .failed(let message):
                    Text(message)
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                case .done where rows.isEmpty:
                    Text("No More Results")
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                default:
                    EmptyView()
                }
            } header: {
                Text("On Server")
            }
        }
    }
}

enum SearchHighlight {
    /// `text` with the words that match `terms` marked (see `SearchHighlighter`).
    static func attributed(_ text: String, terms: [String], onAccent: Bool) -> AttributedString {
        var result = AttributedString(text)
        guard !terms.isEmpty else { return result }
        for range in SearchHighlighter.ranges(in: text, terms: terms) {
            guard let marked = Range(range, in: result) else { continue }
            result[marked].backgroundColor = onAccent ? Color.white.opacity(0.3) : Color.accentColor.opacity(0.22)
        }
        return result
    }
}
