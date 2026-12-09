import Foundation

/// The short account label in unified mailbox rows, built from the account's address:
/// up to five characters of the local part, "@", then the domain without its top-level domain.
/// "timalexander3141@gmail.com" → "timal@gmail", "info@t17r.com" → "info@t17r".
enum AccountLabel {
    static let localPartLength = 5

    /// Two-label suffixes dropped as a whole, so "shop.co.uk" gives "shop", not "shop.co".
    static let secondLevelSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk",
        "com.au", "net.au", "org.au", "co.nz", "co.jp", "co.za",
        "com.br", "com.mx", "com.tr", "co.in", "co.kr", "com.cn",
    ]

    static func short(for address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard let at = trimmed.lastIndex(of: "@") else { return trimmed }
        let local = trimmed[..<at].prefix(localPartLength)
        var labels = trimmed[trimmed.index(after: at)...].lowercased().split(separator: ".")
        if labels.count > 2, secondLevelSuffixes.contains(labels.suffix(2).joined(separator: ".")) {
            labels.removeLast(2)
        } else if labels.count > 1 {
            labels.removeLast()
        }
        let domain = labels.joined(separator: ".")
        return domain.isEmpty ? String(local) : "\(local)@\(domain)"
    }
}
