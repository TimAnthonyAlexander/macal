import MacalKit
import SwiftUI

/// Editable host, port and security of one server, as rows of a grouped form.
struct ServerFields: View {
    let isIMAP: Bool
    @Binding var host: String
    @Binding var port: Int
    @Binding var security: ConnectionSecurity
    var hostHint: String

    var body: some View {
        TextField("Server", text: $host, prompt: Text(hostHint))
            .autocorrectionDisabled()
        Picker("Security", selection: securityBinding) {
            Text("SSL/TLS").tag(ConnectionSecurity.tls)
            Text("STARTTLS").tag(ConnectionSecurity.startTLS)
        }
        TextField("Port", value: $port, format: .number.grouping(.never))
    }

    /// Switching security moves the port along when it was the other mode's default.
    private var securityBinding: Binding<ConnectionSecurity> {
        Binding(
            get: { security },
            set: { newValue in
                if port == MailServers.defaultPort(imap: isIMAP, security: security) {
                    port = MailServers.defaultPort(imap: isIMAP, security: newValue)
                }
                security = newValue
            }
        )
    }
}

/// The one-line Gmail explanation with a link to Google's app password page.
struct GmailAppPasswordNote: View {
    var body: some View {
        HStack(spacing: 6) {
            Text("Gmail needs an app password, not your Google password.")
                .foregroundStyle(.secondary)
            Link("Create one", destination: MailServers.appPasswordsURL)
        }
        .font(.callout)
    }
}

/// A verification problem that didn't block saving, such as Microsoft refusing SMTP.
struct AccountWarning: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Title, content and a bottom button row, the frame every add-account step uses.
struct AccountSheetPage<Content: View, Leading: View, Trailing: View>: View {
    let title: String
    var subtitle: String?
    var error: String?
    /// A quiet note that didn't stop the account from being saved.
    var warning: String?
    var isWorking = false
    @ViewBuilder var content: Content
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.title3.weight(.semibold))
                if let subtitle {
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .layoutPriority(1)

            // Scrolling forms must not draw over the title when the sheet is short.
            content
                .clipped()

            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }
            if let warning {
                AccountWarning(text: warning)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }

            HStack {
                leading
                Spacer()
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 4)
                }
                trailing
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }
}
