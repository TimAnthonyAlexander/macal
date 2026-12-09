import Foundation

/// SASL XOAUTH2 (Google and Microsoft IMAP/SMTP OAuth).
public enum XOAuth2 {
    /// The unencoded initial client response:
    /// `user=<username>^Aauth=Bearer <token>^A^A`.
    public static func initialResponse(username: String, accessToken: String) -> String {
        "user=" + username + "\u{1}auth=Bearer " + accessToken + "\u{1}\u{1}"
    }

    /// The initial client response, base64-encoded as sent on the wire.
    public static func base64InitialResponse(username: String, accessToken: String) -> String {
        Data(initialResponse(username: username, accessToken: accessToken).utf8).base64EncodedString()
    }
}
