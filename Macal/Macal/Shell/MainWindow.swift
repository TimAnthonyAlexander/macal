import AppKit
import SwiftUI

/// The main window. The sidebar material is the window background, edge to edge; the
/// content sits on top of it as an inset rounded panel, so the sidebar wraps it on three sides.
struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebar.width") private var sidebarWidth = 240.0

    static let sidebarWidthRange = 190.0...360.0

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            if model.isSidebarVisible {
                SidebarView()
                    .frame(width: sidebarWidth)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            ContentPanel {
                content
                    .overlay(alignment: .bottom) { SendStatusBar() }
            }
            .overlay(alignment: .leading) {
                if model.isSidebarVisible {
                    ResizeHandle(width: $sidebarWidth, range: Self.sidebarWidthRange)
                        .offset(x: -ResizeHandle.thickness / 2)
                }
            }
            .padding(.leading, model.isSidebarVisible ? 0 : PanelMetrics.margin)
        }
        .background {
            SidebarMaterial()
                .ignoresSafeArea()
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.snappy(duration: 0.25)) { model.toggleSidebar() }
                } label: {
                    Label(model.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar", systemImage: "sidebar.left")
                }
                .help(model.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar")
            }
        }
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .sheet(item: $model.reauthenticationAccount) { account in
            ReauthenticateSheet(account: account)
        }
        .overlay { CommandPaletteOverlay() }
        .focusedSceneValue(\.commandPalette, model.palette)
    }

    @ViewBuilder
    private var content: some View {
        switch model.selection {
        case .today:
            TodayView(store: model.calendarStore)
        case .calendar:
            CalendarRootView(store: model.calendarStore)
        case .mailboxes:
            MailGate { MailboxesView() }
        case .inbox, .sent, .junk:
            MailGate {
                if let role = model.selection.role {
                    MailView(source: .role(role))
                }
            }
        }
    }
}

/// The inset content area: a solid rounded panel with thin, even margins on the top, right
/// and bottom. Its top edge reaches up under the toolbar; the content below respects the
/// toolbar's safe area.
struct ContentPanel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        let color = Color(nsColor: .textBackgroundColor)
        let radius = PanelMetrics.cornerRadius
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .backgroundStyle(color)
            // Clip to the whole panel, toolbar band included, so views that extend into the
            // band (the mail list title) show there instead of being cut off at its edge.
            .mask {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .padding(.top, PanelMetrics.margin)
                    .ignoresSafeArea(.container, edges: .top)
            }
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(color)
                    .overlay {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                    }
                    .padding(.top, PanelMetrics.margin)
                    .ignoresSafeArea(.container, edges: .top)
            }
            .padding([.trailing, .bottom], PanelMetrics.margin)
    }
}

enum PanelMetrics {
    static let margin: CGFloat = 7
    static let cornerRadius: CGFloat = 11
}

/// A vertical strip on a column edge that resizes the column by dragging.
struct ResizeHandle: View {
    static let thickness: CGFloat = 8

    @Binding var width: Double
    let range: ClosedRange<Double>
    @State private var startWidth: Double?

    var body: some View {
        Color.clear
            .frame(width: Self.thickness)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = startWidth ?? width
                        startWidth = start
                        width = min(max(start + value.translation.width, range.lowerBound), range.upperBound)
                    }
                    .onEnded { _ in startWidth = nil }
            )
            .accessibilityHidden(true)
    }
}

/// The sidebar material behind the whole window.
struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
